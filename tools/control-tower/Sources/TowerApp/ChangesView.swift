import SwiftUI
import TowerCore

/// Per-repo base the user picked, keyed by repo toplevel. "자동" removes the entry.
private let pinnedKey = "diffBaseByRepo"

func storedPins() -> [String: String] {
    UserDefaults.standard.dictionary(forKey: pinnedKey) as? [String: String] ?? [:]
}

struct Loaded: Equatable {
    var workspace: String
    var result: WorkspaceDiffResult
    var candidates: [String]
    /// A folder outside git, read by the IDE area: its files, read again at each refresh, which git does not list.
    var folder: FolderFiles? = nil
}

private struct HighlightKey: Equatable {
    var fetched: Loaded?
    var expanded: Set<DiffFileKey>
}

private struct LoadKey: Hashable {
    var workspace: String
    var at: String
    var pins: [String: String]
}

/// The git reads behind a diff window, apart so a test can count them.
struct DiffReads: Sendable {
    /// The workspace's diff and its base candidates, with the user's pinned bases.
    var diff: @Sendable (_ workspace: String, _ pins: [String: String]) -> Loaded
    /// `workspaceFiles`.
    var files: @Sendable (_ toplevel: String, _ scope: String) -> [String]?

    static let git = DiffReads(
        diff: { workspace, pins in
            let top = repoToplevel(at: workspace)
            let result = workspaceDiff(at: workspace, pinnedBase: top.flatMap { pins[$0] })
            return Loaded(workspace: workspace, result: result, candidates: top.map { baseCandidates(toplevel: $0) } ?? [])
        },
        files: workspaceFiles)

    /// The IDE area's tree: a folder outside git lists its files too, with no changes, so a session started outside
    /// a repo still has files to open.
    static let ide = DiffReads(
        diff: { workspace, pins in
            let loaded = git.diff(workspace, pins)
            guard loaded.result == .notARepo else { return loaded }
            // ponytail: the whole folder walked every refresh, at most folderFiles' limit; a watch if it shows
            return Loaded(workspace: workspace, result: .diff(plainFolderDiff(at: workspace)), candidates: [],
                          folder: folderFiles(at: workspace))
        },
        files: workspaceFiles)
}

/// The full folder tree of one diff, built off the main actor.
struct FullTree: Equatable, Sendable {
    /// The diff it was built against.
    var diff: WorkspaceDiff
    var nodes: [ChangeTreeNode]
    var changed: Set<String>
    /// A folder outside git with more files than the walk reads: the tree shows only some.
    var truncated = false
}

/// What a diff window's "변경" area and its folder tree share. One per window, so it outlives refreshes; nothing
/// is read until the window loads it.
@MainActor @Observable
final class ChangesState {
    private let reads: DiffReads
    private let color: Color

    /// Colors a file's lines; a test holds one back.
    typealias Color = @Sendable (_ lines: [DiffLine], _ path: String) async -> [DiffLine]

    init(reads: DiffReads = .git, color: @escaping Color = { await highlightedLines($0, path: $1) }) {
        self.reads = reads
        self.color = color
    }

    var pins = storedPins()
    /// What the view shows: `fetched` with the syntax colors that are ready.
    private(set) var loaded: Loaded?
    /// The last load as collected, before highlighting. A refresh compares against it, and the
    /// highlight task is keyed on it, so the 5 s refresh never cancels a highlight of the same diff.
    private(set) var fetched: Loaded?
    /// The lines of each file colored so far, before and after: they stand for a file as long as its lines are the same.
    /// Several for a path the diff lists more than once, as a file that became a link: removed and added.
    private var colored: [DiffFileKey: [(plain: [DiffLine], lit: [DiffLine])]] = [:]
    /// The read under way.
    private var reading: Reading?

    private struct Reading: Equatable {
        var workspace: String
        var pins: [String: String]
        var id = UUID()
    }
    var showCommitted = true
    var showUncommitted = true
    /// Unfolded files; every other file shows its header only, a file new on a refresh included.
    /// Kept by section and path across refreshes and base changes, emptied when the workspace changes.
    private(set) var expanded: Set<DiffFileKey> = []
    /// What the last tree pick did: the file it unfolded, the file view it opened (R6 L1).
    private var pickUnfolded: DiffFileKey?
    private var pickOpened: CodeLocation?
    private var workspace: String?
    /// The file a tree click asked to scroll to; the detail's scroll view consumes it.
    var scrollTarget: DiffFileKey?
    /// The file view's locations; the diff when none is current. Emptied when the workspace changes.
    var history = CodeHistory()

    /// A short message over the detail: "정의를 찾지 못함".
    private(set) var notice: String?
    /// Declarations a Command-click could mean, shown beside the line that `owner` identifies.
    var candidates: CandidateList?

