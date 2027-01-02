import Foundation
import os
import Testing
@testable import TowerApp
@testable import TowerCore
import TowerTestSupport

// When the app runs its bots and what it keeps of each run. A run is always a stand-in: nothing here starts a script
// or `claude`. The bots are in a home of the test's own.

/// Holds each run until the test ends it.
private final class Runs: Sendable {
    struct Asked: Sendable {
        var id: String
        var quiet: Bool
        var stop: BotStop
        var end: CheckedContinuation<BotAttempt?, Never>
    }

    private let asked = OSAllocatedUnfairLock(initialState: [Asked]())
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var started: Int { count.withLock { $0 } }
    var going: [Asked] { asked.withLock { $0 } }

    func run(_ request: BotRequest) async -> BotAttempt? {
        await withCheckedContinuation { c in
            asked.withLock { $0.append(Asked(id: request.id, quiet: request.quiet, stop: request.stop, end: c)) }
            count.withLock { $0 += 1 }
        }
    }

    func end(_ result: BotResult?) {
        let one = asked.withLock { $0.removeFirst() }
        one.end.resume(returning: result.map { BotAttempt(result: $0, tokens: 7, seconds: 1.5) })
    }
}

@MainActor private final class Bench {
    let home = NSTemporaryDirectory() + "bots-\(UUID().uuidString)"
    let store: BotStore
    let runs = Runs()
    var now = Date(timeIntervalSince1970: 1_798_600_200)  // on a five-minute mark
    var told: [(String, BotNotice)] = []
    private(set) var bots: Bots!

    init() {
        store = BotStore(home: home)
        bots = open()
    }

    func open() -> Bots {
        Bots(store: store, now: { [unowned self] in now }, run: { [runs] in await runs.run($0) }, tell: { [unowned self] in told.append(($0, $1)) })
    }

    deinit { try? FileManager.default.removeItem(atPath: home) }

    func bot(_ name: String, minutes: Int = 5, quiet: Int = 0) throws -> String {
        let id = try store.create(name: name, request: "r", at: now.addingTimeInterval(-1))
        let plan = #"{"when": [{"everyMinutes": \#(minutes)}], "script": 60, "report": "x", "quietMinutes": \#(quiet)}"#
        try plan.write(toFile: "\(store.folder(id))/draft/plan.json", atomically: true, encoding: .utf8)
        try "uptime\n".write(toFile: "\(store.folder(id))/draft/collect.sh", atomically: true, encoding: .utf8)
        try store.approve(store.proposal(id), for: id, at: now.addingTimeInterval(-1))
        return id
    }

