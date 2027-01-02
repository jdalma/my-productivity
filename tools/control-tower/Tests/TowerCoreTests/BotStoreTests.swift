import Foundation
import Testing
@testable import TowerCore

private final class Home {
    let path: String
    let store: BotStore

    init() throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "bot-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        path = try #require(realPath(made.path))
        store = BotStore(home: path)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func file(_ id: String, _ name: String) -> String { "\(path)/.control-tower/bots/\(id)/\(name)" }
    func read(_ id: String, _ name: String) -> String? { try? String(contentsOfFile: file(id, name), encoding: .utf8) }
    func write(_ id: String, _ name: String, _ text: String) throws {
        try text.write(toFile: file(id, name), atomically: true, encoding: .utf8)
    }
    func has(_ id: String, _ name: String) -> Bool { FileManager.default.fileExists(atPath: file(id, name)) }
}

private let now = Date(timeIntervalSince1970: 1_798_600_000)
private let everyFive = #"{"when": [{"everyMinutes": 5}], "script": 60, "report": "부하"}"#
private let talkOnly = #"{"when": [{"everyMinutes": 5}], "report": "부하"}"#

private func reason(_ work: () throws -> Void) -> String? {
    do { try work(); return nil } catch { return (error as? BotProblem)?.reason ?? "\(error)" }
}

private func approvedBot(_ home: Home) throws -> String {
    let id = try home.store.create(name: "부하", request: "느려지면 알려 줘", at: now)
    try home.write(id, "draft/plan.json", everyFive)
    try home.write(id, "draft/collect.sh", "uptime\n")
    try home.store.approve(home.store.proposal(id), for: id, at: now)
    return id
}

@Test func aNewBotIsAFolderWithTheRequestAsItWasTyped() throws {
    let home = try Home()
    let id = try home.store.create(name: " 아침 보고 ", request: "매일 아침\n PR 정리해 줘 ", at: now)
    #expect(id == "아침-보고")
    #expect(home.store.ids() == [id])
    #expect(home.read(id, "bot.md") == "매일 아침\n PR 정리해 줘 ")
    #expect(home.has(id, "draft"))
    #expect(home.store.state(id) == BotState(name: "아침 보고", handledUntil: now))
    #expect(home.store.approved(id) == BotContent(instructions: "매일 아침\n PR 정리해 줘 "), "the user's own words need no approval")
}

@Test(arguments: [(BotTrigger.every(minutes: 30), "30분마다"), (.at(days: Set(BotDay.allCases), hour: 9, minute: 5), "매일 09:05")])
func aNewBotIsToldWhenToRun(when: BotTrigger, words: String) throws {
    let home = try Home()
    let id = try home.store.create(name: "x", request: "PR 정리해 줘 ", when: when, at: now)
    #expect(home.read(id, "bot.md") == "PR 정리해 줘 \n\n실행할 때: \(words)\n")
    #expect(home.store.approved(id)?.instructions == home.read(id, "bot.md"), "the user's own choice needs no approval")
    #expect(home.store.approved(id)?.planned == nil, "nothing runs before a plan is approved")
}

@Test func anIdIsAPlainFolderNameOfItsOwn() throws {
    let home = try Home()
    #expect(try home.store.create(name: "../../x", request: "r", at: now) == "x")
    #expect(try home.store.create(name: "X", request: "r", at: now) == "X-2", "the disk ignores case")
    #expect(try home.store.create(name: "🚀", request: "r", at: now) == "bot")
    #expect(try home.store.create(name: String(repeating: "가", count: 300), request: "r", at: now).count == 40)
    #expect(reason { _ = try home.store.create(name: "  ", request: "r", at: now) } != nil)
    #expect(reason { _ = try home.store.create(name: "a", request: " \n", at: now) } != nil)
}

@Test func anApprovalMovesTheDraftAndIsKeptOutsideTheBotsFolder() throws {
    let home = try Home()
    let id = try home.store.create(name: "부하", request: "느려지면 알려 줘", at: now)
    try home.write(id, "draft/bot.md", "부하가 높을 때만 알린다")
    try home.write(id, "draft/plan.json", everyFive)
    try home.write(id, "draft/collect.sh", "uptime\n")
    #expect(home.store.approved(id)?.planned == nil, "a draft changes nothing before it is approved")

    let shown = try home.store.proposal(id)
    try home.store.approve(shown, for: id, at: now)

    #expect(home.store.approved(id) == shown)
    #expect(shown.instructions == "부하가 높을 때만 알린다")
    #expect(shown.planned?.script == "uptime\n")
    #expect(home.read(id, "plan.json") == everyFive)
    #expect(home.read(id, "scripts/collect.sh") == "uptime\n")
    #expect(!home.has(id, "draft/plan.json") && !home.has(id, "draft/collect.sh") && !home.has(id, "draft/bot.md"))
    #expect(FileManager.default.fileExists(atPath: "\(home.path)/Library/Application Support/ControlTower/bots/\(id).json"))
}

