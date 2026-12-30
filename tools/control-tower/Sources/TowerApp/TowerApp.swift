import SwiftUI
import TowerCore

@main
enum Program {
    static func main() {
        // `claude` runs this program before each write of a bot in the terminal: exit code 2 refuses the write
        if let draft = botWriteGuardFolder(CommandLine.arguments) {
            guard let refusal = botWriteRefusal(FileHandle.standardInput.readDataToEndOfFile(), draft: draft) else {
                print(botWriteAllowed)
                exit(0)
            }
            FileHandle.standardError.write(Data((refusal + "\n").utf8))
            exit(2)
        }
        TowerApp.main()
    }
}

struct TowerApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    private var tower: Tower { delegate.tower }

    var body: some Scene {
        MenuBarExtra {
            MenuContent(tower: tower)
        } label: {
            MenuBarLabel(tower: tower)
        }
        .menuBarExtraStyle(.menu)

        Window("Control Tower", id: "board") {
            BoardView(tower: tower)
        }
        .defaultSize(width: 1200, height: 760)
        .commands { TowerCommands(tower: tower) }

        // one window per workspace: opening a workspace's diff again brings its window forward
        WindowGroup("변경", id: "diff", for: DiffTarget.self) { $target in
            if let target { DiffWindow(target: target, tower: tower) } else { ClosesItself() }
        }
        .defaultSize(width: 1100, height: 760)

        // one window per team: opening a team's task board again brings its window forward
        WindowGroup("작업판", id: "taskBoard", for: TaskBoardTarget.self) { $target in
            if let target { TaskBoardWindow(target: target, tower: tower) } else { ClosesItself() }
        }
        .defaultSize(width: 1100, height: 760)

        Settings {
            SettingsView()
        }

        Window("단축키 목록", id: "shortcuts") {
            ShortcutListView()
        }
        .defaultSize(width: 520, height: 640)
    }
}

/// The menu bar icon and waiting count. Always on screen, so it is where a launch or reopen opens the board
/// and where the stored appearance is applied, board window open or not.
private struct MenuBarLabel: View {
    let tower: Tower
    @Environment(\.openWindow) private var openWindow
    @AppStorage(AppearanceChoice.storageKey) private var storedAppearance = AppearanceChoice.system.rawValue

    var body: some View {
        let n = tower.myTurn
        Image(systemName: "antenna.radiowaves.left.and.right")
            .accessibilityLabel(menuBarAccessibilityLabel(myTurn: n))
            .onChange(of: tower.boardOpenRequested, initial: true) { _, requested in
                guard requested else { return }
                tower.boardOpenRequested = false
                OpenWindows.show { openWindow(id: "board") }
            }
            .onChange(of: storedAppearance, initial: true) { _, stored in AppearanceChoice(stored: stored).apply() }
            .onChange(of: tower.taskBoardOpenRequest) { _, target in
                guard let target else { return }
                tower.taskBoardOpenRequest = nil
                OpenWindows.show { openWindow(id: "taskBoard", value: target) }
            }
        if n > 0 { Text("\(n)").accessibilityHidden(true) }
    }
}

/// The menu bar menu, a system menu (T125, MU7): highlight, arrow keys, Return and the shortcuts are the system's.
struct MenuContent: View {
    let tower: Tower
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let error = tower.myTeamError {
            // one short line; the board window shows the whole error (R48 L1)
            Button(menuErrorTitle(error), action: openBoard)
        }
        if let board = tower.board {
            let sections = menuSections(menuModel(board, history: tower.history, home: homeDirectory(), taskBoards: tower.taskBoardStatuses))
            if sections.isEmpty { Text("열린 터미널 없음") }
            ForEach(sections, id: \.title) { section in
                Section(section.title) {
                    ForEach(Array(section.lines.enumerated()), id: \.offset) { _, line in
                        Button { go(line.target) } label: {
                            if let symbol = line.symbol { Label(line.title, systemImage: symbol) } else { Text(line.title) }
                        }
                    }
                }
            }
            Divider()
        }
        Button("보드 열기", action: openBoard).keyboardShortcut(Shortcut.openBoard)
        SettingsLink { Text("설정…") }.keyboardShortcut(Shortcut.settings)
        Button("단축키 목록") { OpenWindows.show { openWindow(id: "shortcuts") } }.keyboardShortcut(Shortcut.shortcutList)
        Divider()
        Button("Control Tower 종료") { NSApp.terminate(nil) }.keyboardShortcut(Shortcut.quit)
    }

    private func go(_ target: MenuItemLine.Target) {
        switch target {
        case .terminal(let handle): tower.focus(handle)
        case .board(let row):
            tower.boardSelectRequest = row
            openBoard()
        case .decision(let team, let id):
            let target = tower.taskPicks.open(team, task: id)
            OpenWindows.show { openWindow(id: "taskBoard", value: target) }
        }
    }

    private func openBoard() { OpenWindows.show { openWindow(id: "board") } }
}

