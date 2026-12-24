import AppKit
import SwiftUI
import Testing
@testable import TowerCore
@testable import TowerApp
import TowerTestSupport

private let at = "2026-11-02T10:00:00.000Z"

private func session(_ handle: String, cwd: String = "/Users/me/proj") -> Session {
    Session(handle: handle, agent: .claude, pid: 1, cwd: cwd, startedAt: nil, status: .busy, myTurn: false, since: at,
            permissionPrompt: false, title: "", tmux: nil, transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
}

private func worker(_ name: String, _ handle: String) -> Worker {
    Worker(session: session(handle, cwd: "/Users/me/work/\(name)"), workerName: name, role: "worker", description: "", paneId: "%1", alive: true,
           spool: 0, inbox: 0, sentPending: 0, oldestPendingAt: nil, stateFile: nil)
}

private func team(_ name: String, _ workers: [Worker]) -> Team {
    Team(name: name, sessionName: "my-team-\(name)", startedAt: nil, attached: true, workers: workers)
}

private let board = Board(at: at, teams: [
    team("first", [worker("builder", "pane:my-team-first:%1"), worker("checker", "pane:my-team-first:%2")]),
    team("second", [worker("writer", "pane:my-team-second:%1")]),
], loose: [session("pid:9", cwd: "/Users/me/web")])

private let past = HistorySession(id: "id", agent: .claude, title: "old notes", workspace: "/Users/me/notes", branch: nil, createdAt: nil,
                                  updatedAt: at, lastPrompt: nil, transcriptPath: "/t/old.jsonl", live: false,
                                  resumeCommand: ["claude", "--resume", "id"])

private func models(_ query: String) -> BoardModels {
    boardModels(board: board, history: [past], query: query, filter: .claude, historyLimit: historyPageSize, home: "/Users/me")
}

private func row(_ title: String) throws -> RowID {
    try #require(models("").unsearched.liveRows.first { $0.title == title }).id
}

@Test func theScreenShownStaysWhateverIsTypedInTheSearch() throws {
    let shown = try row("builder")
    for query in ["", "builder", "checker", "no such line"] {
        let m = models(query)
        #expect(m.unsearched.liveRows.contains { $0.id == shown }, "\(query): the detail finds its worker")
        #expect(screenTitle(Screen(shown), model: m.unsearched, history: [past], usage: UsageLedger().report(.week)).title == "builder")
        #expect(m.unsearched.teams.map(\.name) == ["first", "second"], "\(query): the task board's menu item finds the team")
    }
    #expect(models("checker").list.liveRows.map(\.title) == ["checker"], "the list still shows what the search found")
}

@Test func theFirstResultIsTheFirstLineTheSearchFound() throws {
    func first(_ query: String) -> RowID? { models(query).firstResult }
    #expect(first("checker") == (try row("checker")), "a worker, not the line of the team it is listed under")
    #expect(first("er") == (try row("builder")), "several: the top one")
    #expect(first(" Second ") == .team("second"), "a team by its name")
    #expect(first("/Users/me/web") == models("").unsearched.agents[0].rows[0].id)
    #expect(first("old notes") == .history(past.transcriptPath), "nothing running: the history's first")
    #expect(first("no such line") == nil)
    #expect(first("  ") == nil, "nothing typed: no result")
}

/// `view` in a window far off every screen, with its toolbar; keys are handed to that window alone.
@MainActor private final class Typing {
    let window: NSWindow

    init(_ view: some View) {
        let host = NSHostingController(rootView: view)
        host.sceneBridgingOptions = .all
        window = NSWindow(contentViewController: host)
        window.setFrame(.init(x: -20000, y: -20000, width: 900, height: 700), display: false)
        window.orderBack(nil)
    }

    func close() { window.contentViewController = nil; window.orderOut(nil) }

    func settle() async throws {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    func until(_ done: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(testPatience)
        while !done(), Date() < end { try await settle() }
        return done()
    }

    /// In the toolbar, which is outside the content view.
    private var field: NSSearchField? {
        func first(_ v: NSView) -> NSSearchField? { v as? NSSearchField ?? v.subviews.lazy.compactMap(first).first }
        return window.contentView?.superview.flatMap(first)
    }

    var searchFieldHasKeyboard: Bool { (window.firstResponder as? NSTextView)?.delegate is NSSearchField }

    func type(_ text: String) async throws {
        #expect(try await until { field != nil })
        #expect(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await settle()
    }

    private func press(_ characters: String, _ code: UInt16) async throws {
        window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: code)))
        try await settle()
    }

    func pressReturn() async throws { try await press("\r", 36) }
    func pressDown() async throws { try await press(String(UnicodeScalar(NSDownArrowFunctionKey)!), 125) }
}

