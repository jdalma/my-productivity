import SwiftUI

// Every key the app's menus and buttons give, in one table: the menus take their key from here and the shortcut list
// (도움말 › 단축키 목록) shows the same rows, so the list cannot drift from the menus (ShortcutTests checks the views).

enum ShortcutSection: String, CaseIterable {
    case view = "보기", terminal = "터미널", move = "이동", editor = "편집기", taskBoard = "작업판", app = "앱"
}

enum Shortcut: CaseIterable {
    case reload, fontBigger, fontBiggerAlias, fontSmaller, fontReset, openDiff, openTaskBoard
    case terminal, terminalFontBigger, terminalFontSmaller, terminalFontReset, terminalSettings
    case lines, escape, back, forward, find, boardSearch
    case editor, quickOpen, findInFiles
    case panels, order, documents, groupUp, groupDown, groupLeft, groupRight
    case openBoard, settings, shortcutList, quit

    var title: String {
        switch self {
        case .reload: "다시 읽기"
        case .fontBigger: "글자 크게 (⌘=도 된다)"
        case .fontBiggerAlias: "글자 크게"
        case .fontSmaller: "글자 작게"
        case .fontReset: "기본 크기"
        case .openDiff: "변경 보기"
        case .openTaskBoard: "작업판 보기"
        case .terminal: "터미널"
        case .terminalFontBigger: "터미널 글자 크게"
        case .terminalFontSmaller: "터미널 글자 작게"
        case .terminalFontReset: "터미널 글자 기본 크기"
        case .terminalSettings: "터미널 설정"
        case .lines: "사이드바의 N번째 팀·단일 터미널 (작업판·변경 창에서는 그 창의 N번째 탭)"
        case .escape: "닫기 (창마다 다름)"
        case .back: "뒤로"
        case .forward: "앞으로"
        case .find: "검색"
        case .boardSearch: "사이드바 검색"
        case .editor: "편집기"
        case .quickOpen: "파일 이름으로 열기"
        case .findInFiles: "파일 내용에서 찾기"
        case .panels: TaskBoardMode.panels.menuTitle
        case .order: TaskBoardMode.order.menuTitle
        case .documents: TaskBoardMode.documents.menuTitle
        case .groupUp: "묶음 위로"
        case .groupDown: "묶음 아래로"
        case .groupLeft: "묶음 왼쪽 단으로"
        case .groupRight: "묶음 오른쪽 단으로"
        case .openBoard: "보드 열기 (메뉴 막대)"
        case .settings: "설정"
        case .shortcutList: "단축키 목록"
        case .quit: "Control Tower 종료"
        }
    }

    var section: ShortcutSection {
        switch self {
        case .reload, .fontBigger, .fontBiggerAlias, .fontSmaller, .fontReset, .openDiff, .openTaskBoard: .view
        case .terminal, .terminalFontBigger, .terminalFontSmaller, .terminalFontReset, .terminalSettings: .terminal
        case .lines, .escape, .back, .forward, .find, .boardSearch: .move
        case .editor, .quickOpen, .findInFiles: .editor
        case .panels, .order, .documents, .groupUp, .groupDown, .groupLeft, .groupRight: .taskBoard
        case .openBoard, .settings, .shortcutList, .quit: .app
        }
    }

    /// The key a view takes; `lines` is several, `Shortcut.line(n)`.
    var shortcut: KeyboardShortcut {
        switch self {
        case .reload: KeyboardShortcut("r")
        case .fontBigger: KeyboardShortcut("+")
        case .fontBiggerAlias: KeyboardShortcut("=")
        case .fontSmaller: KeyboardShortcut("-")
        case .fontReset: KeyboardShortcut("0")
        case .openDiff: KeyboardShortcut("d")
        case .openTaskBoard: KeyboardShortcut("b", modifiers: [.command, .shift])
        case .terminal: KeyboardShortcut("t", modifiers: [.command, .shift])
        case .terminalFontBigger: KeyboardShortcut("+", modifiers: [.command, .option])
        case .terminalFontSmaller: KeyboardShortcut("-", modifiers: [.command, .option])
        case .terminalFontReset: KeyboardShortcut("0", modifiers: [.command, .option])
        case .terminalSettings: KeyboardShortcut(",", modifiers: [.command, .option])
        case .lines: Shortcut.line(1)
        case .escape: KeyboardShortcut(.escape, modifiers: [])
        case .back: KeyboardShortcut("[")
        case .forward: KeyboardShortcut("]")
        case .find: KeyboardShortcut("f")
        case .boardSearch: KeyboardShortcut("k")
        case .editor: KeyboardShortcut("e", modifiers: [.command, .shift])
        case .quickOpen: KeyboardShortcut("p")
        case .findInFiles: KeyboardShortcut("f", modifiers: [.command, .shift])
        // ⌘1 and ⌘2 are the sidebar's lines (`line`); ⌥ beside them, as the task board's 묶음 keys have
        case .panels: KeyboardShortcut("1", modifiers: [.command, .option])
        case .order: KeyboardShortcut("2", modifiers: [.command, .option])
        case .documents: KeyboardShortcut("3", modifiers: [.command, .option])
        case .groupUp: KeyboardShortcut(.upArrow, modifiers: [.command, .option])
        case .groupDown: KeyboardShortcut(.downArrow, modifiers: [.command, .option])
        case .groupLeft: KeyboardShortcut(.leftArrow, modifiers: [.command, .option])
        case .groupRight: KeyboardShortcut(.rightArrow, modifiers: [.command, .option])
        case .openBoard: KeyboardShortcut("b")
        case .settings: KeyboardShortcut(",")
        // ⌘/ is Monaco's comment toggle, which the editor page gets before the menu; ⌥⌘/ is free there
        case .shortcutList: KeyboardShortcut("/", modifiers: [.command, .option])
        case .quit: KeyboardShortcut("q")
        }
    }

