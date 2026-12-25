import Foundation
import SwiftUI
import Testing
import TowerCore
@testable import TowerApp
import TowerTestSupport

// 터미널 and 편집기 (the head's buttons, the 보기 menu): what they act on, screen by screen.

private func session(_ handle: String, tmux: TmuxRef?) -> Session {
    Session(handle: handle, agent: .claude, pid: 1, cwd: "/w", startedAt: nil, status: .wait, myTurn: false, since: nil,
            permissionPrompt: false, title: "", tmux: tmux, transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
}

private func board(worker: Session, loose: [Session] = []) -> Board {
    let w = Worker(session: worker, workerName: "a", role: "worker", description: "", paneId: worker.tmux?.pane ?? "",
                   alive: true, spool: 0, inbox: 0, sentPending: 0, oldestPendingAt: nil, stateFile: nil)
    return Board(at: "2026-12-10T00:00:00.000Z",
                 teams: [Team(name: "t", sessionName: "my-team-t", startedAt: nil, attached: true, workers: [w])], loose: loose)
}

private func rows(_ b: Board) -> [LiveRow] {
    sidebarModel(board: b, history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me").liveRows
}

@Test func aTeamAndASingleSessionInTmuxSwitchTheirOwnScreen() throws {
    let solo = session("pane:solo:%8", tmux: TmuxRef(session: "solo", window: "@2", pane: "%8"))
    let b = board(worker: session("pane:my-team-t:%1", tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1")), loose: [solo])
    #expect(viewSwitch(for: Screen(.team("t")), board: b, liveRows: rows(b)) == .screen("team:t"))
    let soloRow = try #require(rows(b).first { $0.session.handle == solo.handle })
    #expect(viewSwitch(for: Screen(soloRow.id), board: b, liveRows: rows(b)) == .screen("tmux:solo:@2"))
}

/// A worker's screen is its own terminal, its pane zoomed in the team's window, with the editor in its place on a file.
@Test func aWorkersScreenSwitchesItsOwnPane() throws {
    let b = board(worker: session("pane:my-team-t:%1", tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1")))
    let row = try #require(rows(b).first { $0.teamName == "t" })
    #expect(viewSwitch(for: Screen(row.id), board: b, liveRows: rows(b)) == .screen("pane:%1"))
}

/// The worker's screen shows 터미널 and 편집기 over its terminal: they act on the screen ⇧⌘T and ⇧⌘E act on. A
/// worker outside tmux and a session of no team have no worker's screen.
@Test func aWorkersScreenHasTheSwitchOfItsOwnPane() throws {
    let solo = session("pane:solo:%8", tmux: TmuxRef(session: "solo", window: "@2", pane: "%8"))
    let b = board(worker: session("pane:my-team-t:%1", tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1")), loose: [solo])
    let row = try #require(rows(b).first { $0.teamName == "t" })
    let screen = try #require(workerScreen(of: row, in: b))
    #expect(screen.target.pane == "%1" && screen.target.zoom == true)
    #expect(ViewSwitch.screen(screen.screen) == viewSwitch(for: Screen(row.id), board: b, liveRows: rows(b)))
    let soloRow = try #require(rows(b).first { $0.session.handle == solo.handle })
    #expect(workerScreen(of: soloRow, in: b) == nil)
    let out = board(worker: session("pid:1", tmux: nil))
    #expect(workerScreen(of: try #require(rows(out).first), in: out) == nil)
}

@Test func aScreenWithoutATerminalHasNothingToSwitch() throws {
    let b = board(worker: session("pid:1", tmux: nil), loose: [session("pid:2", tmux: nil)])
    for row in rows(b) { #expect(viewSwitch(for: Screen(row.id), board: b, liveRows: rows(b)) == nil) }
    #expect(viewSwitch(for: Screen(.team("t")), board: b, liveRows: rows(b)) == nil)
    #expect(viewSwitch(for: Screen(.dashboard), board: b, liveRows: rows(b)) == nil)
}

/// F1 to F12 picks a pane; its worker is looked up in the board as it is now, whatever the sidebar's search hides.
@Test func aPickedPaneIsItsWorkersRowInTheWholeBoard() throws {
    let b = board(worker: session("pane:my-team-t:%1", tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1")))
    let row = try #require(rows(b).first { $0.teamName == "t" })
    #expect(workerRow(ofPane: "%1", in: b, home: "/Users/me") == row.id)
    #expect(workerRow(ofPane: "%9", in: b, home: "/Users/me") == nil)
}

// T154: the sidebar's Return and double click, the menu bar's lines and a notification click open the session's screen
// in the app when it has one (a session in tmux); a session outside tmux is still focused in its own terminal.

private let inTmux = session("pane:solo:%8", tmux: TmuxRef(session: "solo", window: "@2", pane: "%8"))
private let outside = session("pid:9", tmux: nil)
private let worker = session("pane:my-team-t:%1", tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1"))

@Test func aSessionInTmuxHasAScreenInTheAppAndOneOutsideNone() throws {
    let b = board(worker: worker, loose: [inTmux, outside])
    #expect(appScreen(of: worker.handle, in: b, home: "/Users/me") == rows(b).first { $0.session.handle == worker.handle }?.id)
    #expect(appScreen(of: inTmux.handle, in: b, home: "/Users/me") == rows(b).first { $0.session.handle == inTmux.handle }?.id)
    #expect(appScreen(of: outside.handle, in: b, home: "/Users/me") == nil)
}

@Test func returnAndDoubleClickOpenTheScreenInTheAppFirst() throws {
    let b = board(worker: worker, loose: [inTmux, outside])
    let m = sidebarModel(board: b, history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me")
    let tmuxRow = try #require(m.liveRows.first { $0.session.handle == inTmux.handle })
    let outsideRow = try #require(m.liveRows.first { $0.session.handle == outside.handle })
    #expect(rowMenuItems(tmuxRow.id, in: m).prefix(2) == [.open, .focus])
    #expect(rowMenuItems(outsideRow.id, in: m).first == .focus)
    #expect(RowMenuItem.open.title == "앱에서 보기")
}

@Test func theMenuBarsLinesOpenTheBoardForASessionInTmux() throws {
    let b = board(worker: worker, loose: [inTmux, outside])
    let m = menuModel(b, history: [], home: "/Users/me")
    let lines = menuSections(m).flatMap(\.lines)
    let rowOf = { (h: String) in rows(b).first { $0.session.handle == h }!.id }
    #expect(lines.contains { $0.target == .board(rowOf(inTmux.handle)) })
    #expect(lines.contains { $0.target == .terminal(handle: outside.handle) })
}

@Test func theMenuBarListsATeamTheAppStartedWithNoTerminalAttached() {
    var b = board(worker: worker)
    b.teams[0].attached = false
    #expect(menuModel(b, history: [], home: "/Users/me").teams.map(\.name) == ["t"])
}

@Test func theNumberKeysNameTheirLinesAndCountTheWholeList() {
    let b = board(worker: worker, loose: [inTmux])
    let all = sidebarModel(board: b, history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me")
    let lines = numberedLines(all)
    #expect(lines.first?.title == "t")
    #expect(lines.count == 2)
}

@Test func theMenuBarIconHasAName() {
    #expect(menuBarAccessibilityLabel(myTurn: 0) == "Control Tower")
    #expect(menuBarAccessibilityLabel(myTurn: 3) == "Control Tower, 내 차례 3")
}

/// U6: a team's line is a list header, out of the list's own arrow keys: ↑ on its first worker picks it, ↓ on it picks
/// that worker again.
@Test func theArrowKeysReachATeamsLine() throws {
    let b = board(worker: worker)
    let m = sidebarModel(board: b, history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me")
    let first = try #require(m.teams.first?.rows.first?.id)
    #expect(teamArrowStep(up: true, selection: first, model: m, expanded: { _ in true }) == .to(.team("t")))
    #expect(teamArrowStep(up: false, selection: .team("t"), model: m, expanded: { _ in true }) == .to(first))
    #expect(teamArrowStep(up: false, selection: .team("t"), model: m, expanded: { _ in false }) == .stay, "a folded team shows no worker, and it is the last line: nothing is picked again")
    #expect(teamArrowStep(up: true, selection: .team("t"), model: m, expanded: { _ in true }) == .to(.dashboard))
}

/// A worker's screen has no head: its line over the terminal has 터미널 and 편집기, then 변경 보기 as a head has
/// them, whichever of the two shows, and 변경 보기 opens the worker's folder's diff.
@MainActor @Test func aWorkersScreenLineHasTheDiffButtonBesideTheSwitch() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-bar-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try "<html></html>".write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
    let state = IdeState(page: URL(fileURLWithPath: dir))
    var opened = 0
    let bar = WorkerScreenBar(state: state, screen: "pane:%1", openDiff: { opened += 1 }).frame(width: 428, height: 30)
    let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 428, height: 30), styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: bar)
    window.contentView = host
    window.orderBack(nil)
    // SwiftUI builds its accessibility tree only after an assistive app has asked the app for it (TeamHeaderClickTests)
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    func assist(_ on: Bool) { _ = NSApplication.shared.perform(assistive, with: on, with: "AXEnhancedUserInterface") }
    assist(true)
    defer { assist(false); window.contentView = nil; window.orderOut(nil) }
    func get(_ o: NSObject, _ name: String) -> Any? {
        let s = NSSelectorFromString(name)
        return o.responds(to: s) ? o.perform(s)?.takeUnretainedValue() : nil
    }
    func nodes(_ o: NSObject) -> [NSObject] { [o] + ((get(o, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(nodes) }
    // the tree comes when the run loop gets to it: the three buttons are waited for, however long that takes
    func buttons() -> [(label: String, node: NSObject)] {
        let end = Date().addingTimeInterval(testPatience)
        while true {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let found = nodes(host).filter { get($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue }
                .map { ((get($0, "accessibilityLabel") as? String) ?? "", $0 as NSObject) }
            if found.count >= 3 || Date() > end { return found }
        }
    }
    for editor in [false, true] {
        state.screens.show(editor: editor, on: "pane:%1")
        let labels = buttons().map(\.label)
        #expect(labels == ["터미널", "편집기", "변경 보기 (⌘D)"], "editor shown: \(editor), \(labels)")
    }
    let diff = try #require(buttons().first { $0.label == "변경 보기 (⌘D)" }?.node)
    let press = NSSelectorFromString("accessibilityPerformPress")
    typealias Press = @convention(c) (NSObject, Selector) -> Bool
    #expect(diff.responds(to: press) && unsafeBitCast(diff.method(for: press), to: Press.self)(diff, press))
    #expect(opened == 1)
    // the three fit the narrowest board window's detail (760 less the sidebar's 300 and the paddings)
    #expect(NSHostingView(rootView: WorkerScreenBar(state: state, screen: "pane:%1", openDiff: {})).fittingSize.width <= 428)
}

private struct CoverProbe: View {
    @Environment(\.terminalCovered) private var covered
    let seen: (Bool) -> Void
    var body: some View { Text("terminal").onChange(of: covered, initial: true) { seen($1) } }
}

/// The terminal under an editor is told so, and told again when its screen shows it.
@MainActor @Test func theTerminalUnderAnEditorKnowsItIsCovered() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-cover-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir + "/work", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try "<html></html>".write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
    let state = IdeState(page: URL(fileURLWithPath: dir))
    var seen: [Bool] = []
    let window = OffscreenWindow(IdeArea(root: dir + "/work", at: "", state: state, screen: "pane:%1",
                                         terminal: AnyView(CoverProbe { seen.append($0) })), height: 300)
    defer { window.close() }
    #expect(try await window.until { seen == [false] })
    state.screens.show(editor: true, on: "pane:%1")
    #expect(try await window.until { seen == [false, true] })
    state.screens.show(editor: false, on: "pane:%1")
    #expect(try await window.until { seen == [false, true, false] })
}

/// The editor's own line of buttons has no 터미널: the way back is the switch over the screen, and ⇧⌘T. Every screen
/// that shows an editor over a terminal (a team's, a worker's, a single session's in tmux) has that switch.
@MainActor @Test func theEditorsBarHasNoTerminalButton() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-idebar-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir + "/work", withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try "<html></html>".write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
    let state = IdeState(page: URL(fileURLWithPath: dir))
    state.screens.show(editor: true, on: "pane:%1")
    let area = IdeArea(root: dir + "/work", at: "", state: state, screen: "pane:%1", terminal: AnyView(Text("terminal")))
        .frame(width: 700, height: 300)
    let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 700, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
    let host = NSHostingView(rootView: area)
    window.contentView = host
    window.orderBack(nil)
    let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")
    func assist(_ on: Bool) { _ = NSApplication.shared.perform(assistive, with: on, with: "AXEnhancedUserInterface") }
    assist(true)
    defer { assist(false); window.contentView = nil; window.orderOut(nil) }
    func get(_ o: NSObject, _ name: String) -> Any? {
        let s = NSSelectorFromString(name)
        return o.responds(to: s) ? o.perform(s)?.takeUnretainedValue() : nil
    }
    func nodes(_ o: NSObject) -> [NSObject] { [o] + ((get(o, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(nodes) }
    // the tree comes when the run loop gets to it: the bar's 저장 is waited for, however long that takes
    var labels: [String] = []
    let end = Date().addingTimeInterval(testPatience)
    repeat {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        labels = nodes(host).filter { get($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue }
            .compactMap { get($0, "accessibilityLabel") as? String }
    } while !labels.contains("저장") && Date() < end
    #expect(labels.contains("저장") && labels.contains("검색"), "the editor's bar is there: \(labels)")
    #expect(!labels.contains("터미널"), "\(labels)")
}

/// ⇧⌘T and the switch's 터미널 go back from the editor on each screen that has both: the same screen key shows the
/// editor and then the terminal again.
@Test func theTerminalComesBackOnEveryScreenWithAnEditorOverIt() throws {
    let solo = session("pane:solo:%8", tmux: TmuxRef(session: "solo", window: "@2", pane: "%8"))
    let b = board(worker: session("pane:my-team-t:%1", tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1")), loose: [solo])
    let worker = try #require(rows(b).first { $0.teamName == "t" }), single = try #require(rows(b).first { $0.session.handle == solo.handle })
    var screens = IdeScreens()
    for screen in [Screen(.team("t")), Screen(worker.id), Screen(single.id)] {
        let key = try #require(viewSwitch(for: screen, board: b, liveRows: rows(b))).screen
        screens.show(editor: true, on: key)
        #expect(screens.showsEditor(key) && !terminalTakesKeyboard(screen, board: b, liveRows: rows(b), screens: screens))
        screens.show(editor: false, on: key)
        #expect(!screens.showsEditor(key) && terminalTakesKeyboard(screen, board: b, liveRows: rows(b), screens: screens))
    }
}