@MainActor @Observable private final class Picked { var task: String? }

private struct ShownBoard: View {
    let picked: Picked
    let defaults: UserDefaults
    var goalOrder: GoalOrderRead?

    var body: some View {
        TaskBoardView(team: "example", state: state, model: models("").unsearched, selectedTask: picked.task, family: nil,
                      pick: { picked.task = $0 }, select: { _ in }, openInBoard: { _, _ in }, reload: {}, goalOrder: goalOrder)
            .defaultAppStorage(defaults)
    }

    private var state: TaskBoardState {
        let tasks = ["north", "south", "south too"].enumerated().map {
            #"{"id":"T\#($0.offset + 1)","parent_id":null,"title":"\#($0.element)","ticket_path":"/tmp/example/t.md","state":"doing","assignee":"dev","reviewer":"rv","priority":100,"constraints":"none"}"#
        }.joined(separator: ",")
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        var s = TaskBoardState()
        let status = try! d.decode(TaskBoardStatus.self, from: Data(#"{"tasks":[\#(tasks)],"workers":[],"open_findings":[],"recent":[],"announcements":[]}"#.utf8))
        s.apply(.ok(status), at: Date(timeIntervalSince1970: 1_000_000))
        return s
    }
}

@MainActor private func shownBoard(_ picked: Picked, in mode: TaskBoardMode) throws -> Typing {
    let suite = "local.control-tower.test-search-\(mode.rawValue)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    var prefs = TaskPanelPrefs()
    prefs.view = mode.rawValue
    defaults.set(storedPanelPrefs(["example": prefs]), forKey: taskPanelPrefsKey)
    let nodes = [("T1", "north"), ("T2", "south"), ("T3", "south too")].map {
        GoalNode(ref: $0.0, task: $0.0, items: nil, after: [], title: $0.1, state: "doing", status: "doing", blockedBy: [])
    }
    let goal = GoalOrder(id: "G1", title: "goal", path: "/tmp/example/G1.md", waves: [nodes], readyNow: [], unregistered: [], cycle: nil, errors: [])
    return Typing(ShownBoard(picked: picked, defaults: defaults, goalOrder: .ok([goal])))
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes)), arguments: [TaskBoardMode.panels, .order]) func theTaskBoardsSearchFieldGoesToTheFirstTaskItFound(mode: TaskBoardMode) async throws {
    let picked = Picked()
    let t = try shownBoard(picked, in: mode)
    defer { t.close() }

    try await t.type("no such task")
    try await t.pressReturn()
    try await t.pressDown()
    #expect(picked.task == nil && t.searchFieldHasKeyboard, "nothing found: nothing opens and the keyboard stays")

    try await t.type("south")
    try await t.pressReturn()
    #expect(try await t.until { picked.task == "T2" && !t.searchFieldHasKeyboard })

    picked.task = nil
    try await t.type("south")
    try await t.pressDown()
    #expect(try await t.until { picked.task == "T2" && !t.searchFieldHasKeyboard })
    try await t.pressDown()
    #expect(try await t.until { picked.task == "T3" }, "the list has the keyboard: its own ↓ goes on from there")

    picked.task = nil
    try await t.type("")
    try await t.pressReturn()
    #expect(picked.task == nil, "nothing typed: Return opens nothing")
    try await t.pressDown()
    #expect(try await t.until { !t.searchFieldHasKeyboard } && picked.task == nil, "nothing typed: ↓ only gives the list the keyboard")
}

@Test func aSearchGoesPastTheCardsOfAFoldedGoal() {
    func goal(_ id: String, _ task: String, state: String?) -> GoalOrder {
        GoalOrder(id: id, title: id, path: "/tmp/example/\(id).md",
                  waves: [[GoalNode(ref: task, task: task, items: nil, after: [], title: "south", state: state, status: "waiting", blockedBy: [])]],
                  readyNow: [], unregistered: [], cycle: nil, errors: [])
    }
    let goals = [goal("G1", "T1", state: "doing"), goal("G2", "T2", state: nil), goal("G3", "T3", state: "doing")]
    #expect(firstFoundCard(goals, query: "south", folds: [:])?.task == "T1")
    #expect(firstFoundCard(goals, query: "south", folds: [goals[0].path: true])?.task == "T3", "G1 is folded, T2 is not on the board")
    #expect(firstFoundCard(goals, query: "north", folds: [:]) == nil)
}