    struct CandidateList: Equatable {
        var owner: UUID
        var items: [Candidate]
        /// The clicked line, recorded as the jump's start when it was in the file view.
        var from: CodeLocation
        var inFile: Bool
    }
    private var noticeTask: Task<Void, Never>?

    /// Shows `location` in the file view, after the current one.
    func open(_ location: CodeLocation) {
        history.open(location)
        // the line that was hovered is now covered by the file view
        CommandClick.target = nil
    }

    /// A Command-click on `line` (in the diff, or in the file view when one is shown), on `name` if it hit
    /// an identifier. One declaration opens; several are listed beside the line `owner` identifies;
    /// none: the diff opens the line, the file view says so.
    func commandClick(_ line: CodeLocation, name: [String]?, owner: UUID = UUID()) {
        let inFile = history.current != nil
        CommandClick.target = nil
        guard let name, let top = toplevel else { return notFound(line, inFile) }
        Task {
            let result = await Task.detached { declIndexCache.index(toplevel: top).navigate(name, in: line.path, line: line.line) }.value
            // the workspace changed during a cold lookup: its paths mean nothing here
            guard toplevel == top else { return }
            switch result {
            case .found(let location): history.open(location, from: inFile ? line : nil)
            case .many(let items): candidates = CandidateList(owner: owner, items: items, from: line, inFile: inFile)
            case .none: notFound(line, inFile)
            }
        }
    }

    /// Opens a listed declaration.
    func choose(_ c: Candidate) {
        guard let list = candidates else { return }
        candidates = nil
        history.open(c.location, from: list.inFile ? list.from : nil)
    }

