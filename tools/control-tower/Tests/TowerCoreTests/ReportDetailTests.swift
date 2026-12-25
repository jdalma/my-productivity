import Foundation
import Testing
@testable import TowerCore

// A landing's report written again at a longer step (T66). No test runs `claude`: `run` is a stand-in.

private func folder() throws -> String {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-detail-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

private func put(_ text: String, _ path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: URL(fileURLWithPath: path))
}

private func landing(id: String = "T9#1", repo: String? = nil, commit: String = "", base: String? = nil, report: String?) throws -> TaskBoardLanding {
    var o: [String: Any] = ["id": id, "task_id": "T9", "commit": commit, "focus": [], "closes": [], "deployed": NSNull()]
    o["repo"] = repo
    o["base_commit"] = base
    o["report_path"] = report
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(TaskBoardLanding.self, from: JSONSerialization.data(withJSONObject: o))
}

@Test func theKeptFileIsUnderTheTeamsDocsByLandingAndStep() {
    // D#37: the step is the one button's
    #expect(ReportDetailLevel.allCases == [.full])
    #expect(reportDetailPath(team: "my-team", landing: "T61#1", level: .full, base: "/s/teams")
        == "/s/docs/my-team/reports/detail/T61#1-아주 자세히.md")
    #expect(reportDetailPath(team: "../x", landing: "T61#1", level: .full, base: "/s/teams") == nil)
    #expect(reportDetailPath(team: "t", landing: "../T1", level: .full, base: "/s/teams") == nil)
}

@Test func aReportFileIsReadAndTheTicketAndReviewGoWithIt() throws {
    let dir = try folder()
    try put("# 간단히\n한 줄", dir + "/report.md")
    try put("# T9 티켓", dir + "/ticket.md")
    try put("# R9 리뷰", dir + "/review.md")
    let input = try reportDetailInput(landing: landing(report: dir + "/report.md"), ticketPath: dir + "/ticket.md", reviewReport: dir + "/review.md").get()
    #expect(input == ReportDetailInput(report: "# 간단히\n한 줄", ticket: "# T9 티켓", diff: nil, review: "# R9 리뷰", document: true))
}

@Test func aSentenceReportIsTakenAsItIsAndMissingInputsAreLeftOut() throws {
    let input = try reportDetailInput(landing: landing(report: "버튼을 더했다."), ticketPath: "/no/such/ticket.md", reviewReport: nil).get()
    #expect(input == ReportDetailInput(report: "버튼을 더했다.", ticket: nil, diff: nil, review: nil, document: true))
    let request = reportDetailRequest(input, level: .full, format: "FORMAT")
    #expect(request.contains("# 포맷\n\nFORMAT") && request.contains("# 담당 보고서\n\n버튼을 더했다."))
    #expect(!request.contains("# 티켓") && !request.contains("# diff") && !request.contains("# 리뷰 보고서"))
    #expect(request.contains("`아주 자세히` 단계"))
}

@Test func aReportPathThatCannotBeReadIsAFailureAndNoReportIsOne() throws {
    #expect(throws: UsageAdviceFailure.self) { try reportDetailInput(landing: landing(report: "/no/such/report.md"), ticketPath: nil, reviewReport: nil).get() }
    #expect(throws: UsageAdviceFailure.self) { try reportDetailInput(landing: landing(report: nil), ticketPath: nil, reviewReport: nil).get() }
}