    /// The N-th of the sidebar's teams and single terminals, 1 to 9; in a tabbed window, its N-th tab.
    static func line(_ n: Int) -> KeyboardShortcut {
        KeyboardShortcut(KeyEquivalent(Character("\(n)")))
    }

    static func mode(_ m: TaskBoardMode) -> Shortcut {
        switch m {
        case .panels: .panels
        case .order: .order
        case .documents: .documents
        }
    }

    /// Every key this row stands for.
    var keys: [KeyboardShortcut] { self == .lines ? (1...9).map(Shortcut.line) : [shortcut] }

    var label: String { self == .lines ? shortcutLabel(Shortcut.line(1)).dropLast() + "1–9" : shortcutLabel(shortcut) }

    /// The list's rows of a section; the hidden ⌘= is said in ⌘+'s row.
    static func listed(in section: ShortcutSection) -> [Shortcut] {
        allCases.filter { $0.section == section && $0 != .fontBiggerAlias }
    }

    /// Keys taken outside the menus, by the terminal and the editor themselves.
    static let outsideMenus: [(key: String, title: String)] = [
        ("F1–F12", "팀·워커 화면: N번째 워커의 터미널로 (편집기에 키보드가 있을 때는 편집기의 키)"),
        ("클릭", "터미널: 누른 pane을 고름 (창의 배치는 그대로)"),
        ("⌘← ⌘→", "터미널: 입력 줄의 시작과 끝으로 (Ctrl-A, Ctrl-E를 보냄)"),
        ("⌘클릭", "변경 창·파일 보기: 누른 이름의 정의로 이동"),
        ("⇧⌘P", "편집기: 명령 팔레트"),
        ("⌘S", "편집기: 저장 (잠금을 푼 파일)"),
    ]
}

/// The key as a menu shows it: ⌃ ⌥ ⇧ ⌘ in that order, then the key.
func shortcutLabel(_ s: KeyboardShortcut) -> String {
    let mods: [(EventModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
    let key: String = switch s.key {
    case .escape: "⎋"
    case .upArrow: "↑"
    case .downArrow: "↓"
    case .leftArrow: "←"
    case .rightArrow: "→"
    default: String(s.key.character).uppercased()
    }
    return mods.filter { s.modifiers.contains($0.0) }.map(\.1).joined() + key
}

extension View {
    func keyboardShortcut(_ s: Shortcut) -> some View { keyboardShortcut(s.shortcut) }
}

/// 도움말 › 단축키 목록: the table's rows by section, then the keys taken outside the menus.
struct ShortcutListView: View {
    var body: some View {
        ScrollView { ShortcutTable().padding(20).frame(maxWidth: .infinity, alignment: .leading) }
            .frame(minWidth: 420, minHeight: 360)
    }
}

struct ShortcutTable: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(ShortcutSection.allCases, id: \.self) { section in
                group(section.rawValue, Shortcut.listed(in: section).map { ($0.label, $0.title) })
            }
            group("메뉴 밖의 키", Shortcut.outsideMenus)
        }
    }

    private func group(_ title: String, _ rows: [(key: String, title: String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).scaledFont(.headline, weight: .semibold)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 4) {
                ForEach(rows, id: \.key) { row in
                    GridRow {
                        Text(row.key).scaledFont(.body, design: .monospaced).gridColumnAlignment(.trailing)
                        Text(row.title)
                    }
                }
            }
        }
    }
}
