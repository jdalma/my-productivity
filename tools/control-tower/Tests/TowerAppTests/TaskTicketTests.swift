import SwiftUI
import Testing
@testable import TowerCore
@testable import TowerApp
import TowerTestSupport

private func decoded<T: Decodable>(_ json: String) throws -> T {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return try d.decode(T.self, from: Data(json.utf8))
}

private struct Ticket {
    let path: String

    init() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "tower-ticket-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        path = dir.appending(path: "T1.md").path
    }

    func write(items: [String]) throws {
        let list = items.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
        try "# T1\n\n**What:**\n\(list)\n".write(toFile: path, atomically: true, encoding: .utf8)
    }

    func remove() { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

    var task: String {
        #"{"id":"T1","parent_id":null,"title":"north","ticket_path":"\#(path)","state":"doing","assignee":"dev","reviewer":"rv","priority":100,"created_at":"2026-11-16T07:00:00.000Z","created_by":"pm","progress_summary":{"done_items":[1],"last_note":"half way","last_at":"2026-11-16T07:30:00.000Z"}}"#
    }
}

@MainActor @Observable private final class Clock { var now = Date() }

private struct ShownBoard: View {
    let clock: Clock
    let status: TaskBoardStatus
    let defaults: UserDefaults

    var body: some View {
        TaskBoardView(team: "example", state: state,
                      model: sidebarModel(board: Board(at: "", teams: [], loose: []), history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me"),
                      selectedTask: nil, family: nil, pick: { _ in }, select: { _ in }, openInBoard: { _, _ in }, reload: {})
            .defaultAppStorage(defaults)
    }

    private var state: TaskBoardState {
        var s = TaskBoardState()
        s.apply(.ok(status), at: clock.now)
        return s
    }
}

private struct ShownDetail: View {
    let clock: Clock
    let family: TaskFamily

    var body: some View {
        TaskDetailView(team: "example", line: TaskLine(task: family.root, child: false, reasons: [], findingCount: 0),
                       family: TaskFamilyState(ref: TaskRef(team: "example", task: "T1"), family: family),
                       now: clock.now, workerRow: { _ in nil }, pick: { _ in }, select: { _ in }, reload: {})
    }
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func theListsToDoCountFollowsTheTicket() async throws {
    let ticket = try Ticket(), clock = Clock()
    defer { ticket.remove() }
    try ticket.write(items: ["one", "two"])
    let suite = "local.control-tower.test-ticket-count"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defaults.removePersistentDomain(forName: suite)
    let shown = OffscreenWindow(ShownBoard(clock: clock, status: try decoded(
        #"{"tasks":[\#(ticket.task)],"workers":[],"open_findings":[],"recent":[],"announcements":[]}"#), defaults: defaults), height: 1400)
    defer { shown.close() }
    #expect(try await shown.until { shown.shows("할 일 1/2") })

    try ticket.write(items: ["one", "two", "three"])
    clock.now = Date()
    #expect(try await shown.until { shown.shows("할 일 1/3") })
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func theDetailsToDoListFollowsTheTicket() async throws {
    let ticket = try Ticket(), clock = Clock()
    defer { ticket.remove() }
    try ticket.write(items: ["one", "two"])
    let shown = OffscreenWindow(ShownDetail(clock: clock, family: try decoded(
        #"{"root":\#(ticket.task),"tasks":[\#(ticket.task)],"landings":[],"verdicts":[],"findings":[],"notes":[],"answers":[],"progress":[]}"#)), height: 1400)
    defer { shown.close() }
    #expect(try await shown.until { shown.shows("two") })

    try ticket.write(items: ["one", "two", "a third thing"])
    clock.now += 15
    #expect(try await shown.until { shown.shows("a third thing") })
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes)), arguments: ["", "1111111aaaaaaa"])
func aSubmissionHasACommitLineOnlyWithACommit(commit: String) async throws {
    let task = #"{"id":"T1","parent_id":null,"title":"north","ticket_path":null,"state":"review","assignee":"dev","reviewer":"rv","priority":100,"created_at":"2026-11-16T07:00:00.000Z","created_by":"pm"}"#
    let landing = #"{"id":"T1#1","task_id":"T1","commit":"\#(commit)","check_cmd":"example check","check_result":"ok","report_path":"/tmp/example/report.md","created_at":"2026-11-16T08:00:00.000Z","created_by":"dev"}"#
    let shown = OffscreenWindow(ShownDetail(clock: Clock(), family: try decoded(
        #"{"root":\#(task),"tasks":[\#(task)],"landings":[\#(landing)],"verdicts":[],"findings":[],"notes":[],"answers":[],"progress":[]}"#)), height: 1400)
    defer { shown.close() }
    #expect(try await shown.until { shown.shows("example check") }, "the last submission starts open")
    #expect(shown.shows("커밋 복사") == !commit.isEmpty)
}