@Test func aCodeLandingGivesItsDiffFromBaseToCommit() throws {
    let dir = try folder()
    let env = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"]
    func g(_ args: [String]) throws -> String { try runCommand(["git", "-C", dir] + args, timeout: 30, env: env).stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
    _ = try g(["init", "-q"])
    try put("a\n", dir + "/f.txt")
    _ = try g(["add", "."]); _ = try g(["commit", "-qm", "a"])
    let base = try g(["rev-parse", "HEAD"])
    try put("b\n", dir + "/f.txt")
    _ = try g(["commit", "-qam", "b"])
    let head = try g(["rev-parse", "HEAD"])
    let input = try reportDetailInput(landing: landing(repo: dir, commit: head, base: base, report: "고쳤다."), ticketPath: nil, reviewReport: nil).get()
    #expect(!input.document)
    #expect(input.diff?.contains("-a\n+b") == true)

    // a repository's own text converter never runs
    try put("#!/bin/sh\n: > '\(dir)/ran'\necho same\n", dir + "/conv.sh")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/conv.sh")
    _ = try g(["config", "diff.shown.textconv", dir + "/conv.sh"])
    try put("*.txt diff=shown\n", dir + "/.gitattributes")
    #expect(try reportDetailInput(landing: landing(repo: dir, commit: head, base: base, report: "고쳤다."), ticketPath: nil, reviewReport: nil).get().diff == input.diff)
    #expect(!FileManager.default.fileExists(atPath: dir + "/ran"), "the text converter ran")
}

@Test func aKeptFileIsShownWithoutCallingClaudeAndANewOneIsWrittenOnce() throws {
    let dir = try folder()
    let base = dir + "/teams", home = dir + "/home"
    try put("PR FORMAT", home + "/.claude/skills/into/formats/pr.md")
    try put("DOC FORMAT", home + "/.claude/skills/into/formats/design-doc.md")
    let l = try landing(report: "문서를 썼다.")
    var calls: [String] = []
    let run: (String) -> Result<String, UsageAdviceFailure> = { calls.append($0); return .success("## 한 줄 요약\n긴 글") }

    let path = try reportDetail(team: "t", landing: l, ticketPath: nil, reviewReport: nil, level: .full, base: base, home: home, run: run).get()
    #expect(path == dir + "/docs/t/reports/detail/T9#1-아주 자세히.md")
    #expect(calls.count == 1 && calls[0].contains("DOC FORMAT"))
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "## 한 줄 요약\n긴 글\n")

    let again = try reportDetail(team: "t", landing: l, ticketPath: nil, reviewReport: nil, level: .full, base: base, home: home, run: run).get()
    #expect(again == path && calls.count == 1)
}

@Test func aFailedRunKeepsNoFile() throws {
    let dir = try folder()
    let base = dir + "/teams", home = dir + "/home"
    try put("PR FORMAT", home + "/.claude/skills/into/formats/pr.md")
    let l = try landing(commit: "abc", report: "고쳤다.")
    let result = reportDetail(team: "t", landing: l, ticketPath: nil, reviewReport: nil, level: .full, base: base, home: home) { request in
        #expect(request.contains("PR FORMAT"))
        return .failure(UsageAdviceFailure(reason: "limit"))
    }
    #expect(result == .failure(UsageAdviceFailure(reason: "limit")))
    #expect(!FileManager.default.fileExists(atPath: dir + "/docs/t/reports/detail/T9#1-아주 자세히.md"))
}

@Test func theCallIsUsageAdvicesWithoutToolsOrTranscript() {
    let a = Array(reportDetailArguments)
    #expect(a.first == "-p")
    #expect(a.firstIndex(of: "--tools").map { a[$0 + 1] } == "")
    for flag in ["--safe-mode", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence"] { #expect(a.contains(flag)) }
    #expect(a.filter { $0 == "--system-prompt" }.count == 1)
}

@Test func aReportPathUnderTheHomeFolderIsRead() throws {
    let home = try folder()
    try put("# 간단히", home + "/r.md")
    #expect(try reportDetailReport("~/r.md", home: home).get() == "# 간단히")
}

@Test func aCodeLandingWithoutItsDiffSaysSoInTheRequest() throws {
    let input = try reportDetailInput(landing: landing(commit: "abc", report: "고쳤다."), ticketPath: nil, reviewReport: nil).get()
    #expect(input.diff == nil && input.noDiff == "제출 기록에 저장소나 기준 커밋이 없다.")
    let dir = try folder()
    let failed = try reportDetailInput(landing: landing(repo: dir, commit: "abc", base: "def", report: "고쳤다."), ticketPath: nil, reviewReport: nil).get()
    #expect(failed.noDiff?.hasPrefix("\(dir)에서 git diff def abc이 실패했다") == true)
    #expect(reportDetailRequest(input, level: .full, format: "F").contains("# diff\n\ndiff를 읽지 못했다: 제출 기록에 저장소나 기준 커밋이 없다."))
}

// MARK: a ticket (T67)

@Test func theKeptTicketIsUnderTheTeamsDocsByTaskAndTheFormatIsPms() {
    #expect(ticketDetailPath(team: "my-team", task: "T67", base: "/s/teams") == "/s/docs/my-team/tickets/detail/T67-아주 자세히.md")
    #expect(ticketDetailPath(team: "my-team", task: "../T1", base: "/s/teams") == nil)
    #expect(ticketDetailFormatPath(base: "/s/teams") == "/s/docs/formats/ticket.md")
}

@Test func aTicketGoesWithTheGoalsThatCanBeRead() throws {
    let dir = try folder()
    try put("# T9 티켓", dir + "/T9.md")
    try put("# G1 목표", dir + "/G1.md")
    #expect(try ticketDetailInput(task: "T9", ticketPath: dir + "/T9.md", goals: TicketGoals(paths: [dir + "/G1.md", dir + "/G2.md"])).get()
        == TicketDetailInput(ticket: "# T9 티켓", goals: ["# G1 목표"], missing: ["목표 파일을 읽지 못하고 썼다: \(dir)/G2.md"]))
    let alone = try ticketDetailInput(task: "T9", ticketPath: dir + "/T9.md", goals: TicketGoals()).get()
    #expect(alone == TicketDetailInput(ticket: "# T9 티켓", goals: []))
    let request = ticketDetailRequest(alone, format: "TICKET FORMAT")
    #expect(request.contains("# 포맷\n\nTICKET FORMAT") && request.contains("# 티켓\n\n# T9 티켓") && !request.contains("# 목표"))
    #expect(throws: UsageAdviceFailure.self) { try ticketDetailInput(task: "T9", ticketPath: dir + "/none.md", goals: TicketGoals()).get() }
}

