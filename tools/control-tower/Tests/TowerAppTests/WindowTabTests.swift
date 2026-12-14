import AppKit
import Testing
@testable import TowerApp

// The task board and diff windows join the open window of their kind as a tab, whichever window is main, without
// leaving it to AppKit's own tabbing.

@MainActor private func window(_ kind: WindowTabKind?) -> NSWindow {
    _ = NSApplication.shared
    let w = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 400, height: 300), styleMask: [.titled, .closable, .resizable],
                     backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    if let kind { w.tabbingIdentifier = kind.tabbingIdentifier }
    return w
}

@MainActor @Test func aSecondTaskBoardJoinsTheFirstAsATabWhileTheBoardWindowIsMain() {
    let board = window(nil), first = window(.taskBoard), second = window(.taskBoard), diff = window(.diff)
    defer { [board, first, second, diff].forEach { $0.close() } }
    for w in [first, diff, board] { w.orderFront(nil) }
    board.makeMain()
    second.orderFront(nil)
    joinTabGroup(second, among: NSApp.orderedWindows)
    #expect(second.tabGroup?.windows.contains(first) == true)
    #expect(second.tabGroup?.windows.contains(diff) != true, "a diff window is another kind")
    #expect(board.tabGroup?.windows.contains(second) != true)
}

@MainActor @Test func theFirstWindowOfAKindStaysAlone() {
    let only = window(.diff)
    defer { only.close() }
    only.orderFront(nil)
    joinTabGroup(only, among: NSApp.orderedWindows)
    #expect((only.tabGroup?.windows.count ?? 1) == 1)
}

/// ⌘1 to ⌘9 in a tabbed window: its group's tabs in the tab bar's order, by their titles; a blank tab that closes
/// itself (the tab bar's +) is not one.
@MainActor @Test func theNumberKeysGoToTheTabsOfTheWindowInFront() {
    let board = window(nil), first = window(.taskBoard), second = window(.taskBoard), third = window(.taskBoard), blank = window(.taskBoard)
    defer { [board, first, second, third, blank].forEach { $0.close() } }
    for (w, title) in [(first, "alpha"), (second, "beta"), (third, "gamma"), (blank, "")] {
        w.tab.title = title
        w.orderFront(nil)
    }
    first.addTabbedWindow(second, ordered: .above)
    second.addTabbedWindow(third, ordered: .above)
    third.addTabbedWindow(blank, ordered: .above)
    for w in [first, second, third] { WindowTabSelection.shared.tabs.add(w) }

    let lines = windowTabLines(of: second)
    #expect(lines.map(\.title) == ["alpha", "beta", "gamma"])
    lines[2].go()
    #expect(first.tabGroup?.selectedWindow === third)
    lines[0].go()
    #expect(first.tabGroup?.selectedWindow === first)
    #expect(windowTabLines(of: board).isEmpty, "the board window has no tabs: its number keys are the sidebar's lines")
    #expect(windowTabLines(of: nil).isEmpty)
}

@Test func theNumberKeysNameATabInATabbedWindowAndASidebarLineElsewhere() {
    let tabs = ["my-team", "other"], lines = ["t", "solo"]
    #expect(numberKeyTitle(1, tabs: tabs, lines: lines) == "1. my-team")
    #expect(numberKeyTitle(3, tabs: tabs, lines: lines) == "3번째 탭")
    #expect(numberKeyTitle(2, tabs: nil, lines: lines) == "2. solo")
    #expect(numberKeyTitle(3, tabs: nil, lines: lines) == "3번째 팀·터미널")
}