@Test(arguments: ["bot.md", "plan.json", "scripts/collect.sh"])
func aFileChangedAfterItsApprovalNeedsANewOne(name: String) throws {
    let home = try Home()
    let id = try approvedBot(home)
    let was = try #require(home.read(id, name))
    try home.write(id, name, was + " ")
    #expect(home.store.approved(id) == nil)
    try home.write(id, name, was)
    #expect(home.store.approved(id) != nil, "the same bytes are what was approved")
    try FileManager.default.removeItem(atPath: home.file(id, name))
    #expect(home.store.approved(id) == nil)
}

@Test func whatStandsThereCanBeApprovedAgainAfterItWasChanged() throws {
    let home = try Home()
    let id = try approvedBot(home)
    try home.write(id, "scripts/collect.sh", "uptime; ps\n")
    let shown = try home.store.proposal(id)
    #expect(shown.planned?.script == "uptime; ps\n")
    try home.store.approve(shown, for: id, at: now)
    #expect(home.store.approved(id) == shown)
}

@Test func aBotWithoutItsApprovalRecordNeedsApproval() throws {
    let home = try Home()
    let id = try approvedBot(home)
    try FileManager.default.removeItem(atPath: "\(home.store.approvals)/\(id).json")
    #expect(home.store.approved(id) == nil, "as a folder taken back from the Trash")
    #expect(try home.store.proposal(id).planned != nil)
}

@Test func instructionsAloneCanBeApproved() throws {
    let home = try Home()
    let id = try home.store.create(name: "대화", request: "a", at: now)
    try home.write(id, "draft/bot.md", "b")
    try home.store.approve(home.store.proposal(id), for: id, at: now)
    #expect(home.store.approved(id) == BotContent(instructions: "b"))
}

@Test func aDraftOfOneFileKeepsTheApprovedOthers() throws {
    let home = try Home()
    let id = try approvedBot(home)
    try home.write(id, "draft/collect.sh", "ps\n")
    let shown = try home.store.proposal(id)
    #expect(shown.planned?.text == everyFive)
    #expect(shown.planned?.script == "ps\n")
}

@Test func aPlanThatDropsItsScriptRemovesIt() throws {
    let home = try Home()
    let id = try approvedBot(home)
    try home.write(id, "draft/plan.json", talkOnly)
    try home.store.approve(home.store.proposal(id), for: id, at: now)
    #expect(home.store.approved(id)?.planned?.script == nil)
    #expect(!home.has(id, "scripts/collect.sh"))
}

