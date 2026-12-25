import AppKit
import SwiftUI
import TowerCore

/// What a diff window shows: one workspace's changes. Workers sharing a folder share its window.
struct DiffTarget: Codable, Hashable {
    var workspace: String
}

/// A workspace's changes in a window of their own (T72): the folder tree beside the diff, the file view over it.
/// Nothing is read until the window opens; then the diff is read again on each board refresh.
struct DiffWindow: View {
    let target: DiffTarget
    let tower: Tower
    @State private var changes = ChangesState()
    @State private var clickMonitor: Any?
    @State private var tabs: [String] = []
    @AppStorage(FontScale.storageKey) private var storedScale = FontScale.standard.value

    var body: some View {
        NavigationSplitView(columnVisibility: Binding { changes.treeVisible ? .all : .detailOnly }
                                                  set: { changes.treeVisible = $0 != .detailOnly }) {
            DiffTreeSidebar(workspace: target.workspace, state: changes)
                .navigationSplitViewColumnWidth(min: 160, ideal: 260, max: 480)
        } detail: {
            detail
        }
        .navigationTitle("변경 · " + abbreviate(target.workspace, home: homeDirectory()))
        .scaledFont(.body)
        .frame(minWidth: 560, minHeight: 360)
        .environment(changes)
        .environment(\.boardFontScale, FontScale(stored: storedScale).value)
        .background { FontScaleAlias(stored: $storedScale) }
        .background(NotRestorable())
        .background(WindowTab(kind: .diff, title: diffTabTitle(workspace: target.workspace, board: tower.board), tabs: $tabs))
        .background(TestWindowPlacement())
        .focusedSceneValue(\.windowNavigation, WindowNavigation(
            escape: ("diff로", { if changes.candidates != nil { changes.candidates = nil } else { changes.history.toDiff() } }),
            back: WindowNavigation.step(changes.history.canGoBack) { changes.history.back() },
            forward: WindowNavigation.step(changes.history.canGoForward) { changes.history.forward() },
            tabs: tabs))
        .onAppear {
            clickMonitor = CommandClick.install()
            tower.windows.diffs.insert(target)
            logAction(.diffOpened)
        }
        .onDisappear {
            tower.windows.diffs.remove(target)
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = nil
        }
    }

    private var detail: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let scope = changes.diff(for: target.workspace).map({ diffScopeLabel(scope: $0.scope, sharers: []) }),
                       !scope.isEmpty {
                        Text(scope).scaledFont(.caption1).foregroundStyle(.secondary)
                    }
                    ChangesView(workspace: target.workspace, at: tower.board?.at ?? "", state: changes)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                // GitHub's page colors: `.primary`/`.secondary` inside read as fgColor-default/-muted
                .foregroundStyle(DiffColors.text, DiffColors.mutedText)
            }
            .background(DiffColors.canvas)
            .accessibilityHidden(changes.history.current != nil)
            .overlay {
                // over the diff, which keeps its scroll position underneath
                if let location = changes.history.current, let top = changes.diff(for: target.workspace)?.toplevel {
                    FileCodeView(toplevel: top, location: location, state: changes)
                }
            }
            .overlay(alignment: .top) {
                if let notice = changes.notice {
                    Text(notice).scaledFont(.callout)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(DiffColors.header, in: .capsule)
                        .overlay(Capsule().strokeBorder(DiffColors.border))
                        .padding(.top, 48)
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: changes.scrollTarget) { _, target in
                guard let target else { return }
                changes.scrollTarget = nil
                // reveal may have just inserted the header (a folded section); scroll once it is laid out
                Task { @MainActor in
                    await Task.yield()
                    withAnimation { proxy.scrollTo(target, anchor: .top) }
                }
            }
        }
    }
}

/// ⌘=, the unshifted key of the 보기 menu's ⌘+: a menu item holds one shortcut.
struct FontScaleAlias: View {
    @Binding var stored: Double

    var body: some View {
        Button("글자 크게") { stored = FontScale(stored: stored).bigger().value }
            .keyboardShortcut(Shortcut.fontBiggerAlias)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }
}

/// Keeps the diff window out of state restoration: a relaunch, a login launch above all, opens no diff window
/// by itself, so it neither shows the Dock icon nor reads git (T72 R1 S1).
struct NotRestorable: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        override func viewDidMoveToWindow() { window?.isRestorable = false }
    }
}

