import AppKit
import SwiftUI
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

/// ⌘N goes to the N-th tab in a tabbed window and to the sidebar's N-th line elsewhere, and nowhere past the last.
@MainActor @Test func aNumberKeyGoesToATabInATabbedWindowAndToASidebarLineElsewhere() {
    var went: [String] = []
    let lines: [(title: String, go: () -> Void)] = ["t", "solo"].map { name in (name, { went.append("line " + name) }) }
    let tabs: [(title: String, go: () -> Void)] = ["a", "b", "c"].map { name in (name, { went.append("tab " + name) }) }
    var tabsRead = 0
    let now = { tabsRead += 1; return tabs }

    let board = WindowNavigation(lines: lines)
    numberKeyGo(2, nav: board, tabs: now)
    numberKeyGo(3, nav: board, tabs: now)
    #expect(went == ["line solo"] && tabsRead == 0, "the board window: the sidebar's lines, and no third one")
    #expect(numberKeyEnabled(2, nav: board) && !numberKeyEnabled(3, nav: board))

    // the menu knows two tabs; a third joined since, and the key goes by the tabs as they are
    let tabbed = WindowNavigation(lines: lines, tabs: ["a", "b"])
    numberKeyGo(1, nav: tabbed, tabs: now)
    numberKeyGo(3, nav: tabbed, tabs: now)
    numberKeyGo(4, nav: tabbed, tabs: now)
    #expect(went == ["line solo", "tab a", "tab c"], "a tabbed window: its tabs, not the lines, and no fourth one")
    #expect(numberKeyEnabled(2, nav: tabbed) && !numberKeyEnabled(3, nav: tabbed))

    numberKeyGo(1, nav: nil, tabs: now)
    #expect(went.count == 3 && !numberKeyEnabled(1, nav: nil), "no window in front")
}

/// Each tab of a group keeps the titles of the group's tabs, in the tab bar's order, as tabs join and a title changes.
@MainActor @Test func aTabKeepsTheTitlesOfItsGroupsTabs() async throws {
    final class Titles { var value: [String] = [] }
    // a kind of its own: the test steps aside while it waits, and a window another test shows meanwhile is no tab of it
    let tabbing = "local.control-tower.test-\(UUID().uuidString)"
    func tab(_ title: String) -> (window: NSWindow, probe: WindowTab.Probe, titles: Titles) {
        let w = window(nil), titles = Titles()
        let probe = WindowTab.Probe(tabbing: tabbing, title: title, tabs: Binding { titles.value } set: { titles.value = $0 })
        w.contentView?.addSubview(probe)
        w.orderFront(nil)
        return (w, probe, titles)
    }
    // the probe joins its group and reads the tabs a hop later, on the main queue: the test steps aside for it
    // it goes on as soon as the condition holds; the limit is only for a run that never gets there
    func eventually(_ what: String, _ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(60)
        while !done() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(20)) }
        #expect(done(), "timed out: \(what)")
    }
    // another test's task board, on screen all the while
    let stranger = window(.taskBoard)
    defer { stranger.close() }
    stranger.tab.title = "stranger"
    stranger.orderFront(nil)
    WindowTabSelection.shared.tabs.add(stranger)
    let first = tab("alpha")
    defer { first.window.close() }
    try await eventually("a window alone has its one tab") { first.titles.value == ["alpha"] }
    let second = tab("beta")
    defer { second.window.close() }
    try await eventually("both tabs know both") { first.titles.value == ["alpha", "beta"] && second.titles.value == ["alpha", "beta"] }
    #expect(first.window.tabGroup?.windows.count == 2)
    second.probe.title = "gamma"
    try await eventually("both tabs know the new title") { first.titles.value == ["alpha", "gamma"] && second.titles.value == ["alpha", "gamma"] }
}
