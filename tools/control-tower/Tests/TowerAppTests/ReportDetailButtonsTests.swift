import Foundation
import os
import Testing
@testable import TowerApp
@testable import TowerCore

// The detail's conversion runs (T66): a second press while one goes runs nothing, and a failure is kept to show.

private func landing() throws -> TaskBoardLanding {
    let json = #"{"id":"T9#1","task_id":"T9","commit":"","focus":[],"closes":[],"deployed":null,"report_path":"문서를 썼다."}"#
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(TaskBoardLanding.self, from: Data(json.utf8))
}

@MainActor @Test(.timeLimit(.minutes(3))) func aSecondPressWhileARunGoesRunsNothing() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-detail-\(UUID().uuidString)").path
    let format = dir + "/home/.claude/skills/into/formats/design-doc.md"
    try FileManager.default.createDirectory(atPath: (format as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data("FORMAT".utf8).write(to: URL(fileURLWithPath: format))
    let calls = OSAllocatedUnfairLock(initialState: 0)
    // the first run holds until the second press has come back, however slow the main actor is
    let gate = DispatchSemaphore(value: 0)
    let runs = ReportDetails(run: { _ in
        calls.withLock { $0 += 1 }
        _ = gate.wait(timeout: .now() + 60)  // a second run that should not have started fails the test, not hangs it
        return .failure(UsageAdviceFailure(reason: "limit"))
    }, base: dir + "/teams", home: dir + "/home")
    let l = try landing()
    async let first: Void = runs.convert(team: "t", landing: l, ticketPath: nil, reviewReport: nil, level: .full)
    let deadline = Date().addingTimeInterval(60)
    while runs.running.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }  // the first run holds the key
    #expect(!runs.running.isEmpty)
    await runs.convert(team: "t", landing: l, ticketPath: nil, reviewReport: nil, level: .full)
    gate.signal()
    await first
    #expect(calls.withLock { $0 } == 1)
    #expect(runs.failures[ReportDetails.key("t", "T9#1", .full)] == "limit")
    #expect(runs.running.isEmpty)
}

@MainActor @Test func theSameLandingIdOnAnotherTeamsBoardRunsOnItsOwn() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-detail-\(UUID().uuidString)").path
    let format = dir + "/home/.claude/skills/into/formats/design-doc.md"
    try FileManager.default.createDirectory(atPath: (format as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data("FORMAT".utf8).write(to: URL(fileURLWithPath: format))
    let calls = OSAllocatedUnfairLock(initialState: 0)
    // both runs hold until both are going: one team's run does not keep the other's from starting
    let gate = DispatchSemaphore(value: 0)
    // How long a run holds and the test waits for both to be going. Under a loaded run the second press waits its
    // turn on the main actor and both runs wait for threads the other tests hold (IdeStateTests `until`): with 60 s
    // the first run let go before the second had started, and one run was going, not two. The wait ends as soon as
    // both go; the limit is only for a run that never gets there.
    let patience: TimeInterval = 600
    let runs = ReportDetails(run: { _ in
        calls.withLock { $0 += 1 }
        _ = gate.wait(timeout: .now() + patience)
        return .success("긴 글")
    }, base: dir + "/teams", home: dir + "/home")
    let l = try landing()
    async let a: Void = runs.convert(team: "a", landing: l, ticketPath: nil, reviewReport: nil, level: .full)
    async let b: Void = runs.convert(team: "b", landing: l, ticketPath: nil, reviewReport: nil, level: .full)
    let deadline = Date().addingTimeInterval(patience)
    while runs.running.count < 2 || calls.withLock({ $0 }) < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(runs.running.count == 2)
    gate.signal()
    gate.signal()
    _ = await (a, b)
    #expect(calls.withLock { $0 } == 2)
    #expect(runs.kept[ReportDetails.key("a", "T9#1", .full)] == dir + "/docs/a/reports/detail/T9#1-아주 자세히.md")
    #expect(runs.kept[ReportDetails.key("b", "T9#1", .full)] == dir + "/docs/b/reports/detail/T9#1-아주 자세히.md")
}

@MainActor @Test func theTicketsRunIsItsOwnAndAKeptFileIsGivenAgain() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-detail-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir + "/docs/formats", withIntermediateDirectories: true)
    try Data("FORMAT".utf8).write(to: URL(fileURLWithPath: dir + "/docs/formats/ticket.md"))
    try Data("# T9".utf8).write(to: URL(fileURLWithPath: dir + "/T9.md"))
    let runs = ReportDetails(run: { _ in .success("긴 티켓") }, base: dir + "/teams", home: dir + "/home")
    await runs.convertTicket(team: "t", task: "T9", ticketPath: dir + "/T9.md", goals: TicketGoals())
    let key = ReportDetails.ticketKey("t", "T9")
    #expect(runs.kept[key] == dir + "/docs/t/tickets/detail/T9-아주 자세히.md")
    let first = try #require(runs.keptAt[key])
    await runs.convertTicket(team: "t", task: "T9", ticketPath: dir + "/T9.md", goals: TicketGoals())
    #expect(try #require(runs.keptAt[key]) > first)
}

@MainActor @Test func aDecisionsRunKeepsItsFileUnderItsOwnKey() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-detail-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir + "/docs/formats", withIntermediateDirectories: true)
    try Data("FORMAT".utf8).write(to: URL(fileURLWithPath: dir + "/docs/formats/decision.md"))
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let d = try decoder.decode(BoardDecision.self, from: Data(#"{"id":"D#9","tasks":["T9"],"state":"open","question":"A입니까?"}"#.utf8))
    let runs = ReportDetails(run: { _ in .success("긴 결정") }, base: dir + "/teams", home: dir + "/home")
    await runs.convertDecision(team: "t", decision: d, ticketPaths: [])
    #expect(runs.kept[ReportDetails.decisionKey("t", "D#9")] == dir + "/docs/t/decisions/detail/D#9-아주 자세히.md")
    #expect(runs.kept[ReportDetails.ticketKey("t", "D#9")] == nil)
}