    private func notFound(_ line: CodeLocation, _ inFile: Bool) {
        if inFile { show("정의를 찾지 못함") } else { open(line) }
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { notice = nil }
        }
    }

    private var toplevel: String? {
        if case .diff(let d) = loaded?.result { d.toplevel } else { nil }
    }

    /// A refresh's result: shown at once when it differs from the last one, a file whose lines changed in one color.
    func accept(_ next: Loaded) {
        guard next != fetched else { return }
        // a folder outside git has no changes to show: it starts on its files
        if next.folder != nil, next.workspace != fetched?.workspace { treeMode = .all }
        fetched = next
        show()
    }

    private func show() {
        guard var next = fetched, case .diff(var d) = next.result else { return loaded = fetched }
        func light(_ files: inout [FileDiff], _ part: DiffPart) {
            for i in files.indices {
                if let lit = litLines(DiffFileKey(part: part, path: files[i].path), files[i].lines) { files[i].lines = lit }
            }
        }
        if var committed = d.committed {
            light(&committed.files, .committed)
            d.committed = committed
        }
        light(&d.uncommitted.files, .uncommitted)
        light(&d.uncommitted.newFiles, .uncommitted)
        next.result = .diff(d)
        loaded = next
    }

    private func litLines(_ key: DiffFileKey, _ plain: [DiffLine]) -> [DiffLine]? {
        colored[key]?.first { $0.plain == plain }?.lit
    }

    /// The files of the last diff collected.
    private var files: [(key: DiffFileKey, file: FileDiff)] {
        guard case .diff(let d) = fetched?.result else { return [] }
        return (d.committed?.files ?? []).map { (DiffFileKey(part: .committed, path: $0.path), $0) }
            + (d.uncommitted.files + d.uncommitted.newFiles).map { (DiffFileKey(part: .uncommitted, path: $0.path), $0) }
    }

    /// Colors the unfolded files that have no colors yet and shows them together. Cancelled, by a new diff or a file
    /// folded or unfolded, it keeps the files it finished.
    func highlight() async {
        var changed = false
        for (key, file) in files where expanded.contains(key) && litLines(key, file.lines) == nil {
            if Task.isCancelled { break }
            let lit = await color(file.lines, file.path)
            // the diff can be another one by now: colors stay for the lines it has, and a late one takes no other's place
            let current = files.filter { $0.key == key }.map(\.file.lines)
            guard current.contains(file.lines) else { continue }
            colored[key] = (colored[key] ?? []).filter { $0.plain != file.lines && current.contains($0.plain) } + [(file.lines, lit)]
            changed = true
        }
        if changed { show() }
    }

    func diff(for workspace: String) -> WorkspaceDiff? {
        guard let loaded, loaded.workspace == workspace, case .diff(let d) = loaded.result else { return nil }
        return d
    }

    /// Unfolds the file and its section, then asks for a scroll to its header.
    func reveal(_ key: DiffFileKey) {
        switch key.part {
        case .committed: showCommitted = true
        case .uncommitted: showUncommitted = true
        }
        expanded.insert(key)
        history.toDiff()
        scrollTarget = key
    }

    func isExpanded(_ key: DiffFileKey) -> Bool { expanded.contains(key) }

    func toggle(_ key: DiffFileKey) {
        if pickUnfolded == key { pickUnfolded = nil }  // the user's own fold or unfold stays
        if expanded.remove(key) == nil { expanded.insert(key) }
    }

    func setExpanded(_ keys: Set<DiffFileKey>, _ on: Bool) {
        if on { expanded.formUnion(keys) } else { expanded.subtract(keys) }
    }

    /// The board's refresh (5 s): `load`, unless a read of the same diff is still under way. A read slower than the
    /// refresh would otherwise be started over each time and never show, one that git's time limit ends above all.
    func refresh(workspace: String) async {
        if let reading, reading.workspace == workspace, reading.pins == pins { return }
        await load(workspace: workspace)
    }

    /// Reads the diff of `workspace` with the current pins and shows it when it changed, also when the view's task was
    /// cancelled meanwhile; a later read's result takes its place.
    func load(workspace: String) async {
        let (read, mine) = (reads.diff, Reading(workspace: workspace, pins: pins))
        reading = mine
        let next = await onOwnThread { read(mine.workspace, mine.pins) }
        guard reading == mine else { return }
        reading = nil
        // assigning an unchanged diff would redraw every unfolded line
        accept(next)
        // the tree's own task runs once per diff: a list that failed is read again here, at each refresh
        if fullTreeFailed { await loadFullTree() }
    }

    var treeMode = TreeMode.changed
    /// The folder tree column: shown in every new window, hidden only while that window stays open (T80).
    var treeVisible = true
    /// The folder tree's own state: open folders, the picked line.
    let tree = FolderTreeState()
    /// Read when the full view first shows a diff, and again for each new diff; nil until then.
    private(set) var fullTree: FullTree?
    /// Why the full tree could not be read.
    private(set) var fullTreeFailed = false
    /// The load the full tree was built from: a folder outside git has the same diff after a file is made.
    private var fullTreeFrom: Loaded?

    /// The full tree of the diff last collected; nothing unless the full view shows.
    func loadFullTree() async {
        guard treeMode == .all, let f = fetched, case .diff(let d) = f.result, fullTreeFrom != f else { return }
        let list = reads.files
        let built = await Task.detached { () -> FullTree? in
            guard let files = f.folder?.paths ?? list(d.toplevel, d.scope) else { return nil }
            return FullTree(diff: d, nodes: folderTree(files: files, diff: d), changed: changedFolders(d),
                            truncated: f.folder?.truncated == true)
        }.value
        guard !Task.isCancelled, fetched == f else { return }
        if let built { fullTree = built }
        fullTreeFailed = built == nil
        fullTreeFrom = built == nil ? nil : f
    }

    /// A file picked in the tree: a changed one shows in the diff, another one in the file view. A folder shows nothing.
    /// Walking the tree leaves what it passed as it was (R6 L1): the file the last pick unfolded folds again, and a
    /// file view the last pick opened is replaced, not added to the history.
    func pick(_ line: TreeLine) {
        guard !line.isFolder else { return }
        if let passed = pickUnfolded { expanded.remove(passed) }
        pickUnfolded = nil
        if let key = line.part.map({ DiffFileKey(part: $0, path: line.path) }) ?? diffKey(line.path) {
            if !expanded.contains(key) { pickUnfolded = key }
            reveal(key)
            pickOpened = nil
        } else {
            if let passed = pickOpened, history.current == passed { history.back() }
            let location = CodeLocation(path: line.path, line: 1)
            open(location)
            pickOpened = location
        }
    }

    /// Where a full view's file is in the diff: its uncommitted change, else its committed one.
    private func diffKey(_ path: String) -> DiffFileKey? {
        guard case .diff(let d) = loaded?.result else { return nil }
        func holds(_ s: DiffSection?) -> Bool { s.map { $0.files.contains { $0.path == path } || $0.untracked.contains(path) } ?? false }
        if holds(d.uncommitted) { return DiffFileKey(part: .uncommitted, path: path) }
        return holds(d.committed) ? DiffFileKey(part: .committed, path: path) : nil
    }

    /// Another workspace is another repo: its files start folded.
    func select(workspace: String) {
        if workspace != self.workspace {
            expanded = []
            pickUnfolded = nil
            pickOpened = nil
            colored = [:]
            history = CodeHistory()
            tree.reset()
            fullTree = nil
            fullTreeFrom = nil
        }
        self.workspace = workspace
    }
}

/// The detail pane's "변경" area: committed and uncommitted changes of the workspace's git repo.
/// GitHub's Unified / Split: removed and added lines one above the other, or old left and new right.
/// One choice for every file, stored under `storageKey`.
enum DiffLayout: String, CaseIterable {
    case unified, split

    static let storageKey = "diffLayout"

    var label: String { self == .unified ? "통합" : "나란히" }
    var symbol: String { self == .unified ? "rectangle.split.1x2" : "rectangle.split.2x1" }
}

