import Foundation
import Testing
import TowerCore
@testable import TowerApp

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
