import AppKit
import SwiftUI
import TowerCore

// The board's IDE area (G4 I5, plan K4): the editor with the worktree's folder tree on its right. The editor's files are the worktree's only (D#6 a), read-only until
// unlocked (D#5 b), and the board window's own (D#8 b) while it shows them.

/// One board window's IDE area: the worktree it shows, that worktree's editor (IdeBuffers.swift) and its folder tree.
/// Kept across the detail's redraws and rows. A row of another worktree shows that worktree's editor; the one left
/// waits in `IdeParking` while it holds edits that are not saved, and is dropped otherwise.
@MainActor @Observable
final class IdeState {
    private(set) var session: IdeSession?
    /// The tree's diff and file list, read as the diff window reads them. Its tree starts on every folder, where the
    /// diff window's starts on the changed files.
    let changes: ChangesState = {
        let c = ChangesState(reads: .ide)
        c.treeMode = .all
        return c
    }()
    /// The editor for a root: the built page's, nil when editor-web was not built. Tests give their own.
    @ObservationIgnored private let makeEditor: @MainActor (String) -> EditorController?

    @ObservationIgnored private let log: @MainActor (ActionEvent) -> Void

    init(makeEditor: @escaping @MainActor (String) -> EditorController?, log: @escaping @MainActor (ActionEvent) -> Void = logAction) {
        self.makeEditor = makeEditor
        self.log = log
    }

    /// `page`: the built editor page; tests give a stand-in.
    convenience init(page: URL? = editorPageFolder, log: @escaping @MainActor (ActionEvent) -> Void = logAction) {
        self.init(makeEditor: { root in page.map { EditorController(roots: [root], page: $0) } }, log: log)
    }

    var editor: EditorController? { session?.editor }
    var buffers: EditorBuffers { session?.buffers ?? EditorBuffers() }
    /// The real path of the file the editor shows: a worktree's buffer, or one a task board link showed (D#17).
    var shown: String? { session?.outside ?? buffers.shown }
    var readOnly: Bool { session?.outside != nil ? true : shown.flatMap { buffers.files[$0]?.readOnly } ?? true }
    /// A task board link's file waiting for this window to show its worktree (D#17).
    @ObservationIgnored private var pending: IdeOpenRequest?
    /// The open findings of the task a link came from, beside their lines in whichever file the editor shows (G4 W5).
    private(set) var findingMarks: [FindingMark] = []
    var status: String { session?.status ?? "" }
    /// The buffer the editor shows; nil while a task board link's file is in its place.
    var shownBuffer: String? { session?.outside == nil ? buffers.shown : nil }
    var banner: EditorBanner? { shownBuffer == nil ? nil : buffers.banner }
    /// One open file needs no tab, except while a link's file is in its place: the tab is the way back to it.
    var showsTabs: Bool { buffers.tabs.count > 1 || (shownBuffer == nil && !buffers.tabs.isEmpty) }

    /// Which of the terminal and the editor each screen with a terminal shows.
    var screens = IdeScreens()
    /// The screen the area is on when it has a terminal in the editor's place; nil on a worker's screen.
    var screen: String?

    /// A file opened on a screen with a terminal shows the editor there.
    private func opened() {
        if let screen { screens.show(editor: true, on: screen) }
    }

    /// The worker of the code shown, named in the warning of a file it just wrote (W3).
    var worker: String? { didSet { session?.worker = worker } }

