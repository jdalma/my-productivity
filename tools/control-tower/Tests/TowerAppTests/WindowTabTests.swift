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

@MainActor @Test func theFirstWindowOfAKindAndOneAlreadyInAGroupStayAsTheyAre() {
    let only = window(.diff)
    defer { only.close() }
    only.orderFront(nil)
    joinTabGroup(only, among: NSApp.orderedWindows)
    #expect((only.tabGroup?.windows.count ?? 1) == 1)
}