/// The board window's line saying teams are missing because my-team failed; the full text is in the tooltip.
struct MyTeamErrorLine: View {
    let error: String

    var body: some View {
        Label("팀 정보를 읽지 못함: \(error)", systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange)
            .lineLimit(1)
            .truncationMode(.tail)
            .help(error)
    }
}

/// The menu's line for a my-team failure: its first line, cut to `menuErrorLength` characters, and where the whole
/// error is. A menu item has no line limit and no tooltip, so a long error would be one very wide item (R48 L1).
func menuErrorTitle(_ error: String) -> String {
    let first = error.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    let cut = first.count > menuErrorLength ? String(first.prefix(menuErrorLength - 1)) + "…" : first
    return "팀 정보를 읽지 못함: \(cut) · 보드에서 전체 보기"
}

let menuErrorLength = 60

/// Esc in a search field that holds text clears it, as Esc does in a field. The menu's Esc is a key equivalent, and
/// AppKit offers those to the menu before the field sees the key, so the menu does the field's part first (R3 L3).
/// Deleting through the field editor tells the field's delegate, as typing does.
@MainActor func clearSearchForEscape(in window: NSWindow?) -> Bool {
    guard let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor, editor.delegate is NSSearchField,
          !editor.string.isEmpty else { return false }
    editor.selectAll(nil)
    editor.deleteBackward(nil)
    return true
}

/// What the 이동 and 파일 menus do in the key window; a nil action leaves its item disabled.
struct WindowNavigation {
    /// Esc: the window's own label and step back.
    var escape: (label: String, run: () -> Void)?
    var back: (() -> Void)?
    var forward: (() -> Void)?
    var search: (() -> Void)?
    /// The board window's IDE area search panel, by file name and in the files' text (T39).
    var quickOpen: (() -> Void)?
    var findInFiles: (() -> Void)?
    var reload: (() -> Void)?
    /// The selected session's diff window.
    var openDiff: (() -> Void)?
    /// The task board window of the selected worker's team.
    var openTaskBoard: (() -> Void)?
    /// The screen's terminal, or its editor: a team's or a single session's switch; a worker's terminal is its team's.
    var showTerminal: (() -> Void)?
    var showEditor: (() -> Void)?
    /// The sidebar's teams and single terminals in order (`numberedLines`): the number keys go to the Nth.
    var lines: [(title: String, go: () -> Void)] = []
    /// A tabbed window's (a task board's, a diff's): its tabs' titles in order. The number keys go to the Nth tab
    /// there (`windowTabLines`), not to the sidebar's line.
    var tabs: [String]?

    /// A back or forward that is there only when the history has somewhere to go, so its menu item is off when the
    /// window's toolbar button is (R3 L1).
    static func step(_ possible: Bool, _ go: @escaping () -> Void) -> (() -> Void)? { possible ? go : nil }
}

extension FocusedValues {
    @Entry var windowNavigation: WindowNavigation?
}

