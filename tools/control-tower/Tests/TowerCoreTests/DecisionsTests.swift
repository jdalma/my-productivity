import Foundation
import Testing
@testable import TowerCore

// The board's decisions (T147): `decisions` of board-status as my-team T146 writes it (Fixtures/board-decisions.json
// is its real output: D#1 open, D#2 answered, T1:1 the wait of task T1), and a board from before T146 without it.

private func status(_ json: String) throws -> TaskBoardStatus {
    guard case .ok(let s) = parseTaskBoard(CommandResult(status: 0, stdout: json, stderr: "")) else { throw MyTeamError(description: "not ok") }
    return s
}

private func board() throws -> TaskBoardStatus { try status(try fixture("board-decisions.json")) }

/// The fixture with its `decisions` replaced: by `items`, or left out (a my-team before T146).
private func board(decisions items: String?) throws -> TaskBoardStatus {
    var json = try JSONSerialization.jsonObject(with: try fixtureData("board-decisions.json")) as! [String: Any]
    json["decisions"] = items.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) }
    return try status(String(data: try JSONSerialization.data(withJSONObject: json), encoding: .utf8)!)
}

@Test func readsOpenAnsweredAndTaskBoundDecisions() throws {
    let s = try board()
    #expect(openDecisions(s).map(\.id) == ["D#1", "T1:1"], "open ones in the order asked")
    #expect(pastDecisions(s).map(\.id) == ["D#2"])
    let d1 = try #require(openDecisions(s).first)
    #expect(d1.taskId == nil && d1.tasks == ["T1"] && d1.open)
    #expect(d1.brief.question == "결정 목록을 작업 목록과 합칩니까?")
    #expect(d1.brief.context == "작업판 창에 결정 목록을 넣는다")
    #expect(d1.brief.options.map(\.label) == ["A", "B"] && d1.brief.options[0].pros == ["한눈에 본다"])
    #expect(d1.brief.recommendation?.option == "B" && d1.brief.refs == ["docs/board.md"])
    #expect(d1.brief.askedBy == "dev" && d1.brief.askedAt != nil)
    let d2 = try #require(pastDecisions(s).first)
    #expect(!d2.open && d2.chosen == "A" && d2.answer == "사용자: 전부 보여 준다" && d2.answeredBy == "pm" && d2.answeredAt != nil)
    let wait = openDecisions(s)[1]
    #expect(wait.taskId == "T1" && wait.related == ["T1"])
}