struct ChangesView: View {
    let workspace: String
    let at: String
    @Bindable var state: ChangesState
    @AppStorage(DiffLayout.storageKey) private var layout = DiffLayout.unified.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let loaded = state.loaded, loaded.workspace == workspace {
                switch loaded.result {
                case .notARepo:
                    Text("git 저장소 아님").foregroundStyle(.secondary)
                case .failed(let why):
                    Text("변경").scaledFont(.headline, weight: .semibold)
                    ReadFailure(why: why, workspace: workspace, state: state)
                case .diff(let d):
                    content(d, candidates: loaded.candidates)
                }
            } else {
                Text("변경").scaledFont(.headline, weight: .semibold)
                ProgressView().controlSize(.small)
            }
        }
        .onChange(of: workspace, initial: true) { state.select(workspace: workspace) }
        .task(id: LoadKey(workspace: workspace, at: at, pins: state.pins)) { await state.refresh(workspace: workspace) }
        .task(id: HighlightKey(fetched: state.fetched, expanded: state.expanded)) { await state.highlight() }
    }

    private func content(_ d: WorkspaceDiff, candidates: [String]) -> some View {
        let missing = baseNote(d.base)
        return VStack(alignment: .leading, spacing: 10) {
            header(d, candidates: candidates)
            section("커밋됨", .committed, detail: baseRange(d.base), expanded: $state.showCommitted, section: d.committed, note: missing)
            section("미커밋", .uncommitted, detail: "HEAD → 작업 트리", expanded: $state.showUncommitted, section: d.uncommitted, note: nil)
        }
    }

    private func header(_ d: WorkspaceDiff, candidates: [String]) -> some View {
        let pinned = state.pins[d.toplevel]
        return HStack(spacing: 8) {
            Text("변경").scaledFont(.headline, weight: .semibold)
            if case .resolved = d.base { Text("base").foregroundStyle(.secondary) }
            Menu {
                Button { setPin(nil, d.toplevel) } label: {
                    if pinned == nil { Label("자동", systemImage: "checkmark") } else { Text("자동") }
                }
                Divider()
                ForEach(candidates, id: \.self) { c in
                    Button { setPin(c, d.toplevel) } label: {
                        if pinned == c { Label(c, systemImage: "checkmark") } else { Text(c) }
                    }
                }
            } label: {
                Text(baseLabel(d.base))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            if case .resolved(_, let mb) = d.base {
                Text("갈라진 지점").foregroundStyle(.secondary)
                Text(String(mb.prefix(7))).scaledFont(.body, design: .monospaced).textSelection(.enabled)
            }
            Spacer()
            Picker("diff 보기", selection: $layout) {
                ForEach(DiffLayout.allCases, id: \.self) { Label($0.label, systemImage: $0.symbol).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("통합: 삭제와 추가를 위아래로 · 나란히: 이전은 왼쪽, 이후는 오른쪽")
        }
    }

    private func setPin(_ base: String?, _ toplevel: String) {
        var next = storedPins()
        next[toplevel] = base
        UserDefaults.standard.set(next, forKey: pinnedKey)
        state.pins = next
    }

    private func baseLabel(_ b: BaseChoice) -> String {
        switch b {
        case .resolved(let ref, _): ref
        case .pinnedMissing(let name): "지정한 base \(name) 없음"
        case .failed: "base를 읽지 못함"
        case .none: "base 브랜치 없음"
        }
    }

    private func baseRange(_ b: BaseChoice) -> String {
        if case .resolved(let ref, _) = b { "\(ref)...HEAD" } else { "" }
    }

    private func baseNote(_ b: BaseChoice) -> String? {
        if case .resolved = b { nil } else { baseLabel(b) }
    }

    @ViewBuilder
    private func section(_ title: String, _ part: DiffPart, detail: String, expanded: Binding<Bool>, section: DiffSection?,
                         note: String?) -> some View {
        DisclosureGroup(isExpanded: expanded) {
            if let section {
                SectionBody(section: section, part: part, workspace: workspace, state: state)
            } else if let note {
                Text(note).foregroundStyle(.secondary)
            }
        } label: {
            HStack(spacing: 8) {
                Text(title).scaledFont(.subheadline, weight: .semibold)
                if !detail.isEmpty { Text(detail).scaledFont(.caption1, design: .monospaced).foregroundStyle(.secondary) }
                Spacer()
                if let section {
                    if !section.files.isEmpty || !section.newFiles.isEmpty {
                        let keys = Set((section.files + section.newFiles).map { DiffFileKey(part: part, path: $0.path) })
                        Button("모두 접기") { state.setExpanded(keys, false) }.buttonStyle(.link)
                        Button("모두 펼치기") { state.setExpanded(keys, true) }.buttonStyle(.link)
                    }
                    if section.failure == nil {
                        Text("파일 \(section.files.count + section.untracked.count)").foregroundStyle(.secondary)
                        Counts(added: section.added, removed: section.removed, onCanvas: true)
                    }
                }
            }
        }
    }
}

private struct Counts: View {
    let added: Int
    let removed: Int
    /// On the detail pane's GitHub canvas rather than the tree's macOS background.
    var onCanvas = false

    var body: some View {
        HStack(spacing: 4) {
            ForEach(changeCounts(added: added, removed: removed), id: \.self) {
                Text($0).foregroundStyle(onCanvas ? ($0.hasPrefix("+") ? DiffColors.addedCount : DiffColors.removedCount) : countColor($0))
            }
        }
        .scaledFont(.body, design: .monospaced)
    }
}

private struct SectionBody: View {
    let section: DiffSection
    let part: DiffPart
    let workspace: String
    let state: ChangesState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let why = section.failure {
                ReadFailure(why: why, workspace: workspace, state: state)
            } else if section.files.isEmpty && section.untracked.isEmpty {
                Text("변경 없음").foregroundStyle(.secondary)
            }
            let files = section.files + section.newFiles
            let read = Set(section.newFiles.map(\.path))
            let keys = rowKeys(files.map(\.path) + section.untracked.filter { !read.contains($0) }, part: part)
            ForEach(Array(zip(keys, files)), id: \.0) { row, file in
                let key = DiffFileKey(part: part, path: file.path)
                FileView(file: file, folded: !state.isExpanded(key)) { state.toggle(key) }
                .id(row)
            }
            ForEach(keys.dropFirst(files.count), id: \.self) { row in
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.plus").foregroundStyle(.secondary)
                    Text(row.path).scaledFont(.body, design: .monospaced).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text("새 파일 · 추적 안 함").scaledFont(.caption1).foregroundStyle(.secondary)
                }
                .id(row)
            }
        }
        .padding(.top, 4)
    }
}

