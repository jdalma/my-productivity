import Foundation

// A landing's report written again at a longer step (T66, D#35, D#36; T67, D#37): a worker lands `자세히`, and the
// detail's `아주 자세히` button has the fixed `claude` call (UsageAdvice.swift) write the longer one from the
// report, the ticket, the landing's diff and its review report, in the into format's cells. What it writes is kept
// in the team's docs folder; the board and the report it was written from are only read.

public enum ReportDetailLevel: String, CaseIterable, Sendable {
    case full = "아주 자세히"
}

/// What one conversion is written from. Inputs that are missing are nil and left out of the request.
public struct ReportDetailInput: Equatable, Sendable {
    public var report: String
    public var ticket: String?
    public var diff: String?
    public var review: String?
    /// Why a code landing's diff is not there: git could not give it, or the landing names no repository (R66 L2).
    public var noDiff: String? = nil
    /// A document task's landing: it has no commit, and its format is the design doc's.
    public var document: Bool
}

/// `<docs>/<team>/reports/detail/<landing id>-<step>.md`: a landing does not change, so the path is the cache key.
public func reportDetailPath(team: String, landing: String, level: ReportDetailLevel, base: String = stateRootBase()) -> String? {
    guard let docs = documentsFolder(team: team, base: base), !landing.isEmpty, !landing.contains("/") else { return nil }
    return docs + "/reports/detail/\(landing)-\(level.rawValue).md"
}

/// The into format's file: the PR's for a code task, the design doc's for a document task.
public func reportDetailFormatPath(document: Bool, home: String = homeDirectory()) -> String {
    "\(home)/.claude/skills/into/formats/\(document ? "design-doc" : "pr").md"
}

/// The report's text: a file's content when `report` names one, the board's sentence as it is otherwise (T59#1).
/// A path that cannot be read is a failure, not a sentence. `~/` is the home folder (R66 L1).
func reportDetailReport(_ report: String, home: String = homeDirectory()) -> Result<String, UsageAdviceFailure> {
    let path = report.hasPrefix("~/") ? home + report.dropFirst() : report
    guard path.hasPrefix("/") else { return .success(report) }
    switch readPage(path, what: "담당 보고서") {
    case .read(let text): return .success(text)
    case .unreadable(let why): return .failure(UsageAdviceFailure(reason: why))
    }
}

/// Gathers the four inputs (D#36). A ticket or review report that cannot be read is left out; a diff git cannot give
/// is left out with the reason, which the request says.
public func reportDetailInput(landing: TaskBoardLanding, ticketPath: String?, reviewReport: String?,
                              home: String = homeDirectory()) -> Result<ReportDetailInput, UsageAdviceFailure> {
    guard let report = landing.reportPath?.nonEmpty else { return .failure(UsageAdviceFailure(reason: "이 제출에는 담당 보고서가 없습니다.")) }
    func page(_ path: String?) -> String? {
        guard let path = path?.nonEmpty, case .read(let text) = readPage(path, what: "보고서") else { return nil }
        return text
    }
    let document = landing.commit.isEmpty
    var diff: String?, noDiff: String?
    if !document {
        if let repo = landing.repo, let base = landing.baseCommit {
            let r = try? git(.diff, ["--no-color", "--no-ext-diff", "--no-textconv", "--end-of-options", base, landing.commit], in: repo)
            if let r, r.status == 0 { diff = r.stdout.nonEmpty } else {
                noDiff = "\(repo)에서 git diff \(base) \(landing.commit)이 실패했다" + (r.map { ": " + $0.stderr.prefix(200) } ?? ".")
            }
        } else {
            noDiff = "제출 기록에 저장소나 기준 커밋이 없다."
        }
    }
    return reportDetailReport(report, home: home).map {
        ReportDetailInput(report: $0, ticket: page(ticketPath), diff: diff, review: page(reviewReport), noDiff: noDiff, document: document)
    }
}