/// The main menu while a window is open (T73). Edit, Window and the full screen item are the system's; the
/// shortcuts are the ones the windows had as hidden buttons.
struct TowerCommands: Commands {
    let tower: Tower
    @FocusedValue(\.windowNavigation) private var nav
    @FocusedValue(\.panelArrange) private var arrange
    @FocusedValue(\.boardMode) private var boardMode
    @AppStorage(FontScale.storageKey) private var storedScale = FontScale.standard.value
    @AppStorage(DiffLayout.storageKey) private var diffLayout = DiffLayout.unified.rawValue
    @AppStorage(TerminalSettingsKey.size) private var terminalSize = TerminalFontSize.standard.value
    @AppStorage(TerminalSettingsKey.theme) private var terminalTheme = TerminalTheme.bright.rawValue
    @AppStorage(SettingsTab.storageKey) private var settingsTab = SettingsTab.general.rawValue
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .help) {
            Button("단축키 목록") { OpenWindows.show { openWindow(id: "shortcuts") } }.keyboardShortcut(Shortcut.shortcutList)
        }
        CommandGroup(replacing: .newItem) {
            Button("새 팀 만들기…") { tower.newTeam() }
            Divider()
            Button("다시 읽기") { nav?.reload?() }.keyboardShortcut(Shortcut.reload).disabled(nav?.reload == nil)
        }
        CommandGroup(before: .toolbar) {
            let scale = FontScale(stored: storedScale)
            Button("글자 크게") { storedScale = scale.bigger().value }.keyboardShortcut(Shortcut.fontBigger)
            Button("글자 작게") { storedScale = scale.smaller().value }.keyboardShortcut(Shortcut.fontSmaller)
            Button("기본 크기") { storedScale = FontScale.standard.value }.keyboardShortcut(Shortcut.fontReset)
            Divider()
            Picker("diff", selection: $diffLayout) {
                ForEach(DiffLayout.allCases, id: \.self) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.inline)
            Button("변경 보기") { if appTakes(.openDiff) { nav?.openDiff?() } }.keyboardShortcut(Shortcut.openDiff).disabled(nav?.openDiff == nil)
            Button("작업판 보기") { nav?.openTaskBoard?() }.keyboardShortcut(Shortcut.openTaskBoard)
                .disabled(nav?.openTaskBoard == nil)
            Button("터미널") { nav?.showTerminal?() }.keyboardShortcut(Shortcut.terminal)
                .disabled(nav?.showTerminal == nil)
            Button("편집기") { nav?.showEditor?() }.keyboardShortcut(Shortcut.editor)
                .disabled(nav?.showEditor == nil)
            Divider()
            ForEach(TaskBoardMode.offered(orderSupported: boardMode?.orderSupported != false), id: \.self) { m in
                Toggle(m.menuTitle, isOn: Binding { boardMode?.mode == m } set: { if $0 { boardMode?.set(m) } })
                    .keyboardShortcut(Shortcut.mode(m))
                    .disabled(boardMode == nil)
            }
            // a task board's layout (T153; hig §7.4, §8.4): the item names what moves
            Menu("묶음") {
                Button(arrange?.subject.map { "\($0) 위로" } ?? "위로") { arrange?.up?() }
                    .keyboardShortcut(Shortcut.groupUp).disabled(arrange?.up == nil)
                Button(arrange?.subject.map { "\($0) 아래로" } ?? "아래로") { arrange?.down?() }
                    .keyboardShortcut(Shortcut.groupDown).disabled(arrange?.down == nil)
                // a panel to the next column (T154; hig §7.4): off for a task line, and where there is no column to go to
                Button(arrange?.subject.map { "\($0) 왼쪽 단으로" } ?? "왼쪽 단으로") { arrange?.left?() }
                    .keyboardShortcut(Shortcut.groupLeft).disabled(arrange?.left == nil)
                Button(arrange?.subject.map { "\($0) 오른쪽 단으로" } ?? "오른쪽 단으로") { arrange?.right?() }
                    .keyboardShortcut(Shortcut.groupRight).disabled(arrange?.right == nil)
                Divider()
                Button("기본 배치로 되돌리기") { arrange?.reset?() }.disabled(arrange?.reset == nil)
            }
            .disabled(arrange == nil)
            Divider()
        }
        // the terminal's own size beside the board's ⌘+/⌘-/⌘0; its font and colors in Settings › 터미널
        CommandMenu("터미널") {
            let size = TerminalFontSize(stored: terminalSize)
            Button("글자 크게") { terminalSize = size.bigger().value }.keyboardShortcut(Shortcut.terminalFontBigger)
            Button("글자 작게") { terminalSize = size.smaller().value }.keyboardShortcut(Shortcut.terminalFontSmaller)
            Button("기본 크기") { terminalSize = TerminalFontSize.standard.value }.keyboardShortcut(Shortcut.terminalFontReset)
            Divider()
            Picker("테마", selection: $terminalTheme) {
                ForEach(TerminalTheme.allCases, id: \.self) { Text($0.label).tag($0.rawValue) }
            }
            Divider()
            Button("터미널 설정…") {
                settingsTab = SettingsTab.terminal.rawValue
                openSettings()
            }
            .keyboardShortcut(Shortcut.terminalSettings)
        }
        // an editor or a pane terminal keeps its own keys (KeyRouting.swift); WebKit offers them to the page first,
        // and these items stand aside for one the page left
        CommandMenu("이동") {
            // the sidebar's teams and single terminals, skipping a team's workers; in a tabbed window, its tabs
            ForEach(1...9, id: \.self) { n in
                Button(numberKeyTitle(n, tabs: nav?.tabs, lines: nav?.lines.map(\.title) ?? [])) {
                    numberKeyGo(n, nav: nav) { windowTabLines(of: NSApp.keyWindow) }
                }
                .keyboardShortcut(Shortcut.line(n))
                .disabled(!numberKeyEnabled(n, nav: nav))
            }
            Divider()
            Button(nav?.escape?.label ?? "닫기") { if appTakes(.escape), !clearSearchForEscape(in: NSApp.keyWindow) { nav?.escape?.run() } }
                .keyboardShortcut(Shortcut.escape)
                .disabled(nav?.escape == nil)
            Button("뒤로") { if appTakes(.back) { nav?.back?() } }.keyboardShortcut(Shortcut.back).disabled(nav?.back == nil)
            Button("앞으로") { if appTakes(.forward) { nav?.forward?() } }.keyboardShortcut(Shortcut.forward).disabled(nav?.forward == nil)
            Divider()
            Button("검색") { if appTakes(.find) { nav?.search?() } }.keyboardShortcut(Shortcut.find).disabled(nav?.search == nil)
            Button("파일 이름으로 열기") { nav?.quickOpen?() }.keyboardShortcut(Shortcut.quickOpen).disabled(nav?.quickOpen == nil)
            Button("파일 내용에서 찾기") { nav?.findInFiles?() }.keyboardShortcut(Shortcut.findInFiles)
                .disabled(nav?.findInFiles == nil)
        }
    }
}