/// Why git could not read the diff or a section of it, and a button that reads it again at once; the board's refresh
/// does so too.
struct ReadFailure: View {
    let why: String
    let workspace: String
    let state: ChangesState
    @State private var asked = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("읽지 못함: \(why)", systemImage: "exclamationmark.triangle").textSelection(.enabled)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            Button(asked ? "읽는 중…" : "다시 읽기", systemImage: "arrow.clockwise") {
                asked = true
                Task {
                    await state.load(workspace: workspace)
                    asked = false
                }
            }
            // a bordered button takes its fill from the canvas's text color, and its title does not read on it
            .buttonStyle(.link)
            .disabled(asked)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FileView: View {
    let file: FileDiff
    let folded: Bool
    let toggle: () -> Void
    @AppStorage(DiffLayout.storageKey) private var layout = DiffLayout.unified.rawValue
    @AppStorage(SplitRatio.storageKey) private var splitRatio = SplitRatio.standard

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button(action: toggle) {
                    Image(systemName: folded ? "chevron.right" : "chevron.down").frame(width: 12)
                }
                .buttonStyle(.borderless)
                .help(folded ? "펼치기" : "접기")
                Image(systemName: "doc.text").foregroundStyle(DiffColors.mutedText)
                let (dir, name) = splitPath(file.path)
                // the name is what tells files apart: dimmer directory, and a long path loses its head first
                (Text(dir).foregroundStyle(DiffColors.mutedText) + Text(name).fontWeight(.semibold).foregroundStyle(DiffColors.text))
                    .scaledFont(.body, design: .monospaced)
                    .lineLimit(1).truncationMode(.head).textSelection(.enabled)
                    .help(file.path)
                    .layoutPriority(1)
                Spacer()
                if let note = changeNote(file) {
                    Text(note).scaledFont(.caption1).foregroundStyle(DiffColors.mutedText)
                        .lineLimit(1).truncationMode(.head).help(note)
                }
                if file.binary {
                    Text("바이너리 파일").foregroundStyle(DiffColors.mutedText)
                } else {
                    Counts(added: file.added, removed: file.removed, onCanvas: true)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(DiffColors.header)
            if !folded {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if DiffLayout(rawValue: layout) == .split {
                        ForEach(Array(file.split.enumerated()), id: \.offset) { _, row in
                            SplitRowView(row: row, lines: file.lines, ratio: $splitRatio, path: file.path)
                        }
                    } else {
                        ForEach(Array(file.lines.enumerated()), id: \.offset) { i, line in
                            LineView(line: line, target: CodeLocation(path: file.path, line: fileLine(at: i, in: file.lines)))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if file.hiddenLines > 0 {
                    Text("\(file.hiddenLines)줄 더 있음 — 터미널에서 git diff로 확인")
                        .scaledFont(.caption1).foregroundStyle(DiffColors.mutedText)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                }
            }
        }
        // GitHub's file box: its canvas under the lines, so translucent diff colors blend as on github.com
        .background(DiffColors.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DiffColors.border))
    }
}

/// Where the split view's center line sits: the left side's share of a row, one value for every row of
/// every file, stored under `storageKey`.
enum SplitRatio {
    static let storageKey = "diffSplitRatio"
    static let standard = 0.5
    static let bounds = 0.2...0.8
    /// The center line's own width.
    static let line: CGFloat = 1