/// What goes to `claude` on stdin: the order, the format, then each input that is there under its own heading.
public func reportDetailRequest(_ input: ReportDetailInput, level: ReportDetailLevel, format: String) -> String {
    var parts = [
        """
        아래 '담당 보고서'를 '포맷'의 `\(level.rawValue)` 단계로 다시 써라.
        - `\(level.rawValue)`까지의 칸을 포맷의 순서대로 채운다. `자세히`는 `간단히`에, `아주 자세히`는 `자세히`에 더한다.
        - 원문(보고서, 티켓, diff, 리뷰 보고서)에 없는 칸은 뺀다. 칸을 채우려고 지어내지 않는다.
        - 보고서와 diff가 다르면 diff를 따르고 다르다고 적는다.
        - 한국어 markdown으로 본문만 쓴다. 머리말과 맺음말은 쓰지 않는다.
        """,
        "# 포맷\n\n" + format,
        "# 담당 보고서\n\n" + input.report,
    ]
    if let t = input.ticket { parts.append("# 티켓\n\n" + t) }
    if let d = input.diff { parts.append("# diff\n\n```diff\n" + d + "\n```") }
    if let why = input.noDiff { parts.append("# diff\n\ndiff를 읽지 못했다: \(why)\ndiff가 근거인 칸은 빼고, 글 끝에 diff 없이 썼다고 적어라.") }
    if let r = input.review { parts.append("# 리뷰 보고서\n\n" + r) }
    return parts.joined(separator: "\n\n") + "\n"
}

public let reportDetailTimeout: TimeInterval = 300

/// UsageAdvice's call with its own role: no tools, safe mode, no transcript.
public let reportDetailArguments = usageAdviceArguments.dropLast(2) + [
    "--system-prompt", "너는 작업 보고서를 주어진 포맷의 칸에 맞춰 한국어로 다시 쓰는 편집자다. 원문에 없는 내용은 쓰지 않는다.",
]

/// The call the app makes; blocks until it ends.
public func runReportDetail(_ request: String) -> Result<String, UsageAdviceFailure> {
    guard let claude = usageAdviceExecutables().first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
        return .failure(.notFound)
    }
    return runUsageAdvice(request, command: [claude] + reportDetailArguments, timeout: reportDetailTimeout)
}

/// The kept file's path: read from disk when it is there (`run` is not called), written by `run` otherwise.
public func reportDetail(team: String, landing: TaskBoardLanding, ticketPath: String?, reviewReport: String?, level: ReportDetailLevel,
                         base: String = stateRootBase(), home: String = homeDirectory(),
                         run: (String) -> Result<String, UsageAdviceFailure> = runReportDetail) -> Result<String, UsageAdviceFailure> {
    guard let path = reportDetailPath(team: team, landing: landing.id, level: level, base: base) else {
        return .failure(UsageAdviceFailure(reason: "저장할 경로를 정하지 못했습니다: \(team) \(landing.id)"))
    }
    if FileManager.default.fileExists(atPath: path) { return .success(path) }
    let input: ReportDetailInput
    switch reportDetailInput(landing: landing, ticketPath: ticketPath, reviewReport: reviewReport, home: home) {
    case .success(let i): input = i
    case .failure(let f): return .failure(f)
    }
    let formatPath = reportDetailFormatPath(document: input.document, home: home)
    guard case .read(let format) = readPage(formatPath, what: "포맷") else {
        return .failure(UsageAdviceFailure(reason: "포맷 파일을 읽지 못했습니다: \(formatPath)"))
    }
    return run(reportDetailRequest(input, level: level, format: format)).flatMap { keep($0, at: path) }
}

// MARK: a ticket (T67, D#37, D#38)