@Test func aDecisionMissingFieldsStillReads() throws {
    let s = try board(decisions: #"[{"id":"D#9","state":"open"},{"id":"D#8","state":"answered","question":"q","options":[{"label":"A"},7]}]"#)
    #expect(openDecisions(s).map(\.id) == ["D#9"])
    let open = try #require(openDecisions(s).first)
    #expect(open.brief.question == "" && open.brief.options.isEmpty && open.tasks.isEmpty && open.taskId == nil)
    let past = try #require(pastDecisions(s).first)
    #expect(past.brief.options.map(\.label) == ["A"] && past.brief.unreadOptions == 1 && past.chosen == nil)
}

@Test func R4L2_aFieldOfTheWrongTypeOrAnEntryThatIsNoObjectFailsNoRead() throws {
    let s = try board(decisions: #"[{"id":"D#1","state":"open","question":5,"tasks":"T1"},7,{"id":"D#2","state":"open","question":"ok"}]"#)
    #expect(openDecisions(s).map(\.id).contains("D#2"))
    let bad = try #require(boardDecisions(s).first { $0.id == "D#1" })
    #expect(bad.open && bad.brief.question == "" && bad.tasks.isEmpty, "the rest of the entry stays")
}

@Test func R4L3_onlyOpenIsOpenAndDecisionsWithoutAnIdAreToldApart() throws {
    let s = try board(decisions: #"[{"state":"open","question":"a"},{"state":"open","question":"b"},{"id":"D#3","state":"later"},{"id":"D#4"}]"#)
    #expect(boardDecisions(s).map(\.id) == ["?1", "?2", "D#3", "D#4"])
    #expect(openDecisions(s).map(\.brief.question) == ["a", "b"], "an unknown or missing state is not the user's turn")
}

@Test func aBoardBeforeT146StandsItsWaitingTasksForDecisions() throws {
    let s = try board(decisions: nil)
    #expect(s.decisions == nil)
    #expect(openDecisions(s).map(\.id) == ["T1:?"])
    #expect(openDecisions(s)[0].brief.question == "결정 목록은 어느 창에 둡니까?" && openDecisions(s)[0].taskId == "T1")
    #expect(pastDecisions(s).isEmpty)
}

@Test func R4S1_aWaitingTaskWithoutABriefIsStillADecision() throws {
    var json = try JSONSerialization.jsonObject(with: try fixtureData("board-decisions.json")) as! [String: Any]
    json["decisions"] = nil
    var tasks = json["tasks"] as! [[String: Any]]
    tasks[0]["waiting"] = NSNull()
    json["tasks"] = tasks
    let s = try status(String(data: try JSONSerialization.data(withJSONObject: json), encoding: .utf8)!)
    #expect(openDecisions(s).map(\.id) == ["T1:?"])
    #expect(openDecisions(s)[0].brief.question == "" && openDecisions(s)[0].taskId == "T1")
}

@Test func aTasksDecisionsAreTheOnesTiedToIt() throws {
    let s = try board()
    #expect(decisions(of: "T1", in: s).map(\.id) == ["D#1", "T1:1", "D#2"], "open first in the order asked, then the answered")
    #expect(decisions(of: "T2", in: s).isEmpty)
}

@Test func R4L4_aWaitIsTheSameDecisionBeforeAndAfterT146() throws {
    var seen = SeenDecisions()
    #expect(seen.news(try board(decisions: nil), team: "alpha").isEmpty, "the first read tells nothing")
    #expect(seen.news(try board(), team: "alpha").map(\.id) == ["D#1"], "T1:? and T1:1 are one decision; D#1 is new")
}

/// The fixture's wait of T1 as a board lists it, asked at `at`.
private func waitOfT1(at: String) throws -> TaskBoardStatus {
    try board(decisions: #"[{"id":"T1:1","task_id":"T1","tasks":["T1"],"state":"open","question":"결정 목록은 어느 창에 둡니까?","asked_at":"\#(at)"}]"#)
}

@Test func R4aL1_aWaitStampedAMomentApartIsOneDecision() throws {
    var seen = SeenDecisions()
    _ = seen.news(try waitOfT1(at: "2026-11-16T07:00:00.100Z"), team: "alpha")
    #expect(seen.news(try waitOfT1(at: "2026-11-16T07:00:00.101Z"), team: "alpha").isEmpty, "1 ms apart: the same wait")
    #expect(seen.news(try waitOfT1(at: "2026-11-16T07:05:00.000Z"), team: "alpha").map(\.id) == ["T1:1"],
            "the same question asked again minutes later is a new decision")
}

@Test func R4aL2_eachTeamsFirstReadTellsNothing() throws {
    var seen = SeenDecisions()
    _ = seen.news(try board(decisions: "[]"), team: "beta")
    #expect(seen.news(try board(), team: "alpha").isEmpty, "alpha's first good read came late: still nothing")
    #expect(seen.news(try board(), team: "alpha").isEmpty)
}

@Test func aPickedDecisionStaysPickedAndIsToldFromATask() throws {
    let s = try board()
    #expect(keepTaskSelection("D#1", in: s) == "D#1")
    #expect(keepTaskSelection("T1:1", in: s) == "T1:1")
    #expect(keepTaskSelection("D#7", in: s) == nil)
    #expect(isDecisionId("D#1") && isDecisionId("T1:1") && !isDecisionId("T1") && !isDecisionId("D1"))
}

// T174: the user's own answer from the app, by my-team's board-answer as `user` (T173).

@Test func theUsersAnswerIsBoardAnswerAsUserForTheDecisionOrItsWaitingTask() throws {
    let s = try board()
    let d1 = try #require(openDecisions(s).first), wait = openDecisions(s)[1]
    let argv = decisionAnswerArgv(team: "lab", decision: d1, chosen: "B", answer: "둘 다 본다", myTeam: "/bin/my-team")
    #expect(Array(argv.prefix(3)) == ["/bin/my-team", "api", "board-answer"] && argv.suffix(1) == ["--json"])
    let input = try #require(try JSONSerialization.jsonObject(with: Data(argv[4].utf8)) as? [String: String])
    #expect(input == ["team_name": "lab", "by": "user", "id": "D#1", "chosen": "B", "answer": "둘 다 본다"])
    let waitInput = decisionAnswerArgv(team: "lab", decision: wait, chosen: "기타", answer: "x", myTeam: "m")[4]
    #expect(waitInput.contains(#""id":"T1:1""#), "a wait is answered by its question's id, so a late answer does not land on the next question")
}

/// A board from before T146 lists no decisions, and a decision may come without an id: the task's id is all there is.
@Test func aWaitWithoutAQuestionNumberIsAnsweredByItsTasksId() throws {
    let s = try board(decisions: nil)
    let wait = try #require(openDecisions(s).first)
    #expect(wait.id == "T1:?")
    #expect(decisionAnswerArgv(team: "lab", decision: wait, chosen: "A", answer: "x", myTeam: "m")[4].contains(#""id":"T1""#))
    var unnamed = wait
    unnamed.id = "?2"
    #expect(decisionAnswerArgv(team: "lab", decision: unnamed, chosen: "A", answer: "x", myTeam: "m")[4].contains(#""id":"T1""#))
}

/// A my-team that takes no question number looks for a task named `T1:1`.
@Test func aMyTeamThatTakesNoQuestionNumberIsSaidSo() {
    let said = { (message: String) in
        decisionAnswerOutcome(CommandResult(status: 1, stdout: #"{"ok":false,"code":"not-found","message":"\#(message)"}"#, stderr: ""))
    }
    #expect(said("no task T1:1") == .failed("설치된 my-team이 앱에서 보낸 답을 받지 않습니다. my-team을 새로 설치하거나, 답을 pm에게 알려 주세요."))
    #expect(said("no task T1") == .failed("no task T1"))
}

/// The choice reaches my-team with the letters the board gave. A program started by the app gets its arguments with
/// Hangul taken apart into jamo (Foundation's `Process`), and my-team compares the choice with the labels letter by
/// letter: so the JSON an argument carries has no letter outside ASCII.
@Test func aHangulChoiceReachesMyTeamLetterForLetter() throws {
    let s = try board()
    let d1 = try #require(openDecisions(s).first)
    for chosen in ["기타", "철회", "바로 고친다", "B", "🙂 둘 다"] {
        let argv = decisionAnswerArgv(team: "실험실", decision: d1, chosen: chosen, answer: "덧붙인 글: 테스트도 더한다", myTeam: "/bin/echo")
        #expect(argv[4].unicodeScalars.allSatisfy { $0.isASCII })
        // /bin/echo stands for my-team: what it prints is what a program gets
        let got = try runCommand([argv[0], argv[4]], timeout: 10).stdout
        let input = try #require(try JSONSerialization.jsonObject(with: Data(got.utf8)) as? [String: String])
        #expect(input["chosen"].map { Array($0.unicodeScalars) } == Array(chosen.unicodeScalars), "\(chosen)")
        #expect(input["answer"].map { Array($0.unicodeScalars) } == Array("덧붙인 글: 테스트도 더한다".unicodeScalars))
        #expect(input["team_name"].map { Array($0.unicodeScalars) } == Array("실험실".unicodeScalars))
    }
}

@Test func aBoardCommandsTeamNameReachesMyTeamLetterForLetter() throws {
    var sent: [String] = []
    _ = runMyTeamApi("board-status", input: ["team_name": "실험실"], bin: "/opt/example/my-team") { argv, _, _ in
        sent = argv
        return CommandResult(status: 0, stdout: "{}", stderr: "")
    }
    let json = try #require(sent.count > 4 ? sent[4] : nil)
    #expect(json.unicodeScalars.allSatisfy { $0.isASCII })
    let input = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: String])
    #expect(input["team_name"].map { Array($0.unicodeScalars) } == Array("실험실".unicodeScalars))
}

/// my-team's refusal of a choice that is none of the options says what the user can do, then my-team's own words.
@Test func aRefusedChoiceSaysWhatToDo() {
    let said = "chosen must be one of 지금 한다, 나중에 한다, 기타, 철회"
    let r = CommandResult(status: 1, stdout: #"{"ok":false,"code":"invalid","message":"\#(said)"}"#, stderr: "")
    guard case .failed(let why) = decisionAnswerOutcome(r) else { Issue.record("not a failure"); return }
    #expect(why.hasPrefix("고른 선택지가 작업판의 선택지와 다릅니다"))
    #expect(why.contains("다시 읽") && why.hasSuffix("(my-team: \(said))"))
}

@Test func myTeamsAnswerIsRecordedOrSaysWhyNot() {
    let r = { (status: Int32, out: String) in CommandResult(status: status, stdout: out, stderr: "") }
    #expect(decisionAnswerOutcome(r(0, #"{"ok":true,"decision":{"id":"D#1"},"notified":["pm"]}"#)) == .recorded(warning: nil))
    #expect(decisionAnswerOutcome(r(0, #"{"ok":true,"notified":[],"warning":"pm pane busy"}"#)) == .recorded(warning: "pm pane busy"))
    // a my-team from before T173 takes `user` for a worker it does not know
    guard case .failed(let old) = decisionAnswerOutcome(r(1, #"{"ok":false,"code":"forbidden","message":"'user' is not in team lab"}"#)) else {
        Issue.record("not a failure"); return
    }
    #expect(old.contains("설치된 my-team"))
    #expect(decisionAnswerOutcome(r(2, "boom")) == .failed("my-team이 2로 끝났습니다: boom"))
    #expect(decisionAnswerOutcome(nil) == .failed("my-team을 실행하지 못했습니다"))
}

/// my-team's words for a board-ask already answered and for a task that no longer waits.
@Test(arguments: ["D#1 is already answered", "T5 is doing; answer needs waiting"])
func anAnswerToADecisionClosedMeanwhileSaysItWasNotRecorded(said: String) {
    let r = CommandResult(status: 1, stdout: #"{"ok":false,"code":"invalid-transition","message":"\#(said)"}"#, stderr: "")
    #expect(decisionAnswerOutcome(r) == .failed("이미 답이 기록됐거나 철회한 결정입니다. 이번에 보낸 답은 기록되지 않았습니다."))
}

@Test func anAnsweredDecisionShowsAsAnsweredBeforeTheNextRead() throws {
    var state = TaskBoardState()
    state.apply(.ok(try board()), at: Date())
    state.answered("D#1", chosen: "B", answer: "둘 다 본다", at: Date(timeIntervalSince1970: 0))
    let s = try #require(state.status)
    #expect(openDecisions(s).map(\.id) == ["T1:1"])
    let d = try #require(pastDecisions(s).first { $0.id == "D#1" })
    #expect(d.chosen == "B" && d.answer == "둘 다 본다" && d.answeredBy == "user" && d.answeredAt == "1970-01-01T00:00:00.000Z")
}

/// R161 S1: a read begun before the answer was recorded ends after it, with the decision still open: the answer stays
/// shown until a read has it closed.
@Test func aReadFromBeforeTheAnswerDoesNotOpenItAgain() throws {
    var state = TaskBoardState()
    let before = try board()
    state.apply(.ok(before), at: Date())
    state.answered("D#1", chosen: "B", answer: "둘 다 본다", at: Date(timeIntervalSince1970: 0))
    state.apply(.ok(before), at: Date())  // the read that began before
    #expect(openDecisions(try #require(state.status)).map(\.id) == ["T1:1"])
    #expect(pastDecisions(try #require(state.status)).first { $0.id == "D#1" }?.answeredBy == "user")
    // my-team's record read: the app's copy goes, and the board's own answer stands from then on
    var recorded = before
    recorded.decisions = recorded.decisions?.map { d in
        var d = d
        if d.id == "D#1" { (d.open, d.chosen, d.answer, d.answeredBy) = (false, "B", "my-team의 기록", "user") }
        return d
    }
    state.apply(.ok(recorded), at: Date())
    state.apply(.ok(before), at: Date())  // were the copy kept, D#1 would still show answered here
    #expect(openDecisions(try #require(state.status)).map(\.id) == ["D#1", "T1:1"])
}

/// R161 L1: board-answer still running at its timeout may have recorded the answer; it is not said to have failed.
@Test func anAnswerPastItsTimeoutMayHaveBeenRecorded() {
    guard case .failed(let why) = decisionAnswerOutcome(CommandResult(status: SIGTERM, stdout: "", stderr: "")) else {
        Issue.record("not a failure"); return
    }
    #expect(why.contains("기록됐을 수") && why.contains("다시 읽"))
}
