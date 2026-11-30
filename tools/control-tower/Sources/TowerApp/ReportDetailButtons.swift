import Observation
import SwiftUI
import TowerCore

// The `아주 자세히` button beside a submission's report (T66, D#35; T67, D#37 left only this one): the first press has `claude` write
// the report again at that step and keeps it; a later press shows the kept file.

/// The runs going and the last failure of each, for every detail on screen: a press while its run goes does nothing.
@MainActor @Observable
final class ReportDetails {
    static let shared = ReportDetails(run: towerDryRun.map(dryReportDetailRun) ?? runReportDetail)

    private(set) var running: Set<String> = []
    private(set) var failures: [String: String] = [:]
    private(set) var kept: [String: String] = [:]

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

    func convert(team: String, landing: TaskBoardLanding, ticketPath: String?, reviewReport: String?, level: ReportDetailLevel) async {
        let key = Self.key(team, landing.id, level)
        guard !running.contains(key) else { return }
        running.insert(key)
        failures[key] = nil
        let (run, base, home) = (run, base, home)
        let result = await Task.detached {
            reportDetail(team: team, landing: landing, ticketPath: ticketPath, reviewReport: reviewReport, level: level, base: base, home: home, run: run)
        }.value
        switch result {
        case .success(let path): kept[key] = path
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
    @State private var runs = ReportDetails.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ForEach(ReportDetailLevel.allCases, id: \.self) { level in
                    let going = runs.running.contains(ReportDetails.key(team, landing.id, level))
                    Button {
                        Task { await runs.convert(team: team, landing: landing, ticketPath: ticketPath, reviewReport: reviewReport, level: level) }
                    } label: {
                        HStack(spacing: 4) {
                            if going { ProgressView().controlSize(.mini) }
                            Text(going ? "\(level.rawValue) 쓰는 중…" : level.rawValue)
                        }
                    }
                    .disabled(going)
                    .scaledFont(.callout)
                    .help("담당 보고서를 \(level.rawValue) 단계로 바꿉니다. 한 번 바꾼 것은 저장해 두고 다시 보여 줍니다.")
                }
            }
            ForEach(ReportDetailLevel.allCases, id: \.self) { level in
                let key = ReportDetails.key(team, landing.id, level)
                if let why = runs.failures[key] {
                    Text("\(level.rawValue) 실패: \(why)").scaledFont(.callout).foregroundStyle(TaskColor.red).textSelection(.enabled)
                } else if let path = runs.kept[key] {
                    OpenPath(path: path, what: "\(level.rawValue) 보고서")
                    KeptReport(path: path)
                }
            }
        }
    }
}

/// A kept report read open: the press asked to see it.
private struct KeptReport: View {
    let path: String
    @State private var blocks: [MarkdownBlock]?
    @State private var failure: String?

    var body: some View {
        Group {
            if let failure {
                Text(failure).scaledFont(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            } else if let blocks {
                MarkdownView(blocks: blocks)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
        .task(id: path) {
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