/// `<docs>/<team>/tickets/detail/<task id>-아주 자세히.md`. A ticket can change (board-edit): the file is kept only
/// while the ticket, its goals and the format are the ones it was written from; while the goals' order cannot be
/// read, while the ticket and the format are.
public func ticketDetailPath(team: String, task: String, base: String = stateRootBase()) -> String? {
    guard let docs = documentsFolder(team: team, base: base), !task.isEmpty, !task.contains("/") else { return nil }
    return docs + "/tickets/detail/\(task)-\(ReportDetailLevel.full.rawValue).md"
}

/// `<docs>/formats/ticket.md`, beside the teams' docs folders: pm's file, not a skill's.
public func ticketDetailFormatPath(base: String = stateRootBase()) -> String {
    URL(fileURLWithPath: base).deletingLastPathComponent().appendingPathComponent("docs/formats/ticket.md").path
}

/// The goal files a task's ticket is written again with, as the goals' order (`goal-order`) gives them.
public struct TicketGoals: Equatable, Sendable {
    /// The goals whose order has the task.
    public var paths: [String] = []
    /// Goal files with no order to find the task in (no `## 순서`, a cycle, errors): one that names the task goes too.
    public var unordered: [String] = []
    /// The order was not read (not yet, a failure, a my-team without `goal-order`): which goals the task is in is not known.
    public var orderUnread = false

    public init(paths: [String] = [], unordered: [String] = [], orderUnread: Bool = false) {
        self.paths = paths
        self.unordered = unordered
        self.orderUnread = orderUnread
    }
}

public func ticketGoals(of task: String, in read: GoalOrderRead?) -> TicketGoals {
    guard case .ok(let goals)? = read else { return TicketGoals(orderUnread: true) }
    return TicketGoals(paths: goals.filter { $0.waves.contains { $0.contains { $0.task == task } } }.map(\.path),
                       unordered: goals.filter(\.waves.isEmpty).map(\.path))
}

public struct TicketDetailInput: Equatable, Sendable {
    public var ticket: String
    /// The goal files the task is in that could be read.
    public var goals: [String]
    /// Why goals may be missing from `goals`, a line each: the kept file starts with them.
    public var missing: [String] = []
}

/// The ticket must be read; a goal file that cannot be read is left out, and said missing.
public func ticketDetailInput(task: String, ticketPath: String, goals: TicketGoals) -> Result<TicketDetailInput, UsageAdviceFailure> {
    switch readPage(ticketPath, what: "티켓") {
    case .unreadable(let why): return .failure(UsageAdviceFailure(reason: why))
    case .read(let ticket):
        var input = TicketDetailInput(ticket: ticket, goals: [])
        if goals.orderUnread { input.missing.append("목표의 순서를 읽지 못해 목표 파일 없이 썼다.") }
        for p in goals.paths {
            if case .read(let t) = readPage(p, what: "목표") { input.goals.append(t) } else { input.missing.append("목표 파일을 읽지 못하고 썼다: \(p)") }
        }
        // not \b: a particle follows the id with no space (`T9는`), and Hangul is a word character
        let named = "(?<![A-Za-z0-9])" + NSRegularExpression.escapedPattern(for: task) + "(?![0-9])"
        for p in goals.unordered {
            guard case .read(let t) = readPage(p, what: "목표") else {
                input.missing.append("목표 파일을 읽지 못하고 썼다: \(p)")
                continue
            }
            if t.range(of: named, options: .regularExpression) != nil { input.goals.append(t) }
        }
        return .success(input)
    }
}

public func ticketDetailRequest(_ input: TicketDetailInput, format: String) -> String {
    let level = ReportDetailLevel.full.rawValue
    var parts = [
        """
        아래 '티켓'을 '포맷'의 `\(level)` 단계로 다시 써라.
        - `\(level)`까지의 칸을 포맷의 순서대로 채운다. `\(level)`은 앞 단계의 칸에 더한다.
        - 원문(티켓, 목표)에 없는 칸은 뺀다. 칸을 채우려고 지어내지 않는다.
        - 한국어 markdown으로 본문만 쓴다. 머리말과 맺음말은 쓰지 않는다.
        """,
        "# 포맷\n\n" + format,
        "# 티켓\n\n" + input.ticket,
    ]
    parts += input.goals.map { "# 목표\n\n" + $0 }
    return parts.joined(separator: "\n\n") + "\n"
}

