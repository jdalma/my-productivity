import AppKit
import Observation
import os
import TowerCore

struct BotRequest: Sendable {
    let id: String
    let planned: BotContent.Planned
    let instructions: String
    let draft: String
    let previousReport: String?
    let quiet: Bool
    let protected: [String]
    let stop: BotStop
}

struct BotLine: Equatable, Identifiable {
    let id: String
    let name: String
    let paused: Bool
    /// The schedule's last run failed.
    var failing = false
    var hasNewReport = false
    var hasPlan = false
}

/// What the sidebar says of a bot, the most urgent first.
enum BotStatus: CaseIterable {
    case failed, waiting, asking, running, newReport, paused

    var words: String {
        switch self {
        case .failed: "실행 실패"
        case .waiting: "승인 대기"
        case .asking: "답 기다림"
        case .running: "실행 중"
        case .newReport: "새 보고서"
        case .paused: "멈춤"
        }
    }
}

enum BotAction: Hashable {
    case pause, resume, rename, delete

    var title: String {
        switch self {
        case .pause: "멈춤"
        case .resume: "다시 시작"
        case .rename: "이름 바꾸기…"
        case .delete: "bot 지우기…"
        }
    }
}

/// What the right side of a bot's screen shows in place of its plan and reports.
enum BotPage: Equatable {
    /// A report's file name.
    case report(String)
    /// Why a run failed.
    case failure(String)
    case trial(BotAttempt)
}

struct BotPageRequest: Equatable {
    let id: String
    let page: BotPage
}

/// No `attempt` while it runs.
struct BotTrial: Equatable {
    let content: BotContent
    var attempt: BotAttempt?
}

/// Runs the bots while the app is open: each when its plan says, one at a time, and what the user asks for in between.
/// The files are the store's; this holds only the line of runs, which ends with the app.
@MainActor @Observable
final class Bots {
    private static let log = Logger(subsystem: "local.control-tower", category: "bots")

    private enum Kind {
        case scheduled, asked
        case trial(BotContent, CheckedContinuation<BotAttempt?, Never>)
    }

    private struct Job {
        let id: String
        let kind: Kind
        let stop = BotStop()

        var isTrial: Bool { if case .trial = kind { true } else { false } }
    }

    private var current: Job?
    private var line: [Job] = []
    private(set) var list: [BotLine] = []
    private(set) var cards: [String: BotCard] = [:]
    private(set) var trials: [String: BotTrial] = [:]
    /// The page a notification asked for; the bot's screen takes it.
    var asked: BotPageRequest?
    /// When each bot was last found due. Saved only as its run ends, so a run the app quit in is made again.
    @ObservationIgnored private var handled: [String: Date] = [:]
    @ObservationIgnored private var quit: NSObjectProtocol?

    let store: BotStore
    private let now: () -> Date
    private let run: @Sendable (BotRequest) async -> BotAttempt?
    private let tell: (String, BotNotice) -> Void