@Test func aKeptTicketIsShownUntilTheTicketChanges() throws {
    let dir = try folder()
    let base = dir + "/teams", ticket = dir + "/T9.md"
    try put("TICKET FORMAT", dir + "/docs/formats/ticket.md")
    try put("# T9", ticket)
    let old = Date(timeIntervalSinceNow: -3600)
    try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: ticket)
    var calls: [String] = []
    let run: (String) -> Result<String, UsageAdviceFailure> = { calls.append($0); return .success("긴 티켓 \(calls.count)") }

    let path = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: []), base: base, run: run).get()
    #expect(path == dir + "/docs/t/tickets/detail/T9-아주 자세히.md")
    #expect(calls.count == 1 && calls[0].contains("TICKET FORMAT"))
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: []), base: base, run: run).get()
    #expect(calls.count == 1)

    // board-edit wrote the ticket again after the kept file
    try put("# T9 고침", ticket)
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: []), base: base, run: run).get()
    #expect(calls.count == 2)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "긴 티켓 2\n")
}

@Test func aTicketThatChangedWhileItsRunWentIsWrittenAgain() throws {
    let dir = try folder()
    let base = dir + "/teams", ticket = dir + "/T9.md"
    try put("TICKET FORMAT", dir + "/docs/formats/ticket.md")
    try put("# T9", ticket)
    let old = Date(timeIntervalSinceNow: -3600)
    var calls: [String] = []
    let run: (String) -> Result<String, UsageAdviceFailure> = {
        calls.append($0)
        // board-edit while `claude` writes: the kept file is still the newer of the two
        if calls.count == 1 {
            try? put("# T9 고침", ticket)
            try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: ticket)
        }
        return .success("긴 티켓 \(calls.count)")
    }
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: []), base: base, run: run).get()
    let path = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: []), base: base, run: run).get()
    #expect(calls.count == 2 && calls[1].contains("# T9 고침"))
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "긴 티켓 2\n")
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: []), base: base, run: run).get()
    #expect(calls.count == 2)
}

@Test func aKeptTicketIsWrittenAgainWhenAGoalOrTheFormatChanges() throws {
    let dir = try folder()
    let base = dir + "/teams", ticket = dir + "/T9.md", goal = dir + "/G1.md", format = dir + "/docs/formats/ticket.md"
    try put("TICKET FORMAT", format)
    try put("# T9", ticket)
    try put("# G1", goal)
    var calls = 0
    let run: (String) -> Result<String, UsageAdviceFailure> = { _ in calls += 1; return .success("긴 티켓 \(calls)") }
    let ask = { _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: [goal]), base: base, run: run).get() }
    try ask(); try ask()
    #expect(calls == 1)
    try put("# G1 고침", goal)
    try ask(); try ask()
    #expect(calls == 2)
    try put("TICKET FORMAT 2", format)
    try ask(); try ask()
    #expect(calls == 3)
}

@Test func aTicketWrittenWithoutAGoalSaysSoAndIsWrittenAgainOnceTheGoalIsThere() throws {
    let dir = try folder()
    let base = dir + "/teams", ticket = dir + "/T9.md", goal = dir + "/G1.md"
    try put("TICKET FORMAT", dir + "/docs/formats/ticket.md")
    try put("# T9", ticket)
    var calls = 0
    let run: (String) -> Result<String, UsageAdviceFailure> = { _ in calls += 1; return .success("긴 티켓 \(calls)") }
    let path = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: [goal]), base: base, run: run).get()
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "목표 파일을 읽지 못하고 썼다: \(goal)\n\n긴 티켓 1\n")
    try put("# G1", goal)
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: [goal]), base: base, run: run).get()
    #expect(calls == 2)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "긴 티켓 2\n")
}