/// The diff window's folder tree: the changed files of each section, or every file of the workspace.
/// Picking a changed file, by click or arrow key, shows it in the diff, an unchanged one in the file view; a double
/// click or Return shows the picked file again.
struct DiffTreeSidebar: View {
    let workspace: String
    @Bindable var state: ChangesState
    /// What a picked line does; the diff window's `state.pick` when nil.
    var pick: ((TreeLine) -> Void)?
    /// The context menu of a line, or of the list where no line is (nil); no menu when nil, as in the diff window.
    var menu: ((TreeLine?) -> AnyView)?
    /// Folds the tree away, from a button beside its picker; no button when nil, as in the diff window.
    var fold: (() -> Void)?
    /// The diff window's tree: it takes the keys when it shows, and shows each file the arrow keys reach. The IDE's
    /// does neither: the terminal keeps the keys, and a file opens on a click, Return or a double click.
    var previews = true

    private struct FullTreeKey: Equatable {
        var mode: TreeMode
        var fetched: Loaded?
    }

    var body: some View {
        FolderTreeList(tree: state.tree, pick: pick ?? state.pick, menu: menu, previews: previews) {
            if treeIsLoading(state.loaded, workspace: workspace) {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if let diff = state.diff(for: workspace) {
                switch state.treeMode {
                case .changed:
                    if let committed = diff.committed { section("커밋됨", committed, .committed) }
                    section("미커밋", diff.uncommitted, .uncommitted)
                case .all:
                    if let full = state.fullTree {
                        ForEach(full.nodes, id: \.path) { TreeNodeRow(node: $0, part: nil, openByDefault: full.changed.contains, tree: state.tree) }
                        if full.truncated {
                            Text("파일이 많아 일부만 표시합니다").scaledFont(.caption1).foregroundStyle(.secondaryText)
                                .help("git 저장소가 아닌 폴더는 파일을 \(folderFileLimit)개까지 읽습니다. node_modules, build 같은 폴더는 읽지 않습니다.")
                        }
                    } else if state.fullTreeFailed {
                        Text("파일 목록을 읽지 못함").scaledFont(.caption1).foregroundStyle(.secondaryText)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            } else if case .failed(let why) = state.loaded?.result {
                failure(why)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 6) {
                Picker("트리", selection: $state.treeMode) {
                    Text("변경된 파일").tag(TreeMode.changed)
                    Text("전체 폴더").tag(TreeMode.all)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help("변경된 파일만, 또는 워크스페이스의 모든 파일(무시된 파일 제외)")
                if let fold {
                    Button("트리 접기", systemImage: "sidebar.right", action: fold)
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("트리를 접어 그 폭을 터미널과 편집기에 줍니다")
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.bar)
        }
        .task(id: FullTreeKey(mode: state.treeMode, fetched: state.fetched)) { await state.loadFullTree() }
    }

    private func failure(_ why: String) -> some View {
        ReadFailure(why: why, workspace: workspace, state: state).scaledFont(.caption1).foregroundStyle(.secondaryText)
    }

    private func section(_ title: String, _ s: DiffSection, _ part: DiffPart) -> some View {
        Section {
            let nodes = changeTree(s)
            if let why = s.failure {
                failure(why)
            } else if nodes.isEmpty {
                Text("변경 없음").scaledFont(.caption1).foregroundStyle(.secondaryText)
            }
            ForEach(nodes, id: \.path) { TreeNodeRow(node: $0, part: part, openByDefault: { _ in true }, tree: state.tree) }
        } header: {
            Text(title).scaledFont(.subheadline, weight: .semibold)
        }
    }
}

/// A folder tree as a sidebar list of `TreeNodeRow`s, in sections or not. While it `previews`, picking a line (click
/// or arrow key) calls `pick`; when not, a click on a file does, the line picked already too. A double click or
/// Return calls it either way.
struct FolderTreeList<Rows: View>: View {
    @Bindable var tree: FolderTreeState
    let pick: (TreeLine) -> Void
    var menu: ((TreeLine?) -> AnyView)?
    var previews = true
    @ViewBuilder let rows: Rows
    @FocusState private var focused: Bool

    var body: some View {
        List(selection: $tree.picked) { rows }
            .listStyle(.sidebar)
            // ↑↓ walk the tree as soon as it shows
            .focused($focused)
            .onAppear { if previews { focused = true } }
            .onChange(of: tree.picked) { _, line in if previews, let line { pick(line) } }
            .environment(\.treeClick, previews ? nil : pick)
            .contextMenu(forSelectionType: TreeLine.self) { lines in menu?(lines.first) } primaryAction: { lines in lines.first.map(pick) }
    }
}

/// The IDE tree's click on a file line, the line picked already too; the diff window's lines get nothing.
private struct TreeClickArea: ViewModifier {
    let line: TreeLine
    let click: ((TreeLine) -> Void)?

    func body(content: Content) -> some View {
        if let click {
            // the whole line, the space between the name and the marks too
            content.contentShape(.rect).simultaneousGesture(TapGesture().onEnded { click(line) })
        } else {
            content
        }
    }
}

/// A tree line and, while it is an open folder, the lines under it; a closed folder builds nothing below it.
extension EnvironmentValues {
    /// The IDE tree's paths (from its top) of files a worker wrote lately (G4 I14 W3); empty in the diff window.
    @Entry var workerWritten: Set<String> = []
    /// What a click on a file line does besides picking it; nil where picking it is enough (the diff window).
    @Entry var treeClick: ((TreeLine) -> Void)? = nil
}

struct TreeNodeRow: View {
    let node: ChangeTreeNode
    let part: DiffPart?
    let openByDefault: (String) -> Bool
    let tree: FolderTreeState
    @Environment(\.workerWritten) private var workerWritten
    @Environment(\.treeClick) private var treeClick

    var body: some View {
        let line = TreeLine(node, part: part)
        if let children = node.children {
            let byDefault = openByDefault(node.path)
            let open = Binding { tree.isOpen(line, byDefault: byDefault) } set: { tree.setOpen(line, $0, byDefault: byDefault) }
            DisclosureGroup(isExpanded: open) {
                if open.wrappedValue {
                    ForEach(children, id: \.path) { TreeNodeRow(node: $0, part: part, openByDefault: openByDefault, tree: tree) }
                }
            } label: {
                Label(node.name, systemImage: "folder").lineLimit(1).truncationMode(.middle)
                    .scaledFont(.caption1).foregroundStyle(.secondaryText)
                    .help(node.path)
            }
            .tag(line)
        } else if case .file(let change) = node.kind {
            HStack(spacing: 4) {
                Text(node.name).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(change == .unchanged ? AnyShapeStyle(.secondaryText) : AnyShapeStyle(.primary))
                Spacer(minLength: 4)
                if workerWritten.contains(node.path) {
                    Image(systemName: "pencil").foregroundStyle(.orange).help("워커가 최근 \(Int(WorkerWrites.window))초 안에 쓴 파일")
                        .accessibilityLabel("워커가 최근에 씀")
                }
                Group { marker(change) }
                    .foregroundStyle(.secondaryText)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(changeMarkLabel(change) ?? "")
            }
            .scaledFont(.caption1, design: .monospaced)
            .help(node.path)
            .modifier(TreeClickArea(line: line, click: treeClick))
            .tag(line)
        }
    }

    @ViewBuilder
    private func marker(_ change: FileChange) -> some View {
        switch change {
        case .lines(let added, let removed):
            ForEach(changeCounts(added: added, removed: removed), id: \.self) { Text($0).foregroundStyle(countColor($0)) }
        case .binary: Text("bin")
        case .untracked: Text("N")
        case .unchanged: EmptyView()
        }
    }
}

/// Before the workspace's first diff comes in, the tree has nothing to show yet: not an empty workspace.
func treeIsLoading(_ loaded: Loaded?, workspace: String) -> Bool { loaded?.workspace != workspace }

/// A file's change mark (+3 −1, N, bin) in words; nil for a file with none.
func changeMarkLabel(_ change: FileChange) -> String? {
    switch change {
    case .lines(let added, let removed):
        [added > 0 ? "\(added)줄 추가" : nil, removed > 0 ? "\(removed)줄 삭제" : nil].compactMap { $0 }.joined(separator: ", ")
    case .binary: "바이너리 파일"
    case .untracked: "새 파일, git이 추적하지 않음"
    case .unchanged: nil
    }
}