    func until(_ what: Comment, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(testPatience)
        while !done() {
            guard Date() < deadline else { Issue.record(what); return }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func started(_ n: Int) async throws { try await until("run \(n) never started") { runs.started == n } }
    func idle() async throws { try await until("the run never ended") { bots.running == nil } }
}

@Test func theWindowThatMakesABotGivesItsRunsOnlyWhenTheUserChoseThem() throws {
    var run = BotRunChoice()
    #expect(try run.trigger() == nil)
    run.minutes = "x"
    #expect(try run.trigger() == nil, "what is not chosen is not read")
    run.kind = .daily
    #expect(try run.trigger() == .at(days: Set(BotDay.allCases), hour: 9, minute: 0))
    run.kind = .minutes
    #expect(BotRunChoice(kind: .minutes).minutes == "60")
    for (typed, minutes) in [("1", 1), (" 30 ", 30), ("1440", 1440)] {
        run.minutes = typed
        #expect(try run.trigger() == .every(minutes: minutes))
    }
    for typed in ["", "0", "1441", "-5", "1.5", "30분", "99999999999999999999"] {
        run.minutes = typed
        #expect(throws: BotProblem("실행 간격에는 1부터 1440까지의 정수를 적어야 합니다(단위: 분)."), "\(typed)") { try run.trigger() }
    }
}

@MainActor @Suite(.timeLimit(.minutes(testPatienceMinutes)))
struct BotsTests {
    @Test func aBotRunsWhenItsTimeComesAndItsReportIsKept() async throws {
        let b = Bench(), id = try b.bot("a")
        b.bots.lineUpDue()
        try await b.started(1)
        #expect(b.bots.running == id)
        b.runs.end(.report("# 보고"))
        try await b.idle()
        let run = try #require(b.store.runs(id).first)
        #expect(run == BotRun(at: b.now, outcome: .report, seconds: 1.5, tokens: 7, report: run.report))
        let file = try #require(run.report)
        #expect(b.store.report(file, of: id) == "# 보고")
        #expect(b.told.map(\.0) == [id] && b.told.map(\.1) == [.report(file)])
        b.bots.lineUpDue()
        #expect(b.bots.running == nil, "once for each time")
    }

    @Test func oneRunGoesAtATime() async throws {
        let b = Bench(), first = try b.bot("a"), second = try b.bot("b")
        b.bots.lineUpDue()
        try await b.started(1)
        #expect(b.runs.going.map(\.id) == [first])
        b.runs.end(.nothing(nil))
        try await b.started(2)
        #expect(b.runs.going.map(\.id) == [second])
        b.runs.end(.nothing(nil))
        try await b.idle()
    }

    @Test func aTimeThatComesWhileTheBotRunsIsPassedOverAndWrittenDown() async throws {
        let b = Bench(), id = try b.bot("a")
        b.bots.lineUpDue()
        try await b.started(1)
        b.now += 300
        b.bots.lineUpDue()
        b.bots.lineUpDue()
        #expect(b.store.runs(id).map(\.outcome) == [.skipped], "once for that time")
        b.runs.end(.nothing(nil))
        try await b.idle()
        b.bots.lineUpDue()
        #expect(b.bots.running == nil, "the passed over time is not made up for")
        #expect(b.runs.started == 1)
    }

    @Test func aPausedOrUnapprovedBotDoesNotRun() async throws {
        let b = Bench(), paused = try b.bot("a"), changed = try b.bot("b")
        try b.bots.pause(paused)
        try "ps\n".write(toFile: "\(b.store.folder(changed))/scripts/collect.sh", atomically: true, encoding: .utf8)
        b.bots.lineUpDue()
        #expect(b.bots.running == nil)
        b.now += 600
        try b.bots.resume(paused)
        b.bots.lineUpDue()
        #expect(b.bots.running == nil, "what came while it was paused is not made up for")
        b.now += 300
        b.bots.lineUpDue()
        try await b.started(1)
        #expect(b.runs.going.map(\.id) == [paused])
        b.runs.end(nil)
        try await b.idle()
    }

    @Test func aRunIsCheckedAgainWhenItsTurnComes() async throws {
        let b = Bench()
        _ = try b.bot("a")
        let second = try b.bot("b")
        b.bots.lineUpDue()
        try await b.started(1)
        try "ps\n".write(toFile: "\(b.store.folder(second))/scripts/collect.sh", atomically: true, encoding: .utf8)
        b.runs.end(.nothing(nil))
        try await b.idle()
        #expect(b.runs.started == 1)
        #expect(b.store.runs(second).isEmpty)
    }

    @Test func pausingEndsTheRunAndDropsWhatItGave() async throws {
        let b = Bench(), id = try b.bot("a"), waiting = try b.bot("b")
        b.bots.lineUpDue()
        try await b.started(1)
        try b.bots.pause(waiting)
        #expect(!b.runs.going[0].stop.isStopped, "another bot's pause")
        try b.bots.pause(id)
        #expect(b.runs.going[0].stop.isStopped)
        b.runs.end(.report("late"))
        try await b.idle()
        #expect(b.store.runs(id).isEmpty && b.store.reports(id).isEmpty && b.told.isEmpty)
        #expect(b.runs.started == 1, "the waiting one was taken out of the line")
    }

    @Test func fiveFailuresInARowPauseTheScheduleAndResumingStartsTheCountAnew() async throws {
        let b = Bench(), id = try b.bot("a")
        for n in 1...5 {
            b.bots.lineUpDue()
            try await b.started(n)
            b.runs.end(.failed("r"))
            try await b.idle()
            b.now += 300
        }
        #expect(b.told.map(\.1) == [.failed("r"), .stopped("r")])
        b.bots.lineUpDue()
        #expect(b.bots.running == nil && b.store.state(id).paused)
        try b.bots.resume(id)
        #expect(b.store.state(id) == BotState(name: "a", handledUntil: b.now))
    }

    @Test func aRunAskedForGoesWhateverTheScheduleSays() async throws {
        let b = Bench(), id = try b.bot("a", minutes: 1440, quiet: 60)
        try b.store.add(BotRun(at: b.now, outcome: .report, report: "x"), to: id)
        try b.bots.pause(id)
        b.bots.runNow(id)
        b.bots.runNow(id)
        try await b.started(1)
        #expect(!b.runs.going[0].quiet, "the user is waiting for it")
        b.runs.end(.failed("r"))
        try await b.idle()
        #expect(b.runs.started == 1, "asked twice, run once")
        #expect(b.store.runs(id).last == BotRun(at: b.now, outcome: .failed, seconds: 1.5, tokens: 7, reason: "r", asked: true))
        #expect(b.told.isEmpty && b.store.state(id).failures == 0)
    }

    @Test func aScheduledRunSoonAfterAReportIsQuiet() async throws {
        let b = Bench(), id = try b.bot("a", quiet: 60)
        try b.store.add(BotRun(at: b.now.addingTimeInterval(-300), outcome: .report, report: "x"), to: id)
        b.bots.lineUpDue()
        try await b.started(1)
        #expect(b.runs.going[0].quiet)
        b.runs.end(.quiet)
        try await b.idle()
        #expect(b.store.runs(id).last?.outcome == .quiet)
    }

    @Test func aTrialGivesItsResultAndLeavesNothing() async throws {
        let b = Bench(), id = try b.bot("a", minutes: 1440)
        try "ps\n".write(toFile: "\(b.store.folder(id))/draft/collect.sh", atomically: true, encoding: .utf8)
        let shown = try b.store.proposal(id), before = b.store.state(id)
        async let trial = b.bots.trial(shown, of: id)
        try await b.started(1)
        b.runs.end(.report("시험"))
        #expect(await trial == BotAttempt(result: .report("시험"), tokens: 7, seconds: 1.5))
        #expect(b.store.runs(id).isEmpty && b.store.reports(id).isEmpty && b.told.isEmpty)
        #expect(b.store.state(id) == before)
        #expect(b.store.approved(id)?.planned?.script == "uptime\n")
    }

    @Test func onlyTheDraftTheCardShowsIsTriedOrApproved() async throws {
        let b = Bench(), id = try b.bot("a"), script = "\(b.store.folder(id))/draft/collect.sh"
        b.bots.look()
        #expect(b.bots.cards[id]?.waiting == nil, "what waits is approved already")
        try "date\n".write(toFile: script, atomically: true, encoding: .utf8)
        b.bots.look()
        let shown = try #require(b.bots.cards[id]?.waiting)
        try "ps\n".write(toFile: script, atomically: true, encoding: .utf8)
        #expect(!b.bots.tryOut(shown, of: id))
        #expect(try !b.bots.approve(shown, for: id))
        #expect(b.runs.started == 0 && b.bots.trials[id] == nil)
        #expect(b.store.approved(id)?.planned?.script == "uptime\n")

        let now = try #require(b.bots.cards[id]?.waiting)
        #expect(now.planned?.script == "ps\n", "the card shows the new one at once")
        #expect(b.bots.tryOut(now, of: id))
        #expect(b.bots.trials[id] == BotTrial(content: now))
        try await b.started(1)
        b.runs.end(.report("시험"))
        try await b.until("the trial never ended") { b.bots.trials[id]?.attempt != nil }
        #expect(b.bots.trials[id]?.attempt?.result == .report("시험"))
        #expect(try b.bots.approve(now, for: id))
        #expect(b.store.approved(id)?.planned?.script == "ps\n")
        #expect(b.bots.cards[id]?.waiting == nil && b.bots.trials[id] == nil)
    }

    @Test func aTrialStoppedInTheLineAnswersNothing() async throws {
        let b = Bench(), other = try b.bot("a"), id = try b.bot("b", minutes: 1440)
        b.bots.lineUpDue()
        try await b.started(1)
        #expect(b.runs.going.map(\.id) == [other])
        let shown = try b.store.proposal(id)
        async let trial = b.bots.trial(shown, of: id)
        try await b.until("the trial never lined up") { b.bots.waiting.contains(id) }
        b.bots.stop(id)
        #expect(await trial == nil)
        b.runs.end(nil)
        try await b.idle()
    }

    @Test func aDailyRunTheAppQuitInIsMadeAtTheNextStart() async throws {
        let b = Bench()
        let id = try b.store.create(name: "a", request: "r", at: b.now.addingTimeInterval(-86_400))
        let at = b.now.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(Locale(identifier: "en_GB")))
        try #"{"when": [{"days": ["sun","mon","tue","wed","thu","fri","sat"], "time": "\#(at)"}], "report": "x"}"#
            .write(toFile: "\(b.store.folder(id))/draft/plan.json", atomically: true, encoding: .utf8)
        try b.store.approve(b.store.proposal(id), for: id, at: b.now.addingTimeInterval(-60))
        b.bots.lineUpDue()
        try await b.started(1)
        b.now += 3600
        let again = b.open()
        again.lineUpDue()
        try await b.started(2)
        #expect(again.running == id)
        b.runs.end(nil)
        b.runs.end(nil)
        try await b.until("the runs never ended") { again.running == nil && b.bots.running == nil }
    }

    @Test func theMostUrgentOfWhatHoldsIsSaid() async throws {
        let b = Bench(), id = try b.bot("a")
        func said(asking: Bool = false) -> BotStatus? {
            b.bots.look()
            return b.bots.list.first.flatMap { b.bots.status($0, asking: asking) }
        }
        #expect(said() == nil)
        try b.bots.pause(id)
        #expect(said() == .paused)
        _ = try b.store.addReport("# 보고", to: id, at: b.now)
        #expect(said() == .newReport)
        b.bots.runNow(id)
        try await b.started(1)
        #expect(said() == .running)
        #expect(said(asking: true) == .asking)
        try "echo\n".write(toFile: b.store.folder(id) + "/draft/collect.sh", atomically: true, encoding: .utf8)
        #expect(said(asking: true) == .waiting)
        var state = b.store.state(id)
        state.failures = 1
        try b.store.save(state, for: id)
        #expect(said(asking: true) == .failed)

        b.runs.end(.nothing(nil))
        try await b.idle()
        try b.bots.resume(id)
        try b.store.approve(b.store.proposal(id), for: id, at: b.now)
        #expect(said() == .newReport)
        b.bots.sawReports(id)
        #expect(said() == nil)
    }

    @Test func deletingABotEndsItsRunAndKeepsNothingOfIt() async throws {
        let b = Bench(), id = try b.bot("a"), other = try b.bot("b"), trash = b.home + "/trash"
        b.bots.runNow(id)
        b.bots.runNow(other)
        b.bots.runNow(id)
        try await b.started(1)
        try b.bots.delete(id) { try FileManager.default.moveItem(atPath: $0.path, toPath: trash) }
        #expect(b.runs.going[0].stop.isStopped)
        #expect(b.bots.list.map(\.id) == [other] && b.bots.waiting == [other])
        b.runs.end(.report("# late"))
        try await b.started(2)
        b.runs.end(.nothing(nil))
        try await b.idle()
        #expect(!FileManager.default.fileExists(atPath: b.store.folder(id)) && !FileManager.default.fileExists(atPath: trash + "/reports"))
        #expect(b.told.isEmpty)
    }
}