    /// The tree's paths (from its top) of the files a worker wrote lately (W3).
    var workerWritten: Set<String> {
        guard let session, let top = changes.diff(for: session.root)?.toplevel else { return [] }
        let prefix = (realPath(top) ?? top) + "/"
        return Set(session.writes.last.keys.compactMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil })
    }

    /// The warning before unlocking the shown file while a worker's write of it is recent (W3); nil otherwise.
    var unlockWarning: String? {
        guard readOnly, let shown else { return nil }
        return session?.writtenWarning(shown)
    }

    /// Shows `root`'s files: its waiting editor, edits and all, or a new one. The editor left goes as in `leave`.
    func show(root: String) {
        onScreen = true
        guard root != session?.root else { return }
        if let session { lastShown[session.root] = session.outside != nil ? link.map(Shown.link) : session.buffers.shown.map(Shown.file) }
        leave()
        searching = nil
        changes.select(workspace: root)
        session = IdeParking.session(for: root, makeEditor: makeEditor)
        session?.worker = worker
        session?.editor?.onSearch = { [weak self] in self?.search($0) }
        if let pending, pending.root == root {
            Task { await take(pending) }
        } else if let session, session.outside == nil, session.buffers.shown == nil, let last = lastShown[root] {
            Task {
                switch last {
                case .file(let path):
                    await session.open(path)
                    await sendMarkers()
                case .link(let request): await show(request, in: session)
                }
            }
        }
    }

    /// What an editor showed: a file of its worktree, or a task board link's file, which is no buffer of its own.
    private enum Shown {
        case file(String)
        case link(IdeOpenRequest)
    }

    /// What each worktree's editor showed when this window left it. An editor with no edits to keep is dropped
    /// then, and a screen that showed the editor still does when the window comes back: the file opens again there.
    @ObservationIgnored private var lastShown: [String: Shown] = [:]
    /// The link whose file the editor shows, while it shows one (`session.outside`).
    @ObservationIgnored private var link: IdeOpenRequest?

    /// A task board link (D#17): its file read-only at its line, in this window's editor once it shows `root`.
    func take(_ request: IdeOpenRequest) async {
        guard let session, session.root == request.root else { return pending = request }
        pending = nil
        log(.editorLinkOpened)
        repeats.note(request.target.editorPath)
        opened()
        await show(request, in: session)
    }

    private func show(_ request: IdeOpenRequest, in session: IdeSession) async {
        // the markers' places run git: off the main actor, with the file's read
        let (found, command) = await Task.detached {
            (marks(of: request.findings, workerCwd: request.root), targetOpen(request.target))
        }.value
        findingMarks = found
        await session.show(command)
        // a link that could not be read shows nothing: the one shown before stays the one to show again
        if command != nil, session === self.session { link = request }
        await sendMarkers()
    }

    // ponytail: the shown file's markers, sent as it opens; a tab shown again keeps the ones its model had
    private func sendMarkers() async {
        guard let editor, let shown else { return }
        await editor.send(.setMarkers(path: shown, markers: editorMarkers(for: shown, marks: findingMarks)))
    }

    /// The area left the window (a row with no tmux pane, the window closed): an editor with edits that are not saved
    /// waits for the next area of its worktree; one without stays here, as before.
    func areaGone() {
        onScreen = false
        if let session, IdeParking.park(session) { self.session = nil }
    }

    /// The window closed: its editor goes as in `leave`. A later `show` starts afresh.
    func close() {
        onScreen = false
        leave()
        session = nil
        lastShown = [:]
    }

    /// Lets go of the editor: one with edits that are not saved waits in `IdeParking`, its servers stopped until it
    /// shows again (T41); any other is gone, and its language servers stop (K12: a root no longer shown has none).
    private func leave() {
        guard let session else { return }
        if !IdeParking.park(session) { session.editor?.close() }
    }

    @ObservationIgnored private var repeats = RepeatGuard()

    /// A tree line picked: a file opens in the editor, a folder does nothing.
    func pick(_ line: TreeLine) {
        guard !line.isFolder, let session, let top = changes.diff(for: session.root)?.toplevel,
              repeats.allows(top + "/" + line.path) else { return }
        log(.editorFileOpened)
        opened()
        Task {
            await session.open(top + "/" + line.path)
            await sendMarkers()
        }
    }

    /// A tab picked: its file shows, and the tree's next click on another file is no repeat.
    func showTab(_ path: String) {
        repeats.note(path)
        Task { await session?.open(path) }
    }

    /// The search panel in the tree's place (T39): what it looks for; nil while the tree shows.
    var searching: SearchMode? {
        didSet {
            guard let searching, searching != oldValue else { return }
            log(searching == .files ? .searchFilesOpened : .searchTextOpened)
        }
    }

    /// Whether the area is in the window: the menu's ⌘P and ⌘⇧F open the panel only then.
    private(set) var onScreen = false
    var canSearch: Bool { onScreen && session != nil }

    /// ⌘P, ⌘⇧F: the panel, for the worktree shown. Nothing when the area shows none.
    func search(_ mode: SearchMode) {
        if canSearch { searching = mode }
    }

    /// A search result picked: `path` (from the worktree) opens read-only at `line`, as a tree line's file does.
    /// A file found by name (no line) closes the panel; text hits stay for the next one.
    func openFound(_ path: String, line: Int?) async {
        guard let session else { return }
        log(.searchResultPicked)
        opened()
        if line == nil { searching = nil }
        repeats.note(session.root + "/" + path)
        await session.open(session.root + "/" + path, line: line)
        await sendMarkers()
    }

    /// A file operation from the tree's menu (I9), then the tree read again.
    func fileOp(_ op: IdeSession.FileOp) async {
        guard let session else { return }
        await session.run(op)
        await changes.load(workspace: session.root)
        await changes.loadFullTree()
    }
}

