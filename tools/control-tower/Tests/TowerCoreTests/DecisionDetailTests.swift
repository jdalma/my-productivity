import Foundation
import Testing
@testable import TowerCore

// A decision written again at `아주 자세히` (T68). No test runs `claude`: `run` is a stand-in.

private func folder() throws -> String {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-decision-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

private func put(_ text: String, _ path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func decision(refs: [String] = [], answeredAt: String? = nil, editedAt: String? = nil) throws -> BoardDecision {
    var o: [String: Any] = [
        "id": "D#9", "tasks": ["T9"], "state": answeredAt == nil ? "open" : "answered",
        "question": "A입니까, B입니까?", "context": "배경 문장.", "impact": "영향 문장.", "refs": refs,
        "options": [["label": "A", "detail": "A를 한다", "pros": ["빠르다"], "cons": ["좁다"]], ["label": "B", "detail": "B를 한다"]],
        "recommendation": ["option": "A", "reason": "빠르다"], "asked_by": "pm", "asked_at": "2026-12-01T04:00:00.000Z",
    ]
    o["answered_at"] = answeredAt
    o["edited_at"] = editedAt
    if answeredAt != nil { o["chosen"] = "A"; o["answer"] = "A로 간다" }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(BoardDecision.self, from: JSONSerialization.data(withJSONObject: o))
}

@Test func theKeptFileIsUnderTheTeamsDocsByDecisionAndTheFormatIsPms() {
    #expect(decisionDetailPath(team: "my-team", decision: "D#39", base: "/s/teams") == "/s/docs/my-team/decisions/detail/D#39-아주 자세히.md")
    #expect(decisionDetailPath(team: "my-team", decision: "T5:1", base: "/s/teams") == "/s/docs/my-team/decisions/detail/T5:1-아주 자세히.md")
    #expect(decisionDetailPath(team: "my-team", decision: "../D#1", base: "/s/teams") == nil)
    #expect(decisionDetailFormatPath(base: "/s/teams") == "/s/docs/formats/decision.md")
}

@Test func refsAreReadOrSaidUnreadAndTheTiedTicketsGoWithThem() throws {
    let home = try folder()
    try put("# 근거", home + "/notes/a.md")
    try put("# T9 티켓", home + "/T9.md")
    let d = try decision(refs: ["~/notes/a.md", home + "/none.md", "tools/x.swift"], answeredAt: "2026-12-01T05:00:00.000Z")
    let input = decisionDetailInput(d, ticketPaths: [home + "/T9.md", home + "/T8.md"], home: home)
    #expect(input.refs == ["## ~/notes/a.md\n\n# 근거", "읽지 못함: \(home)/none.md", "읽지 못함: tools/x.swift"])
    #expect(input.tickets == ["# T9 티켓"])
    for part in ["D#9", "A입니까, B입니까?", "배경 문장.", "A를 한다", "빠르다", "좁다", "영향 문장.", "A로 간다"] {
        #expect(input.decision.contains(part))
    }
    let alone = decisionDetailInput(try decision(), ticketPaths: [], home: home)
    #expect(alone.refs.isEmpty && alone.tickets.isEmpty)
    let request = decisionDetailRequest(alone, format: "DECISION FORMAT")
    #expect(request.contains("# 포맷\n\nDECISION FORMAT") && request.contains("# 결정\n\n") && !request.contains("# 티켓") && !request.contains("# 참고"))
}

@Test func aKeptDecisionIsShownUntilTheDecisionChanges() throws {
    let dir = try folder()
    let base = dir + "/teams"
    try put("DECISION FORMAT", dir + "/docs/formats/decision.md")
    var calls: [String] = []
    let run: (String) -> Result<String, UsageAdviceFailure> = { calls.append($0); return .success("긴 결정 \(calls.count)") }

    let open = try decision()
    let path = try decisionDetail(team: "t", decision: open, ticketPaths: [], base: base, home: dir, format: { nil }, run: run).get()
    #expect(path == dir + "/docs/t/decisions/detail/D#9-아주 자세히.md")
    #expect(calls.count == 1 && calls[0].contains("DECISION FORMAT"))
    _ = try decisionDetail(team: "t", decision: open, ticketPaths: [], base: base, home: dir, format: { nil }, run: run).get()
    #expect(calls.count == 1)

    // board-answer after the kept file was written
    let later = ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: 60))
    _ = try decisionDetail(team: "t", decision: decision(answeredAt: later), ticketPaths: [], base: base, home: dir, format: { nil }, run: run).get()
    #expect(calls.count == 2)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "긴 결정 2\n")
}

@Test func aDecisionAnsweredWhileItsRunWentIsWrittenAgain() throws {
    let dir = try folder()
    let base = dir + "/teams"
    try put("DECISION FORMAT", dir + "/docs/formats/decision.md")
    var calls: [String] = []
    let run: (String) -> Result<String, UsageAdviceFailure> = { calls.append($0); return .success("긴 결정 \(calls.count)") }
    _ = try decisionDetail(team: "t", decision: decision(), ticketPaths: [], base: base, home: dir, format: { nil }, run: run).get()
    // board-answer while `claude` wrote: the kept file is newer than the answer
    let answered = try decision(answeredAt: "2026-12-01T05:00:00.000Z")
    let path = try decisionDetail(team: "t", decision: answered, ticketPaths: [], base: base, home: dir, format: { nil }, run: run).get()
    #expect(calls.count == 2 && calls[1].contains("A로 간다"))
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "긴 결정 2\n")
    _ = try decisionDetail(team: "t", decision: answered, ticketPaths: [], base: base, home: dir, format: { nil }, run: run).get()
    #expect(calls.count == 2)
}

/// T171: the format is my-team's (`doc-format`, kind decision), the repo's one copy (T165), when it defines
/// `아주 자세히`; the file beside the teams' docs folders when the call fails or an older my-team gives one without it.
@Test func theDecisionFormatIsMyTeamsWhenItDefinesTheFullLevel() throws {
    let full = "| 아주 자세히 | 근거 발췌 | (버튼) | … |"
    let answer = { (status: Int32, stdout: String) in CommandResult(status: status, stdout: stdout, stderr: "") }
    #expect(decisionFormat(answer: answer(0, ##"{"ok":true,"kind":"decision","format":"# 결정\n\##(full)"}"##)) == "# 결정\n\(full)")
    #expect(decisionFormat(answer: answer(0, ##"{"ok":true,"kind":"decision","format":"# 결정, 자세히까지"}"##)) == nil, "before T165")
    #expect(decisionFormat(answer: answer(1, #"{"ok":false,"code":"invalid"}"#)) == nil)
    #expect(decisionFormat(answer: answer(0, "not json")) == nil)
    #expect(decisionFormat(answer: nil) == nil, "my-team did not run")

    let dir = try folder()
    try put("FILE FORMAT", dir + "/docs/formats/decision.md")
    var asked = ""
    let run: (String) -> Result<String, UsageAdviceFailure> = { asked = $0; return .success("긴 결정") }
    _ = try decisionDetail(team: "t", decision: decision(), ticketPaths: [], base: dir + "/teams", home: dir,
                           format: { "MY-TEAM FORMAT" }, run: run).get()
    #expect(asked.contains("# 포맷\n\nMY-TEAM FORMAT") && !asked.contains("FILE FORMAT"))
}