@Test func aDraftThatDoesNotHoldTogetherIsRefusedWithTheReason() throws {
    let home = try Home()
    let id = try home.store.create(name: "a", request: "r", at: now)
    func refusal() -> String? { reason { _ = try home.store.proposal(id) } }
    try home.write(id, "draft/collect.sh", "ps\n")
    #expect(refusal()?.contains("plan.json") == true, "a script no plan runs")
    try home.write(id, "draft/plan.json", talkOnly)
    #expect(refusal()?.contains("script") == true, "a script the plan does not mention")
    try home.write(id, "draft/collect.sh", " \n")
    try home.write(id, "draft/plan.json", everyFive)
    #expect(refusal()?.contains("collect.sh") == true, "an empty script")
    try home.write(id, "draft/collect.sh", "#!/bin/zsh\nps\n")
    #expect(refusal()?.contains("bash로 실행") == true, "a script for another shell")
    try home.write(id, "draft/collect.sh", "#!/usr/bin/env bash\nps\n")
    #expect(refusal() == nil)
    try home.write(id, "draft/plan.json", #"{"when": [{"everyMinutes": 5}], "script": 60, "report": "x", "readFolders": ["\#(home.path)/none"]}"#)
    #expect(refusal()?.contains("none") == true, "a folder that is not there")
    try FileManager.default.createSymbolicLink(atPath: "\(home.path)/link", withDestinationPath: "\(home.path)/.control-tower")
    try home.write(id, "draft/plan.json", #"{"when": [{"everyMinutes": 5}], "script": 60, "report": "x", "writeFolders": ["\#(home.path)/link"]}"#)
    #expect(refusal()?.contains("\(home.path)/.control-tower") == true, "a link is refused with the folder it leads to")
    try FileManager.default.createDirectory(atPath: "\(home.store.folder(id))/reports", withIntermediateDirectories: false)
    for folder in [home.path, home.store.approvals, "\(home.path)/.control-tower", home.store.root, home.store.folder(id), "\(home.store.folder(id))/reports"] {
        try home.write(id, "draft/plan.json", #"{"when": [{"everyMinutes": 5}], "script": 60, "report": "x", "writeFolders": ["\#(folder)"]}"#)
        #expect(refusal()?.contains("쓰기를 열 수 없습니다") == true, "\(folder)")
    }
}

@Test func aDraftChangedAfterItWasShownIsNotApproved() throws {
    let home = try Home()
    let id = try home.store.create(name: "a", request: "r", at: now)
    try home.write(id, "draft/plan.json", everyFive)
    try home.write(id, "draft/collect.sh", "uptime\n")
    let shown = try home.store.proposal(id)
    try home.write(id, "draft/collect.sh", "ps; uptime\n")
    try home.store.approve(shown, for: id, at: now)
    #expect(home.store.approved(id)?.planned?.script == "uptime\n")
    #expect(home.read(id, "draft/collect.sh") == "ps; uptime\n", "the later draft waits for an approval of its own")
    #expect(try home.store.proposal(id) != shown)
}

@Test func anApprovalStartsTheScheduleAnewButKeepsAPauseTheUserMade() throws {
    let home = try Home()
    let id = try approvedBot(home)
    let later = now.addingTimeInterval(3600)
    try home.store.save(BotState(name: "부하", paused: true, failures: botFailureLimit, handledUntil: now), for: id)
    try home.store.approve(home.store.proposal(id), for: id, at: later)
    #expect(home.store.state(id) == BotState(name: "부하", handledUntil: later), "stopped by failures: the new plan runs")
    try home.store.save(BotState(name: "부하", paused: true, handledUntil: now), for: id)
    try home.store.approve(home.store.proposal(id), for: id, at: later)
    #expect(home.store.state(id).paused)
}

@Test func aStateThatCannotBeReadIsPaused() throws {
    let home = try Home()
    let id = try approvedBot(home)
    try home.write(id, "state.json", "{")
    #expect(home.store.state(id) == BotState(name: id, paused: true))
}

@Test func theLatestRunsAndReportsAreKept() throws {
    let home = try Home()
    let id = try approvedBot(home)
    let lines = (0..<1000).map { #"{"at":"2026-01-01T00:00:00Z","outcome":"nothing","seconds":\#($0),"tokens":0,"asked":false}"# }
    try home.write(id, "runs.jsonl", lines.joined(separator: "\n") + "\n")
    let last = BotRun(at: now, outcome: .failed, seconds: 2, reason: "r")
    try home.store.add(last, to: id)
    let runs = home.store.runs(id)
    #expect(runs.count == 1000 && runs.first?.seconds == 1 && runs.last == last)

    try FileManager.default.createDirectory(atPath: home.file(id, "reports"), withIntermediateDirectories: true)
    try home.write(id, "reports/note.md", "the user's own")
    let names = try (0..<101).map { try home.store.addReport("보고 \($0)", to: id, at: now.addingTimeInterval(Double($0) * 60)) }
    #expect(home.store.reports(id) == Array(names.dropFirst().reversed()), "newest first")
    #expect(home.store.report(names[100], of: id) == "보고 100")
    #expect(home.has(id, "reports/note.md"))
    let again = try home.store.addReport("같은 때", to: id, at: now.addingTimeInterval(6000))
    #expect(again != names[100] && home.store.report(names[100], of: id) == "보고 100", "a report is never written over")
}

/// `quietMinutes` counts from the last report, and every quiet run since is a line.
@Test func theLastReportsLineStaysHoweverManyRunsCameSince() throws {
    let home = try Home()
    let id = try approvedBot(home)
    let report = #"{"at":"2026-01-01T00:00:00Z","outcome":"report","report":"a.md","seconds":1,"tokens":0,"asked":false}"#
    let quiet = #"{"at":"2026-01-02T00:00:00Z","outcome":"quiet","seconds":1,"tokens":0,"asked":false}"#
    try home.write(id, "runs.jsonl", ([report, report] + Array(repeating: quiet, count: 999)).joined(separator: "\n") + "\n")
    for _ in 0..<2 { try home.store.add(BotRun(at: now, outcome: .quiet), to: id) }
    #expect(home.store.runs(id).map(\.outcome) == [.report] + Array(repeating: .quiet, count: 1000))
    try home.store.add(BotRun(at: now, outcome: .report, report: "b.md"), to: id)
    let runs = home.store.runs(id)
    #expect(runs.count == 1000 && runs.last?.report == "b.md" && runs.first?.outcome == .quiet)
}

/// In local time, a report written after a flight west would be older than those before it.
@Test func aReportIsNamedByItsTimeInUTC() throws {
    let home = try Home()
    let id = try approvedBot(home)
    #expect(try home.store.addReport("a", to: id, at: now) == "2026-12-30-030640.md")
}

// MARK: what a finished run changes

private func run(_ outcome: BotRun.Outcome, asked: Bool = false) -> BotRun {
    BotRun(at: now, outcome: outcome, seconds: 1, report: outcome == .report ? "a.md" : nil, reason: outcome == .failed ? "r" : nil, asked: asked)
}

@Test func theFirstFailureIsToldAndTheFifthStopsTheSchedule() {
    var state = BotState(name: "a")
    var told: [BotNotice?] = []
    for _ in 1...5 { told.append(state.take(run(.failed), notify: true)) }
    #expect(told == [.failed("r"), nil, nil, nil, .stopped("r")])
    #expect(state.paused && state.failures == 5)
}

@Test func onlyARunThatWorkedEndsARowOfFailures() {
    var state = BotState(name: "a", failures: 3)
    #expect(state.take(run(.limited), notify: true) == nil)
    #expect(state.take(run(.skipped), notify: true) == nil)
    #expect(state.take(run(.failed, asked: true), notify: true) == nil, "the user is looking at it")
    #expect(state.failures == 3)
    #expect(state.take(run(.nothing, asked: true), notify: true) == nil)
    #expect(state.take(run(.report, asked: true), notify: true) == .report("a.md"))
    #expect(state.failures == 3, "of the schedule's runs only")
    #expect(state.take(run(.nothing), notify: true) == nil)
    #expect(state.failures == 0)
}

@Test func aReportIsToldWhenThePlanSaysSo() {
    var state = BotState(name: "a")
    #expect(state.take(run(.report), notify: true) == .report("a.md"))
    #expect(state.take(run(.report), notify: false) == nil)
}

@Test func quietMinutesCountFromTheLastReport() {
    let plan = BotPlan(when: [.every(minutes: 5)], scriptTimeout: 60, readFolders: [], writeFolders: [], report: "x", notify: true, quietMinutes: 60)
    let runs = [run(.report), BotRun(at: now.addingTimeInterval(300), outcome: .quiet, seconds: 1)]
    #expect(plan.isQuiet(after: runs, at: now.addingTimeInterval(55 * 60)))
    #expect(!plan.isQuiet(after: runs, at: now.addingTimeInterval(60 * 60 - 3)), "the run an hour later may start a few seconds sooner in its turn")
    #expect(!plan.isQuiet(after: [run(.nothing)], at: now))
    var always = plan
    always.quietMinutes = 0
    #expect(!always.isQuiet(after: runs, at: now))
}

// MARK: renamed, deleted and seen

@Test func aBotIsRenamedOnTheScreenOnly() throws {
    let home = try Home()
    let id = try approvedBot(home)
    try home.store.rename(id, to: " 부하 감시 ")
    #expect(home.store.state(id).name == "부하 감시" && home.store.ids() == [id])
    #expect(home.store.approved(id) != nil, "nothing to approve again")
    #expect(reason { try home.store.rename(id, to: "  ") } != nil)
    #expect(home.store.state(id).name == "부하 감시")
}

@Test func aDeletedBotTakenBackFromTheTrashWaitsForAnApproval() throws {
    let home = try Home()
    let id = try approvedBot(home), trash = home.path + "/trash"
    _ = try home.store.addReport("# 보고", to: id, at: now)
    try home.store.delete(id) { try FileManager.default.moveItem(atPath: $0.path, toPath: trash) }
    #expect(home.store.ids().isEmpty && FileManager.default.fileExists(atPath: trash + "/plan.json"))

    try FileManager.default.moveItem(atPath: trash, toPath: home.store.folder(id))
    #expect(home.store.state(id).name == "부하" && home.store.reports(id).count == 1)
    #expect(home.store.approved(id) == nil, "the schedule runs nothing")
    let waiting = try #require(home.store.card(id).waiting)
    try home.store.approve(waiting, for: id, at: now)
    #expect(home.store.approved(id)?.planned?.plan.scriptTimeout == 60)
}

@Test func aBotThatCannotBeTrashedRunsNothingAnyMore() throws {
    let home = try Home()
    let id = try approvedBot(home)
    #expect(reason { try home.store.delete(id) { _ in throw BotProblem("no trash") } } == "no trash")
    #expect(home.store.ids() == [id] && home.store.approved(id) == nil)
}

@Test func aReportIsNewUntilItIsSeen() throws {
    let home = try Home()
    let id = try approvedBot(home)
    #expect(!home.store.hasNewReport(id))
    _ = try home.store.addReport("# 하나", to: id, at: now)
    #expect(home.store.hasNewReport(id))
    try home.store.sawReports(id)
    #expect(!home.store.hasNewReport(id))
    _ = try home.store.addReport("# 둘", to: id, at: now.addingTimeInterval(60))
    #expect(home.store.hasNewReport(id))
}