/// The editor with its folder tree; `at` is the board's refresh, which reads the tree's diff again.
/// With a `terminal` (a team's screen, a single session's in tmux), the terminal is in the editor's place until a file
/// opens on `screen`. It stays in the window under the editor, so its tmux client keeps its size and its connection.
struct IdeArea: View {
    let root: String
    /// The worker whose code this is, for the warning of a file it just wrote.
    var worker: String?
    let at: String
    @Bindable var state: IdeState
    var screen: String?
    var terminal: AnyView?
    /// The warning asked before unlocking a file a worker just wrote.
    @State private var unlockAsked: String?
    @AppStorage(IdeLayout.storageKey) private var stored = ""

    var body: some View {
        let layout = IdeLayout(stored: stored)
        GeometryReader { geo in
            HStack(spacing: 0) {
                mainColumn.frame(maxWidth: .infinity)
                switch layout.side(total: geo.size.width, searching: state.searching != nil) {
                case .folded:
                    Divider()
                    VStack {
                        Button("트리 펴기", systemImage: "sidebar.right") { toggleTree() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("변경된 파일·전체 폴더 트리 펴기")
                            .padding(.top, 8)
                        Spacer()
                    }
                    .frame(width: IdeLayout.foldedWidth)
                    .background(.bar)
                case .tree(let width):
                    DragLine(at: width) { change($0) { $0.treeWidth = $1 } }
                    Group {
                        // the search panel in the tree's place (T39); ⌘P or ⌘⇧F again starts it afresh in that mode
                        if let mode = state.searching {
                            SearchPanel(root: root, mode: mode) { path, line in Task { await state.openFound(path, line: line) } }
                                close: { state.searching = nil }
                                .id(mode)
                        } else {
                            DiffTreeSidebar(workspace: root, state: state.changes, pick: state.pick,
                                            menu: { line in AnyView(IdeTreeMenu(line: line, state: state)) },
                                            fold: toggleTree, previews: false)
                                .environment(\.workerWritten, state.workerWritten)
                        }
                    }
                    .frame(width: width)
                }
            }
        }
        .task(id: "\(root) \(at)") {
            state.show(root: root)
            await state.changes.refresh(workspace: root)
        }
        .onDisappear { state.areaGone() }
        .onChange(of: worker, initial: true) { state.worker = $1 }
        .onChange(of: screen, initial: true) { state.screen = $1 }
        .sheet(isPresented: Binding { state.session?.comparing != nil } set: { if !$0 { state.session?.comparing = nil } }) {
            if let file = state.session?.comparing { IdeCompare(file: file) { state.session?.comparing = nil } }
        }
    }

    private func toggleTree() { change(0) { l, _ in l.treeShown.toggle() } }

    private func change(_ value: Double, _ apply: (inout IdeLayout, Double) -> Void) {
        var layout = IdeLayout(stored: stored)
        apply(&layout, value)
        stored = layout.stored
    }

    @ViewBuilder private var mainColumn: some View {
        if let terminal, let screen {
            ZStack {
                terminal
                if state.screens.showsEditor(screen) { editorColumn.background(.background) }
            }
            // the terminal under the editor keeps no keyboard: what the user types next never reaches it unseen
            .onChange(of: state.screens.showsEditor(screen)) { _, editor in
                if editor, let window = NSApp.keyWindow, window.firstResponder is AttachTerminalView { window.makeFirstResponder(nil) }
            }
        } else {
            editorColumn
        }
    }

    private var editorColumn: some View {
        VStack(spacing: 0) {
            bar.padding(.horizontal, 8).padding(.vertical, 4)
            Divider()
            if state.showsTabs {
                IdeTabs(buffers: state.buffers, shown: state.shownBuffer, written: state.session.map { Set($0.writes.last.keys) } ?? []) { state.showTab($0) }
                Divider()
            }
            if let banner = state.banner {
                IdeBanner(banner: banner, copy: { Task { await state.session?.copyShown() } }) { choice in
                    Task { await state.session?.choose(choice) }
                }
                Divider()
            }
            if let shown = state.shownBuffer, let problem = state.buffers.files[shown]?.saveProblem {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Text(splitPath(shown).name + " · " + problem).scaledFont(.callout).lineLimit(2)
                    Spacer(minLength: 8)
                    Button("닫기") { state.session?.dismissSaveProblem(shown) }
                }
                .controlSize(.small)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.yellow.opacity(0.12))
                .accessibilityElement(children: .contain)
                .accessibilityLabel("저장 실패 알림")
                Divider()
            }
            if let editor = state.editor {
                EditorSlot(editor: editor)
                    .overlay {
                        if state.shown == nil {
                            Text(editorPlaceholder(treeShown: IdeLayout(stored: stored).treeShown)).foregroundStyle(.secondaryText)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.background)
                        }
                    }
            } else {
                Text("편집기 페이지가 빌드되지 않았습니다 (editor-web에서 npm run build)").foregroundStyle(.secondaryText)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 8) {
            if let shown = state.shown {
                let words = IdeTabs.spoken(state.buffers.files[shown], written: false)
                Text(abbreviate(shown, home: homeDirectory()) + (state.buffers.files[shown]?.dirty == true ? " •" : ""))
                    .scaledFont(.caption1, design: .monospaced).lineLimit(1).truncationMode(.head)
                    .help(words.isEmpty ? shown : shown + "\n" + words)
                    .accessibilityValue(words)
            } else {
                Text("편집기").scaledFont(.headline, weight: .semibold)
            }
            Spacer(minLength: 8)
            Text(state.status).scaledFont(.caption1).foregroundStyle(.secondaryText).lineLimit(1)
            Button(state.readOnly ? "잠금 해제" : "잠그기", systemImage: state.readOnly ? "lock" : "lock.open") {
                if let warning = state.unlockWarning { unlockAsked = warning } else { Task { await state.session?.toggleLock() } }
            }
            .confirmationDialog(unlockAsked ?? "", isPresented: Binding { unlockAsked != nil } set: { if !$0 { unlockAsked = nil } }) {
                Button("잠금 해제") { Task { await state.session?.toggleLock() } }
            } message: {
                Text("워커가 이 파일을 계속 고치는 중일 수 있습니다. 지금 고치면 워커의 다음 편집이 실패하거나 내 편집을 덮을 수 있습니다.")
            }
            .disabled(state.shown == nil || state.session?.outside != nil)
            .help(state.session?.outside != nil ? "작업판 링크로 연 파일은 읽기 전용입니다"
                  : "작업 트리 파일은 읽기 전용으로 열립니다. 풀면 이 파일을 고쳐 저장할 수 있습니다")
            Button("저장", systemImage: "square.and.arrow.down") { Task { await state.session?.save() } }
                .disabled(state.shown == nil || state.readOnly)
                .help("저장 (편집기 안에서 ⌘S)")
            Button("검색", systemImage: "magnifyingglass") { state.searching = state.searching == nil ? .files : nil }
                .help("이 작업 트리에서 파일 이름으로 열기 (⌘P), 내용에서 찾기 (⌘⇧F)")
            Button("트리", systemImage: "sidebar.right") { toggleTree() }
                .help("폴더 트리 보이기/숨기기")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
    }
}