    /// `run` gives nil for a run that was stopped.
    init(store: BotStore, now: @escaping () -> Date = Date.init, run: @escaping @Sendable (BotRequest) async -> BotAttempt?,
         tell: @escaping (_ id: String, BotNotice) -> Void = { _, _ in }) {
        self.store = store
        self.now = now
        self.run = run
        self.tell = tell
        quit = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.current?.stop.stopAndWait() }
        }
    }

    /// The bot whose run is going, a trial included.
    var running: String? { current?.id }
    var waiting: [String] { line.map(\.id) }

    /// A draft's problem is told to its bot here, whatever screen is open.
    func look() {
        let ids = store.ids()
        let read = Dictionary(uniqueKeysWithValues: ids.map { ($0, store.card($0)) })
        let lines = ids.map { (id: String) -> BotLine in
            let state = store.state(id)
            return BotLine(id: id, name: state.name, paused: state.paused, failing: state.failures > 0,
                           hasNewReport: store.hasNewReport(id), hasPlan: read[id]?.approved?.planned != nil)
        }
        let found = lines.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if found != list { list = found }
        if read != cards { cards = read }
    }

    /// `asking`: the bot in its terminal waits for the user.
    func status(_ bot: BotLine, asking: Bool) -> BotStatus? {
        BotStatus.allCases.first {
            switch $0 {
            case .failed: bot.failing
            case .waiting: cards[bot.id]?.waiting != nil
            case .asking: asking
            case .running: running == bot.id
            case .newReport: bot.hasNewReport
            case .paused: bot.paused
            }
        }
    }

    func sawReports(_ id: String) { keep { try store.sawReports(id) } }

    // MARK: the schedule

    func lineUpDue() {
        let now = now()
        var due: [(id: String, at: Date)] = []
        for id in store.ids() {
            let state = store.state(id)
            guard !state.paused, let since = state.handledUntil, let plan = store.approved(id)?.planned?.plan,
                  let at = plan.due(after: max(since, handled[id] ?? since), now: now, calendar: .current) else { continue }
            handled[id] = now
            if isBusy(id) {
                keep { try store.add(BotRun(at: now, outcome: .skipped), to: id) }
            } else {
                due.append((id, at))
            }
        }
        for bot in due.sorted(by: { ($0.at, $0.id) < ($1.at, $1.id) }) { line.append(Job(id: bot.id, kind: .scheduled)) }
        startNext()
    }

    private func isBusy(_ id: String) -> Bool { (line + [current].compactMap { $0 }).contains { $0.id == id && !$0.isTrial } }

    // MARK: what the user asks

    /// Once, even when the schedule is paused or quiet. Nothing while a run of the bot is on its way.
    func runNow(_ id: String) {
        guard !isBusy(id) else { return }
        line.append(Job(id: id, kind: .asked))
        startNext()
    }

    /// False when the draft is another by now: the card shows that one, and nothing runs.
    func tryOut(_ shown: BotContent, of id: String) -> Bool {
        guard isWaiting(shown, id) else { return false }
        trials[id] = BotTrial(content: shown)
        Task {
            let attempt = await trial(shown, of: id)
            guard trials[id]?.content == shown else { return }
            trials[id] = attempt.map { BotTrial(content: shown, attempt: $0) }
        }
        return true
    }

    /// False as with `tryOut`.
    func approve(_ shown: BotContent, for id: String) throws -> Bool {
        guard isWaiting(shown, id) else { return false }
        try store.approve(shown, for: id, at: now())
        trials[id] = nil
        look()
        return true
    }

    private func isWaiting(_ shown: BotContent, _ id: String) -> Bool {
        look()
        return cards[id]?.waiting == shown
    }

    /// Runs `content`, approved or not, next in the line, and only gives back what came of it; nil when
    /// it was stopped or has no plan.
    func trial(_ content: BotContent, of id: String) async -> BotAttempt? {
        await withCheckedContinuation { answer in
            line.insert(Job(id: id, kind: .trial(content, answer)), at: 0)
            startNext()
        }
    }

    func pause(_ id: String) throws {
        var state = store.state(id)
        state.paused = true
        try store.save(state, for: id)
        stop(id)
    }

    /// From now on: what came while it was paused is passed over.
    func resume(_ id: String) throws {
        var state = store.state(id)
        state.paused = false
        state.failures = 0
        state.handledUntil = now()
        try store.save(state, for: id)
    }

    func delete(_ id: String, trash: (URL) throws -> Void) throws {
        stop(id)
        defer { look() }
        try store.delete(id, trash: trash)
        trials[id] = nil
    }

    /// Ends the bot's run and takes the waiting ones out of the line; nothing of them is kept.
    func stop(_ id: String) {
        for job in line where job.id == id { if case .trial(_, let answer) = job.kind { answer.resume(returning: nil) } }
        line.removeAll { $0.id == id }
        if current?.id == id { current?.stop.stop() }
    }

    // MARK: one run

    private func startNext() {
        guard current == nil, !line.isEmpty else { return }
        let job = line.removeFirst()
        current = job
        Task {
            await perform(job)
            current = nil
            startNext()
        }
    }

    private func perform(_ job: Job) async {
        switch job.kind {
        case .trial(let content, let answer):
            guard let request = request(job, content, quiet: false) else { return answer.resume(returning: nil) }
            let attempt = await run(request)
            answer.resume(returning: job.stop.isStopped ? nil : attempt)
        case .scheduled:
            await performApproved(job, asked: false)
        case .asked:
            await performApproved(job, asked: true)
        }
    }

    private func performApproved(_ job: Job, asked: Bool) async {
        let id = job.id, began = now()
        guard let content = store.approved(id), let plan = content.planned?.plan,
              let request = request(job, content, quiet: !asked && plan.isQuiet(after: store.runs(id), at: began)),
              let attempt = await run(request), !job.stop.isStopped else { return }
        var record = BotRun(at: began, outcome: .nothing, seconds: attempt.seconds, tokens: attempt.tokens, asked: asked)
        switch attempt.result {
        case .report(let text):
            do {
                record.report = try store.addReport(text, to: id, at: began)
                record.outcome = .report
            } catch {
                record.outcome = .failed
                record.reason = "보고서를 저장하지 못했습니다: \(error.localizedDescription)"
            }
        case .nothing(let reason): record.reason = reason
        case .quiet: record.outcome = .quiet
        case .limited(let reason): (record.outcome, record.reason) = (.limited, reason)
        case .failed(let reason): (record.outcome, record.reason) = (.failed, reason)
        }
        var state = store.state(id)
        let notice = state.take(record, notify: plan.notify)
        if let last = handled[id] { state.handledUntil = max(last, state.handledUntil ?? last) }
        keep {
            try store.add(record, to: id)
            try store.save(state, for: id)
        }
        if let notice { tell(id, notice) }
    }

    private func request(_ job: Job, _ content: BotContent, quiet: Bool) -> BotRequest? {
        content.planned.map {
            BotRequest(id: job.id, planned: $0, instructions: content.instructions, draft: store.folder(job.id) + "/draft",
                       previousReport: store.reports(job.id).first.flatMap { store.report($0, of: job.id) }, quiet: quiet,
                       protected: [store.approvals], stop: job.stop)
        }
    }

    private func keep(_ work: () throws -> Void) {
        do { try work() } catch { Self.log.error("what a bot's run or screen left is not saved: \(error.localizedDescription, privacy: .public)") }
    }
}

let botRun: @Sendable (BotRequest) async -> BotAttempt? = { await runBot($0, write: claudeBotWriter) }

/// The test instance's run: the script goes into the sandbox as in the app, and in place of `claude` a fixed text answers.
func dryBotRun(log: String) -> @Sendable (BotRequest) async -> BotAttempt? {
    { request in
        await runBot(request) { asked, folders, _ in
            recordDryRun("bot \(request.id): claude (stdin \(asked.utf8.count) bytes, folders \(folders.count))", to: log)
            return BotAnswer(.report("# 예시 보고서\n\n테스트용 앱은 claude를 실행하지 않습니다. 이 글은 고정된 예시입니다."), tokens: 0)
        }
    }
}

private func runBot(_ r: BotRequest, write: @escaping BotWriter) async -> BotAttempt? {
    await onOwnThread {
        runBot(r.planned, instructions: r.instructions, draft: r.draft, previousReport: r.previousReport, quiet: r.quiet,
               protected: r.protected, stop: r.stop, write: write)
    }
}