    /// A stored or dragged value inside `bounds`; anything unreadable is the middle.
    static func clamp(_ v: Double) -> Double {
        v.isFinite ? min(max(v, bounds.lowerBound), bounds.upperBound) : standard
    }

    /// The two sides' widths of a row `total` wide, the line between them.
    static func widths(total: CGFloat, ratio: Double) -> (old: CGFloat, new: CGFloat) {
        let room = max(0, total - line)
        let old = (room * clamp(ratio)).rounded()
        return (old, room - old)
    }

    /// The ratio that puts the line under a pointer at `x` in a row `total` wide.
    static func ratio(atX x: CGFloat, total: CGFloat) -> Double {
        clamp(total > line ? Double((x - line / 2) / (total - line)) : standard)
    }
}

/// One side-by-side row: a hunk header across both sides, or the old line beside the new one, an empty
/// cell standing in for a missing side. The sides split the row at `ratio` and share its taller height.
struct SplitRowView: View {
    let row: SplitRow
    let lines: [DiffLine]
    @Binding var ratio: Double
    /// The file's path; nil: the lines do not navigate.
    var path: String?

    var body: some View {
        switch row {
        case .hunk(let i):
            LineView(line: lines[i], target: target(i)).fixedSize(horizontal: false, vertical: true)
        case .pair(let old, let new):
            SplitColumns(ratio: ratio) {
                side(old, .old)
                Rectangle().fill(DiffColors.border)
                side(new, .new)
            }
            .fixedSize(horizontal: false, vertical: true)
            .overlay { SplitHandle(ratio: $ratio) }
        }
    }

    private func side(_ i: Int?, _ s: LineView.Side) -> some View {
        Group {
            if let i { LineView(line: lines[i], side: s, target: target(i)) } else { DiffColors.emptyCell }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func target(_ i: Int) -> CodeLocation? {
        path.map { CodeLocation(path: $0, line: fileLine(at: i, in: lines)) }
    }
}

/// Old side, center line, new side: widths from `SplitRatio.widths`, all three as tall as the taller side.
private struct SplitColumns: Layout {
    var ratio: Double

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let total = proposal.width ?? 600
        let w = SplitRatio.widths(total: total, ratio: ratio)
        let h = max(subviews[0].sizeThatFits(ProposedViewSize(width: w.old, height: nil)).height,
                    subviews[2].sizeThatFits(ProposedViewSize(width: w.new, height: nil)).height)
        return CGSize(width: total, height: h)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let w = SplitRatio.widths(total: bounds.width, ratio: ratio)
        let xs = [bounds.minX, bounds.minX + w.old, bounds.minX + w.old + SplitRatio.line]
        for (view, (x, width)) in zip(subviews, zip(xs, [w.old, SplitRatio.line, w.new])) {
            view.place(at: CGPoint(x: x, y: bounds.minY), proposal: ProposedViewSize(width: width, height: bounds.height))
        }
    }
}

/// The grab area over the center line: wider than the 1 pt line, a resize cursor on hover, drag to move
/// every row's line, double click for the middle.
private struct SplitHandle: View {
    @Binding var ratio: Double
    @State private var cursor = HeldCursor()
    private static let grab: CGFloat = 7

    var body: some View {
        GeometryReader { geo in
            let total = geo.size.width
            // hover, drag and double click attach to the narrow strip, before it is positioned
            Color.clear
                .frame(width: Self.grab, height: geo.size.height)
                .contentShape(Rectangle())
                .onHover { set(cursor.hover($0)) }
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .named(SplitHandle.space))
                        .onChanged {
                            ratio = SplitRatio.ratio(atX: $0.location.x, total: total)
                            set(cursor.drag(true))
                        }
                        .onEnded { _ in set(cursor.drag(false)) }
                )
                .onDisappear { set(cursor.gone()) }
                // a hidden window hears no more of the pointer: a deselected tab, a closed window
                .background { if cursor.held { WindowHidden { set(cursor.gone()) }.allowsHitTesting(false) } }
                .onTapGesture(count: 2) { ratio = SplitRatio.standard }
                .help("끌어서 좌우 너비 조절 · 더블 클릭하면 가운데로")
                .position(x: SplitRatio.widths(total: total, ratio: ratio).old + SplitRatio.line / 2, y: geo.size.height / 2)
        }
        .coordinateSpace(name: SplitHandle.space)
    }

    private func set(_ change: HeldCursor.Change?) {
        switch change {
        case .take: NSCursor.resizeLeftRight.push()
        case .giveBack: NSCursor.pop()
        case nil: break
        }
    }