/// '터미널' and '편집기' in the head of a screen whose IDE area has a terminal; the one shown stands out.
struct TerminalEditorSwitch: View {
    @Bindable var state: IdeState
    let screen: String

    var body: some View {
        let editor = state.screens.showsEditor(screen)
        let unsaved = unsavedEditsText(state.buffers.unsaved.count)
        HStack(spacing: 4) {
            choice("터미널", "terminal", shown: !editor, help: "터미널을 봅니다 (⌘⇧T)") { state.screens.show(editor: false, on: screen) }
            choice(unsaved == nil ? "편집기" : "편집기 •", "doc.text", shown: editor,
                   help: (unsaved.map { $0 + ". " } ?? "") + "편집기를 봅니다 (⌘⇧E). 오른쪽 트리에서 파일을 누르면 열립니다") {
                state.screens.show(editor: true, on: screen)
            }
            // the dot is for the eye: VoiceOver hears the count in the value
            .accessibilityLabel("편집기")
            .accessibilityValue(unsaved ?? "")
        }
    }

    // an outline, not .borderedProminent: that one turns as gray as the other while the window is not key
    private func choice(_ title: String, _ symbol: String, shown: Bool, help: String,
                        action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .buttonStyle(.bordered)
            .overlay { if shown { RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2) } }
            .help(help)
            .accessibilityAddTraits(shown ? .isSelected : [])
    }
}

/// The line between the editor and the tree, which a drag moves: `at` is the tree's width when the drag began,
/// `moved` gets the width it asks for.
private struct DragLine: View {
    let at: Double
    let moved: (Double) -> Void
    @State private var dragFrom: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: IdeLayout.line)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(.rect)
                    .background(ResizeLeftRightCursor())
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let from = dragFrom ?? at
                                dragFrom = from
                                moved(from - drag.translation.width)
                            }
                            .onEnded { _ in dragFrom = nil }
                    )
                    .help("끌어서 트리 폭 조절")
            }
            .zIndex(1)
    }
}

