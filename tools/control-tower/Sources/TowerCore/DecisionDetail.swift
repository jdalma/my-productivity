import Foundation

// A decision written again at `아주 자세히` (T68, D#39): the decision's every field, the files its refs name, and
// the tickets of the tasks it is tied to go to the fixed `claude` call (ReportDetail.swift) with pm's decision
// format. What it writes is kept in the team's docs folder while the decision has not changed since; the board and
// the files are only read.

/// `<docs>/<team>/decisions/detail/<decision id>-아주 자세히.md`.
public func decisionDetailPath(team: String, decision: String, base: String = stateRootBase()) -> String? {
    guard let docs = documentsFolder(team: team, base: base), !decision.isEmpty, !decision.contains("/") else { return nil }
    return docs + "/decisions/detail/\(decision)-\(ReportDetailLevel.full.rawValue).md"
}

/// `<docs>/formats/decision.md`, beside the teams' docs folders.
public func decisionDetailFormatPath(base: String = stateRootBase()) -> String {
    URL(fileURLWithPath: base).deletingLastPathComponent().appendingPathComponent("docs/formats/decision.md").path
}

/// The decision format my-team gives (`doc-format`, kind decision: the repo's one copy, T165), when it defines the
/// `아주 자세히` level; nil when the call fails or an older my-team gives a format without it.
public func myTeamDecisionFormat() -> String? {
    let argv = [myTeamBin, "api", "doc-format", "--input", #"{"kind":"decision"}"#, "--json"]
    return decisionFormat(answer: try? liveTaskBoardRunner(argv, taskBoardTimeout, Set(taskBoardUnset)))
}

func decisionFormat(answer r: CommandResult?) -> String? {
    struct Answer: Decodable { var ok: Bool; var format: String? }
    guard let r, r.status == 0, let a = try? JSONDecoder().decode(Answer.self, from: Data(r.stdout.utf8)), a.ok,
          let format = a.format, format.contains(ReportDetailLevel.full.rawValue) else { return nil }
    return format
}

/// When the decision last changed: asked, edited (board-decision-edit) or answered (board-answer), the latest.
public func decisionChangedAt(_ d: BoardDecision) -> Date? {
    [d.brief.askedAt, d.editedAt, d.answeredAt].compactMap(parseISO).max().map { Date(timeIntervalSince1970: $0 / 1000) }
}

public struct DecisionDetailInput: Equatable, Sendable {
    /// Every field the board keeps, as Markdown.
    public var decision: String
    /// Each ref: `## <ref>` and the file's text, or `읽지 못함: <ref>`.
    public var refs: [String]
    /// The tied tasks' tickets that could be read.
    public var tickets: [String]
}

/// A ref is read when it is an absolute or `~/` path to a page; any other is said unread, so the call knows it is missing.
public func decisionDetailInput(_ d: BoardDecision, ticketPaths: [String], home: String = homeDirectory()) -> DecisionDetailInput {
    let b = d.brief
    var lines = ["- id: \(d.id)", "- 상태: \(d.open ? "답을 기다림" : "답함")", "- 질문: \(b.question)"]
    if !d.related.isEmpty { lines.append("- 관련 작업: \(d.related.joined(separator: ", "))") }
    if let by = b.askedBy { lines.append("- 물은 사람: \(by) \(b.askedAt ?? "")") }
    if let c = b.context { lines.append("- 배경: \(c)") }
    for o in b.options {
        lines.append("- 선택지 \(o.label): \(o.detail ?? "")")
        lines += o.pros.map { "  - 장점: \($0)" } + o.cons.map { "  - 단점: \($0)" }
    }
    if let r = b.recommendation { lines.append("- 추천: \(r.option ?? "없음") — \(r.reason ?? "")") }
    if let i = b.impact { lines.append("- 영향: \(i)") }
    if !b.refs.isEmpty { lines.append("- 참고: \(b.refs.joined(separator: ", "))") }
    if let chosen = d.chosen { lines.append("- 사용자 결정: \(chosen)\(d.answer.map { " — \($0)" } ?? "") (\(d.answeredBy ?? "?") \(d.answeredAt ?? ""))") }
    let refs = b.refs.map { ref -> String in
        let path = ref.hasPrefix("~/") ? home + ref.dropFirst() : ref
        if path.hasPrefix("/"), case .read(let text) = readPage(path, what: "참고 자료") { return "## \(ref)\n\n\(text)" }
        return "읽지 못함: \(ref)"
    }
    let tickets = ticketPaths.compactMap { p -> String? in if case .read(let t) = readPage(p, what: "티켓") { t } else { nil } }
    return DecisionDetailInput(decision: lines.joined(separator: "\n"), refs: refs, tickets: tickets)
}

public func decisionDetailRequest(_ input: DecisionDetailInput, format: String) -> String {
    let level = ReportDetailLevel.full.rawValue
    var parts = [
        """
        아래 '결정'을 '포맷'의 `\(level)` 단계로 다시 써라.
        - `\(level)`까지의 칸을 포맷의 순서대로 채운다. `\(level)`은 앞 단계의 칸에 더한다.
        - 원문(결정, 참고 자료, 티켓)에 없는 칸은 뺀다. 칸을 채우려고 지어내지 않는다.
        - '읽지 못함'으로 적힌 참고 자료는 읽지 못한 것이다. 그 내용을 짐작해 쓰지 않는다.
        - 한국어 markdown으로 본문만 쓴다. 머리말과 맺음말은 쓰지 않는다.
        """,
        "# 포맷\n\n" + format,
        "# 결정\n\n" + input.decision,
    ]
    parts += input.refs.map { "# 참고 자료\n\n" + $0 }
    parts += input.tickets.map { "# 티켓\n\n" + $0 }
    return parts.joined(separator: "\n\n") + "\n"
}

/// The kept file's path: read from disk while it is newer than the decision's last change (`run` is not called),
/// written by `run` otherwise. The format is `format`'s (my-team's), else the file beside the teams' docs folders.
public func decisionDetail(team: String, decision: BoardDecision, ticketPaths: [String], base: String = stateRootBase(),
                           home: String = homeDirectory(), format: () -> String? = myTeamDecisionFormat,
                           run: (String) -> Result<String, UsageAdviceFailure> = runReportDetail) -> Result<String, UsageAdviceFailure> {
    guard let path = decisionDetailPath(team: team, decision: decision.id, base: base) else {
        return .failure(UsageAdviceFailure(reason: "저장할 경로를 정하지 못했습니다: \(team) \(decision.id)"))
    }
    let kept = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    if let kept, kept >= decisionChangedAt(decision) ?? .distantPast { return .success(path) }
    let formatPath = decisionDetailFormatPath(base: base)
    let text: String
    if let given = format() {
        text = given
    } else if case .read(let file) = readPage(formatPath, what: "포맷") {
        text = file
    } else {
        return .failure(UsageAdviceFailure(reason: "포맷을 읽지 못했습니다: my-team doc-format, \(formatPath)"))
    }
    let input = decisionDetailInput(decision, ticketPaths: ticketPaths, home: home)
    return run(decisionDetailRequest(input, format: text)).flatMap { keep($0, at: path) }
}