    private static let space = "splitRow"
}

/// Whether a handle holds its cursor: taken once while the pointer is on it or it is dragged, given back once
/// when neither, or when the handle is gone.
struct HeldCursor {
    enum Change { case take, giveBack }
    private var hovered = false
    private var dragged = false
    private(set) var held = false

    mutating func hover(_ inside: Bool) -> Change? { hovered = inside; return sync() }
    mutating func drag(_ on: Bool) -> Change? { dragged = on; return sync() }
    mutating func gone() -> Change? { hovered = false; dragged = false; return sync() }

    private mutating func sync() -> Change? {
        let wanted = hovered || dragged
        guard wanted != held else { return nil }
        held = wanted
        return wanted ? .take : .giveBack
    }
}

/// Runs `action` when the window it is in is no longer on screen: ordered out, or a tab that is not the selected
/// one, which stays `isVisible`.
private struct WindowHidden: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> Watch { Watch(action: action) }
    func updateNSView(_ view: Watch, context: Context) { view.action = action }

    final class Watch: NSView {
        var action: () -> Void
        private var observer: NSObjectProtocol?

        init(action: @escaping () -> Void) {
            self.action = action
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        isolated deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        override func viewDidMoveToWindow() {
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window,
                                                       queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        if let self, self.window?.occlusionState.contains(.visible) == false { self.action() }
                    }
                }
            }
        }
    }
}

struct LineView: View {
    enum Side { case old, new }

    let line: DiffLine
    /// nil: the unified view, both numbers in one cell.
    var side: Side?
    /// Where a Command-click on the line goes; nil: the line does not navigate.
    var target: CodeLocation?
    @Environment(ChangesState.self) private var changes: ChangesState?
    @Environment(\.boardFontScale) private var scale
    /// The code text's frame in the line, to find the character under the pointer.
    @State private var textFrame = CGRect.zero
    /// The identifier under the pointer while Command is held: underlined, a pointing hand.
    @State private var hoverWord: Range<Int>?
    @State private var hoverID = UUID()
    @State private var lineSize = CGSize.zero
    /// Where the candidate list points: the click, in the line's unit square.
    @State private var listAnchor = UnitPoint.center

    var body: some View {
        // GitHub's three cells, each painted once on the canvas: numbers, the +/− marker, the code.
        // The caller fixes the height, so in a split row each cell fills the taller side.
        HStack(alignment: .top, spacing: 0) {
            Text(numbers)
                .foregroundStyle(line.kind == .context ? DiffColors.mutedText : DiffColors.text)
                .padding(.horizontal, 8).padding(.vertical, 1)
                .frame(maxHeight: .infinity, alignment: .top)
                .background(numberTint)
            HStack(alignment: .top, spacing: 0) {
                if line.kind == .hunk {
                    Text(line.text).foregroundStyle(DiffColors.mutedText).padding(.leading, 8)
                } else {
                    Text(marker).padding(.horizontal, 4)
                    Text(content)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(diffLineSpace)) } action: { textFrame = $0 }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(DiffColors.text)
            .padding(.vertical, 1)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(tint)
        }
        .scaledFont(.callout, design: .monospaced)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .coordinateSpace(name: diffLineSpace)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { lineSize = $0 }
        .onContinuousHover(coordinateSpace: .named(diffLineSpace)) { hovered($0) }
        .popover(isPresented: listShown, attachmentAnchor: .point(listAnchor), arrowEdge: .bottom) {
            if let list = changes?.candidates { CandidateListView(items: list.items) { changes?.choose($0) } }
        }
        // a line scrolled out of a lazy stack or folded away may never see its hover end
        .onDisappear {
            CommandClick.leave(hoverID)
            showWord(at: nil)
        }
    }

    /// This line's candidate list; closing it (Esc, a click outside) drops the list.
    private var listShown: Binding<Bool> {
        Binding {
            changes?.candidates?.owner == hoverID
        } set: { shown in
            if !shown, changes?.candidates?.owner == hoverID { changes?.candidates = nil }
        }
    }

    private func hovered(_ phase: HoverPhase) {
        guard let target, let changes else { return }
        switch phase {
        case .active(let p):
            let open = {
                listAnchor = UnitPoint(x: lineSize.width > 0 ? p.x / lineSize.width : 0.5, y: lineSize.height > 0 ? p.y / lineSize.height : 1)
                changes.commandClick(target, name: nameUnder(p), owner: hoverID)
            }
            CommandClick.hover(CommandClick.Target(id: hoverID, open: open, refresh: { showWord(at: p) }))
            showWord(at: p)
        case .ended:
            CommandClick.leave(hoverID)
            showWord(at: nil)
        }
    }