private func goalOrder(_ path: String, waves: String) throws -> GoalOrder {
    let json = #"{"id":"G1","path":"\#(path)","waves":\#(waves),"ready_now":[],"unregistered":[],"errors":[]}"#
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(GoalOrder.self, from: Data(json.utf8))
}

@Test func aTicketsGoalsAreTheOnesWhoseOrderHasItAndTheOnesWithNoOrderAreKeptApart() throws {
    let ordered = try goalOrder("/g/G1.md", waves: #"[[{"ref":"T9","task":"T9","after":[],"status":"waiting","blocked_by":[]}]]"#)
    let other = try goalOrder("/g/G2.md", waves: #"[[{"ref":"T8","task":"T8","after":[],"status":"waiting","blocked_by":[]}]]"#)
    let unordered = try goalOrder("/g/G3.md", waves: "[]")
    #expect(ticketGoals(of: "T9", in: .ok([ordered, other, unordered])) == TicketGoals(paths: ["/g/G1.md"], unordered: ["/g/G3.md"]))
    #expect(ticketGoals(of: "T9", in: nil) == TicketGoals(orderUnread: true))
    #expect(ticketGoals(of: "T9", in: .unsupported) == TicketGoals(orderUnread: true))
}

@Test func aGoalWithNoOrderGoesWithTheTicketWhenItNamesTheTask() throws {
    let dir = try folder()
    try put("# T9 티켓", dir + "/T9.md")
    try put("# G3\n- T9 캐시", dir + "/G3.md")
    try put("# G4\n- T90, T19, AT9", dir + "/G4.md")
    try put("# G5\nT9는 캐시를 고친다", dir + "/G5.md")
    let input = try ticketDetailInput(task: "T9", ticketPath: dir + "/T9.md",
                                      goals: TicketGoals(unordered: [dir + "/G3.md", dir + "/G4.md", dir + "/G5.md", dir + "/none.md"])).get()
    #expect(input == TicketDetailInput(ticket: "# T9 티켓", goals: ["# G3\n- T9 캐시", "# G5\nT9는 캐시를 고친다"],
                                       missing: ["목표 파일을 읽지 못하고 썼다: \(dir)/none.md"]))
}

@Test func aTicketWrittenWithoutTheGoalsOrderSaysSoAndIsWrittenAgainOnceTheOrderIsRead() throws {
    let dir = try folder()
    let base = dir + "/teams", ticket = dir + "/T9.md"
    try put("TICKET FORMAT", dir + "/docs/formats/ticket.md")
    try put("# T9", ticket)
    var calls = 0
    let run: (String) -> Result<String, UsageAdviceFailure> = { _ in calls += 1; return .success("긴 티켓 \(calls)") }
    let path = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(orderUnread: true), base: base, run: run).get()
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "목표의 순서를 읽지 못해 목표 파일 없이 썼다.\n\n긴 티켓 1\n")
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(orderUnread: true), base: base, run: run).get()
    #expect(calls == 1)
    // the order came, and the task is in no goal: the same request, without the line
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(), base: base, run: run).get()
    #expect(calls == 2)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "긴 티켓 2\n")
}

@Test func aTicketKeptWithItsGoalsIsShownWhileTheGoalsOrderCannotBeRead() throws {
    let dir = try folder()
    let base = dir + "/teams", ticket = dir + "/T9.md", goal = dir + "/G1.md"
    try put("TICKET FORMAT", dir + "/docs/formats/ticket.md")
    try put("# T9", ticket)
    try put("# G1", goal)
    var calls: [String] = []
    let run: (String) -> Result<String, UsageAdviceFailure> = { calls.append($0); return .success("긴 티켓 \(calls.count)") }
    let unread = TicketGoals(orderUnread: true)
    let path = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: [goal]), base: base, run: run).get()
    // goal-order failed for one read: the file written with the goal stays
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: unread, base: base, run: run).get()
    #expect(calls.count == 1)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "긴 티켓 1\n")
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: [goal]), base: base, run: run).get()
    #expect(calls.count == 1)
    // the ticket changed meanwhile: written again, without the goal and saying so
    try put("# T9 고침", ticket)
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: unread, base: base, run: run).get()
    #expect(calls.count == 2 && !calls[1].contains("# G1"))
    #expect(try String(contentsOfFile: path, encoding: .utf8) == "목표의 순서를 읽지 못해 목표 파일 없이 썼다.\n\n긴 티켓 2\n")
    // the order is read again: the goal goes with it
    _ = try ticketDetail(team: "t", task: "T9", ticketPath: ticket, goals: TicketGoals(paths: [goal]), base: base, run: run).get()
    #expect(calls.count == 3 && calls[2].contains("# G1"))
}
