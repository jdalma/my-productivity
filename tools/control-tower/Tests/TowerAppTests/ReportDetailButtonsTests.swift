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

@MainActor @Test func aSecondPressWhileARunGoesRunsNothing() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-detail-\(UUID().uuidString)").path
    let format = dir + "/home/.claude/skills/into/formats/design-doc.md"
    try FileManager.default.createDirectory(atPath: (format as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data("FORMAT".utf8).write(to: URL(fileURLWithPath: format))
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let runs = ReportDetails(run: { _ in
        calls.withLock { $0 += 1 }
        Thread.sleep(forTimeInterval: 0.3)
        return .failure(UsageAdviceFailure(reason: "limit"))
    }, base: dir + "/teams", home: dir + "/home")
    let l = try landing()
    async let first: Void = runs.convert(team: "t", landing: l, ticketPath: nil, reviewReport: nil, level: .detailed)
    async let second: Void = runs.convert(team: "t", landing: l, ticketPath: nil, reviewReport: nil, level: .detailed)
    _ = await (first, second)
    #expect(calls.withLock { $0 } == 1)
    #expect(runs.failures[ReportDetails.key("t", "T9#1", .detailed)] == "limit")
    #expect(runs.running.isEmpty)
}

@MainActor @Test func theSameLandingIdOnAnotherTeamsBoardRunsOnItsOwn() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-detail-\(UUID().uuidString)").path
    let format = dir + "/home/.claude/skills/into/formats/design-doc.md"
    try FileManager.default.createDirectory(atPath: (format as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data("FORMAT".utf8).write(to: URL(fileURLWithPath: format))
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let runs = ReportDetails(run: { _ in
        calls.withLock { $0 += 1 }
        Thread.sleep(forTimeInterval: 0.3)
        return .success("긴 글")
    }, base: dir + "/teams", home: dir + "/home")
    let l = try landing()
    async let a: Void = runs.convert(team: "a", landing: l, ticketPath: nil, reviewReport: nil, level: .detailed)
    async let b: Void = runs.convert(team: "b", landing: l, ticketPath: nil, reviewReport: nil, level: .detailed)
    _ = await (a, b)
    #expect(calls.withLock { $0 } == 2)
    #expect(runs.kept[ReportDetails.key("a", "T9#1", .detailed)] == dir + "/docs/a/reports/detail/T9#1-자세히.md")
    #expect(runs.kept[ReportDetails.key("b", "T9#1", .detailed)] == dir + "/docs/b/reports/detail/T9#1-자세히.md")
}