/// Shows the left-right resize cursor over its bounds and lets clicks through to the SwiftUI view above it.
private struct ResizeLeftRightCursor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Area() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Area: NSView {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

// MARK: - The tree's file menu (G4 I9)

/// The absolute path of a new file or folder `name` made from `line`'s menu: in the line's folder, beside a file's
/// line, or in `root` where no line is. `name` may hold folders (`a/b.swift`); `toplevel` is what the tree's paths are from.
func newPath(_ name: String, from line: TreeLine?, toplevel: String, root: String) -> String {
    let folder = line.map { toplevel + "/" + ($0.isFolder ? $0.path : String(splitPath($0.path).dir.dropLast())) } ?? root
    return (folder.hasSuffix("/") ? String(folder.dropLast()) : folder) + "/" + name
}

/// Asks for a name in a dialog; nil when cancelled or left empty.
@MainActor func askName(_ title: String, initial: String = "", note: String = "") -> String? {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = note
    let field = NSTextField(string: initial)
    field.frame = NSRect(x: 0, y: 0, width: 320, height: 22)
    alert.accessoryView = field
    alert.addButton(withTitle: "확인")
    alert.addButton(withTitle: "취소")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let name = field.stringValue.trimmingCharacters(in: .whitespaces)
    return name.isEmpty ? nil : name
}

/// The context menu of the board window's worktree tree: make, rename, trash. Everything but the lock is off until
/// the user unlocks file operations for this worktree (D#5 b).
struct IdeTreeMenu: View {
    let line: TreeLine?
    let state: IdeState

    var body: some View {
        let locked = state.session?.fileOpsLocked ?? true
        Button(locked ? "파일 작업 잠금 해제" : "파일 작업 잠그기") { Task { await state.session?.toggleFileOps() } }
        Divider()
        Group {
            Button("새 파일…") { make(folder: false) }
            Button("새 폴더…") { make(folder: true) }
            if let line {
                Button("이름 변경…") {
                    guard let path = absolute(line), let name = askName("이름 변경", initial: splitPath(line.path).name) else { return }
                    Task { await state.fileOp(.rename(path, to: name)) }
                }
                Button("휴지통으로 이동") {
                    guard let path = absolute(line) else { return }
                    Task { await state.fileOp(.trash(path)) }
                }
            }
        }
        .disabled(locked)
    }

    private var toplevel: String? { state.session.flatMap { state.changes.diff(for: $0.root)?.toplevel } }

    private func absolute(_ line: TreeLine) -> String? { toplevel.map { $0 + "/" + line.path } }

    private func make(folder: Bool) {
        guard let root = state.session?.root, let toplevel,
              let name = askName(folder ? "새 폴더" : "새 파일", note: folder ? "폴더는 파일이 생긴 뒤에 트리에 보입니다 (git이 빈 폴더를 세지 않음)" : "이름에 /를 넣으면 폴더도 만듭니다") else { return }
        let path = newPath(name, from: line, toplevel: toplevel, root: root)
        Task { await state.fileOp(folder ? .newFolder(path) : .newFile(path)) }
    }
}

/// A file:line a task board text names, for the board window's editor of `root` (the assignee's worktree) to show
/// read-only (G4 I12, D#17), with its task's open findings to mark (W5).
struct IdeOpenRequest: Equatable, Sendable {
    var root: String
    var target: FileTarget
    var findings: [FindingPlace]
}

extension EnvironmentValues {
    /// Opens a file:line a task board text names in the board window's editor (D#17); nil where it has nowhere to open.
    @Entry var openTargetInIde: ((FileTarget) -> Void)?
}

/// The empty editor's line: where to find a file, the tree folded or not.
func editorPlaceholder(treeShown: Bool) -> String {
    treeShown ? "오른쪽 트리에서 파일을 고르세요" : "오른쪽의 트리 펴기 버튼으로 트리를 열어 파일을 고르세요 (⌘P로 이름 찾기)"
}

/// A double click on a tree line is two clicks and a primary action: the same key asked again within `window`
/// seconds (the system's double click interval) is let through once.
struct RepeatGuard {
    let window: TimeInterval
    private var last: (key: String, at: Date)?

    init(window: TimeInterval = NSEvent.doubleClickInterval) { self.window = window }

    mutating func allows(_ key: String, at now: Date = Date()) -> Bool {
        if let last, last.key == key, now.timeIntervalSince(last.at) < window { return false }
        last = (key, now)
        return true
    }

    /// `key` opened another way: what `allows` compares the next ask with.
    mutating func note(_ key: String, at now: Date = Date()) { last = (key, now) }
}