/// The kept file's path: read from disk while the request is the one it was written from (`run` is not called),
/// written by `run` otherwise. While the goals' order cannot be read, a file kept from the same ticket and format is
/// read too, whatever goals it was written with. One written without a goal file, or without the goals' order, says
/// so in its first lines.
public func ticketDetail(team: String, task: String, ticketPath: String, goals: TicketGoals, base: String = stateRootBase(),
                         run: (String) -> Result<String, UsageAdviceFailure> = runReportDetail) -> Result<String, UsageAdviceFailure> {
    guard let path = ticketDetailPath(team: team, task: task, base: base) else {
        return .failure(UsageAdviceFailure(reason: "저장할 경로를 정하지 못했습니다: \(team) \(task)"))
    }
    let input: TicketDetailInput
    switch ticketDetailInput(task: task, ticketPath: ticketPath, goals: goals) {
    case .success(let i): input = i
    case .failure(let f): return .failure(f)
    }
    let formatPath = ticketDetailFormatPath(base: base)
    guard case .read(let format) = readPage(formatPath, what: "포맷") else {
        return .failure(UsageAdviceFailure(reason: "포맷 파일을 읽지 못했습니다: \(formatPath)"))
    }
    let request = ticketDetailRequest(input, format: format)
    let missing = input.missing.map { $0 + "\n\n" }.joined()
    // without the goals: while their order cannot be read, a file kept from this ticket and format stays, the one
    // written with its goals too
    let alone = ticketDetailRequest(TicketDetailInput(ticket: input.ticket, goals: []), format: format)
    if isKept(path, from: missing + request) || (goals.orderUnread && isKept(path, from: alone, line: 1)) { return .success(path) }
    return run(request).flatMap { keep(missing + $0, at: path, from: [missing + request, alone]) }
}

// MARK: a kept file that can go stale

/// Beside a kept file: the hash of what it was written from, and on a line each those of the parts of it a caller
/// compares alone.
private func keptFromPath(_ path: String) -> String { path + ".from" }

/// Whether the file at `path` was written from `source`. The source is the one read before the run, so a file
/// whose inputs changed while its run went is not kept for the inputs that are there now.
func isKept(_ path: String, from source: String, line: Int = 0) -> Bool {
    guard FileManager.default.fileExists(atPath: path),
          let hashes = (try? String(contentsOfFile: keptFromPath(path), encoding: .utf8))?.split(separator: "\n"),
          hashes.indices.contains(line) else { return false }
    return hashes[line] == sha256(Data(source.utf8))
}

/// `keep`, with the hash of each of `sources` beside the file. The old hashes go first: a write that stops halfway
/// leaves a file no source matches.
func keep(_ text: String, at path: String, from sources: [String]) -> Result<String, UsageAdviceFailure> {
    let from = URL(fileURLWithPath: keptFromPath(path))
    try? FileManager.default.removeItem(at: from)
    return keep(text, at: path).map {
        try? Data(sources.map { sha256(Data($0.utf8)) }.joined(separator: "\n").utf8).write(to: from, options: .atomic)
        return $0
    }
}

/// Writes `text` whole at `path`, its folder made first.
func keep(_ text: String, at path: String) -> Result<String, UsageAdviceFailure> {
    let url = URL(fileURLWithPath: path)
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((text + "\n").utf8).write(to: url, options: .atomic)
        return .success(path)
    } catch {
        return .failure(UsageAdviceFailure(reason: "저장하지 못했습니다: \(path): \(error.localizedDescription)"))
    }
}
