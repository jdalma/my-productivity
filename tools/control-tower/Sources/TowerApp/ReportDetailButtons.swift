import Observation
import SwiftUI
import TowerCore

// The `아주 자세히` button beside a submission's report, a ticket and a decision (T66, D#35; T67, D#37; T68, D#39):
// the first press has `claude` write it again at that step and keeps it; a later press shows the kept file, a
// ticket's or a decision's only while it has not changed since.

/// The runs going and the last failure of each, for every detail on screen: a press while its run goes does nothing.
@MainActor @Observable
final class ReportDetails {
    static let shared = ReportDetails(run: towerDryRun.map(dryReportDetailRun) ?? runReportDetail)

    private(set) var running: Set<String> = []
    private(set) var failures: [String: String] = [:]
    private(set) var kept: [String: String] = [:]
    /// When each kept file was last given: a ticket's file is written again at the same path (T67).
    private(set) var keptAt: [String: Date] = [:]

    private let run: @Sendable (String) -> Result<String, UsageAdviceFailure>
    private let base: String
    private let home: String

    init(run: @escaping @Sendable (String) -> Result<String, UsageAdviceFailure>, base: String = stateRootBase(), home: String = homeDirectory()) {
        self.run = run
        self.base = base
        self.home = home
    }

    /// A landing id is a team's own: another team's board has its T1#1 too (R66 S1).
    static func key(_ team: String, _ landing: String, _ level: ReportDetailLevel) -> String { "\(team)|\(landing)|\(level.rawValue)" }
    static func ticketKey(_ team: String, _ task: String) -> String { "\(team)|\(task)|티켓" }
    static func decisionKey(_ team: String, _ decision: String) -> String { "\(team)|\(decision)|결정" }

    func convert(team: String, landing: TaskBoardLanding, ticketPath: String?, reviewReport: String?, level: ReportDetailLevel) async {
        let (run, base, home) = (run, base, home)
        await convert(Self.key(team, landing.id, level)) {
            reportDetail(team: team, landing: landing, ticketPath: ticketPath, reviewReport: reviewReport, level: level, base: base, home: home, run: run)
        }
    }

    func convertTicket(team: String, task: String, ticketPath: String, goalPaths: [String]) async {
        let (run, base) = (run, base)
        await convert(Self.ticketKey(team, task)) {
            ticketDetail(team: team, task: task, ticketPath: ticketPath, goalPaths: goalPaths, base: base, run: run)
        }
    }

    func convertDecision(team: String, decision: BoardDecision, ticketPaths: [String]) async {
        let (run, base, home) = (run, base, home)
        await convert(Self.decisionKey(team, decision.id)) {
            decisionDetail(team: team, decision: decision, ticketPaths: ticketPaths, base: base, home: home, run: run)
        }
    }

    private func convert(_ key: String, _ work: @escaping @Sendable () -> Result<String, UsageAdviceFailure>) async {
        guard !running.contains(key) else { return }
        running.insert(key)
        failures[key] = nil
        switch await Task.detached(operation: work).value {
        case .success(let path):
            kept[key] = path
            keptAt[key] = Date()
        case .failure(let f): failures[key] = f.reason
        }
        running.remove(key)
    }
}

/// The test instance's run: it logs what it would have started and writes nothing, so no file is kept.
func dryReportDetailRun(log: String) -> @Sendable (String) -> Result<String, UsageAdviceFailure> {
    { request in
        recordDryRun("report-detail: claude \(reportDetailArguments.prefix(3).joined(separator: " ")) … (stdin \(request.utf8.count) bytes)", to: log)
        return .failure(UsageAdviceFailure(reason: "테스트용 앱은 claude를 실행하지 않습니다."))
    }
}

struct ReportDetailButtons: View {
    let team: String
    let landing: TaskBoardLanding
    let ticketPath: String?
    let reviewReport: String?

    var body: some View {
        // D#37 left one step (T67)
        let level = ReportDetailLevel.full
        DetailButton(key: ReportDetails.key(team, landing.id, level), what: "담당 보고서", event: .reportDetailAsked) {
            await $0.convert(team: team, landing: landing, ticketPath: ticketPath, reviewReport: reviewReport, level: level)
        }
    }
}

/// The ticket's `아주 자세히` (T67, D#37): the ticket and the goal files the task is in, in pm's ticket format.
struct TicketDetailButton: View {
    let team: String
    let task: String
    let ticketPath: String
    let goalPaths: [String]

    var body: some View {
        DetailButton(key: ReportDetails.ticketKey(team, task), what: "티켓", event: .ticketDetailAsked) {
            await $0.convertTicket(team: team, task: task, ticketPath: ticketPath, goalPaths: goalPaths)
        }
    }
}

/// A decision's `아주 자세히` (T68, D#39): its fields, its refs' files and its tasks' tickets, in pm's decision format.
struct DecisionDetailButton: View {
    let team: String
    let decision: BoardDecision
    /// The board's tasks, for the tickets of the ones the decision is tied to.
    let tasks: [TaskBoardTask]

    var body: some View {
        let tickets = decision.related.compactMap { id in tasks.first { $0.id == id }?.ticketPath?.nonEmptyText }
        DetailButton(key: ReportDetails.decisionKey(team, decision.id), what: "결정", event: .decisionDetailAsked) {
            await $0.convertDecision(team: team, decision: decision, ticketPaths: tickets)
        }
    }
}

/// One `아주 자세히` button, what it is doing, and what it gave: the kept file read open, or why there is none.
private struct DetailButton: View {
    let key: String
    /// `담당 보고서`, `티켓`
    let what: String
    let event: ActionEvent
    let convert: (ReportDetails) async -> Void
    @State private var runs = ReportDetails.shared

    var body: some View {
        let level = ReportDetailLevel.full.rawValue
        let going = runs.running.contains(key)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                logAction(event)
                Task { await convert(runs) }
            } label: {
                HStack(spacing: 4) {
                    if going { ProgressView().controlSize(.mini) }
                    Text(going ? "\(level) 쓰는 중…" : level)
                }
            }
            .disabled(going)
            .scaledFont(.callout)
            .help("\(what)를 \(level) 단계로 바꿉니다. 한 번 바꾼 것은 저장해 두고 다시 보여 줍니다.")
            if let why = runs.failures[key] {
                Text("\(level) 실패: \(why)").scaledFont(.callout).foregroundStyle(TaskColor.red).textSelection(.enabled)
            } else if let path = runs.kept[key] {
                OpenPath(path: path, what: "\(level) \(what)")
                KeptReport(path: path, at: runs.keptAt[key])
            }
        }
    }
}

/// A kept report read open: the press asked to see it.
private struct KeptReport: View {
    let path: String
    let at: Date?
    @State private var blocks: [MarkdownBlock]?
    @State private var failure: String?

    var body: some View {
        Group {
            if let failure {
                Text(failure).scaledFont(.callout).foregroundStyle(TaskColor.secondaryText).textSelection(.enabled)
            } else if let blocks {
                MarkdownView(blocks: blocks)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
        .task(id: "\(path)|\(at?.timeIntervalSince1970 ?? 0)") {
            let path = path
            (blocks, failure) = await Task.detached {
                switch readPage(path, what: "보고서") {
                case .read(let text): (markdownBlocks(text), nil)
                case .unreadable(let why): (nil, why)
                }
            }.value
        }
    }
}