    /// Underlines the identifier at `p` while Command alone is held.
    private func showWord(at p: CGPoint?) {
        let range = p.flatMap { CommandClick.isCommandOnly(NSEvent.modifierFlags) ? wordUnder($0) : nil }?.range
        guard range != hoverWord else { return }
        if (range == nil) != (hoverWord == nil) {
            if range == nil { NSCursor.pop() } else { NSCursor.pointingHand.push() }
        }
        hoverWord = range
    }

    private func wordUnder(_ p: CGPoint) -> CodeWord? {
        characterUnder(p).flatMap { identifier(in: $0.shown, at: $0.at, dollar: dollar) }
    }

    private func nameUnder(_ p: CGPoint) -> [String]? {
        characterUnder(p).flatMap { dottedName(in: $0.shown, at: $0.at, dollar: dollar) }
    }

    /// `$` is part of a Java name; in Kotlin it starts a string template.
    private var dollar: Bool {
        !["kt", "kts"].contains(((target?.path ?? "") as NSString).pathExtension)
    }

    /// The code as shown and the Character offset under `p`; nil off the code text, on a hunk header, and
    /// on a line past `syntaxLineLimit`, whose layout would cost a frame per pointer move.
    private func characterUnder(_ p: CGPoint) -> (shown: String, at: Int)? {
        guard line.kind != .hunk, textFrame.contains(p), line.text.utf8.count <= syntaxLineLimit || line.text.count <= syntaxLineLimit
        else { return nil }
        let shown = String(lineContent(line).characters)
        let at = CGPoint(x: p.x - textFrame.minX, y: p.y - textFrame.minY)
        return characterIndex(at: at, in: shown, font: codeFont(scale: scale), width: textFrame.width, height: textFrame.height)
            .map { (shown, $0) }
    }

    private var numbers: String {
        switch side {
        case .old: number(line.old)
        case .new: number(line.new)
        case nil: line.kind == .hunk ? number(nil) + " " + number(nil) : number(line.old) + " " + number(line.new)
        }
    }

    private func number(_ n: Int?) -> String {
        let s = n.map(String.init) ?? ""
        return String(repeating: " ", count: max(0, 5 - s.count)) + s
    }

    private var marker: String {
        switch line.kind {
        case .added: "+"
        case .removed: "−"
        default: " "
        }
    }

    private var content: AttributedString {
        var a = lineContent(line)
        if let r = hoverWord {
            let lo = a.characters.index(a.startIndex, offsetBy: r.lowerBound), hi = a.characters.index(lo, offsetBy: r.count)
            a[lo..<hi].underlineStyle = .single
        }
        return a
    }

    private var tint: Color {
        switch line.kind {
        case .added: DiffColors.addedLine
        case .removed: DiffColors.removedLine
        case .hunk: DiffColors.hunkLine
        case .context: .clear
        }
    }

    private var numberTint: Color {
        switch line.kind {
        case .added: DiffColors.addedNumber
        case .removed: DiffColors.removedNumber
        case .hunk: DiffColors.hunkNumber
        case .context: .clear
        }
    }
}

private let diffLineSpace = "diffLine"

func countColor(_ label: String) -> Color { label.hasPrefix("+") ? DiffColors.treeAddedCount : DiffColors.treeRemovedCount }

/// The text of a diff line. Syntax spans color it; the parts that differ from the paired line sit on the
/// word color, keeping a syntax color only where it reads there. Offsets are into `line.text`, so tabs
/// expand per piece.
func lineContent(_ line: DiffLine) -> AttributedString {
    var chars = Array(line.text)
    // A CRLF file's lines keep their "\r", which lays out as a second line; dropped only from what is drawn,
    // so changes and syntax, cut at `chars.count` below, still index `line.text`.
    if chars.last == "\r" { chars.removeLast() }
    var cuts = Set([0, chars.count])
    for r in line.changes { cuts.formUnion([r.lowerBound, r.upperBound]) }
    for s in line.syntax { cuts.formUnion([s.range.lowerBound, s.range.upperBound]) }
    let bounds = cuts.filter { $0 <= chars.count }.sorted()
    var out = AttributedString()
    // changes and syntax are each sorted and disjoint: one pointer each, so a line costs linear time.
    var c = 0, y = 0
    for (a, b) in zip(bounds, bounds.dropFirst()) where a < b {
        while c < line.changes.count, line.changes[c].upperBound <= a { c += 1 }
        while y < line.syntax.count, line.syntax[y].range.upperBound <= a { y += 1 }
        var piece = AttributedString(displayLine(String(chars[a..<b])))
        let onWord = c < line.changes.count && line.changes[c].contains(a)
        if onWord { piece.backgroundColor = line.kind == .added ? DiffColors.addedWord : DiffColors.removedWord }
        if y < line.syntax.count, line.syntax[y].range.contains(a) {
            piece.foregroundColor = DiffColors.syntax(line.syntax[y].kind, onWord: onWord)
        }
        out += piece
    }
    return out
}
