import Foundation
import Testing
@testable import TowerCore

// What the board says a worker is doing, from the files and processes the app reads. The session files have the shape
// Claude Code 2.1.358 wrote on a pty.

private let t0 = 1_798_162_400_000.0
private func iso(_ seconds: Double) -> String { isoString(ms: Int64(t0 + seconds * 1000)) }

private let teamSession = "my-team-demo"
private let shellPid = 900
private let cliPid = 901

private func file(_ pid: Int, at seconds: Double, _ fields: [String: Any]) -> ClaudeRecord {
    let base: [String: Any] = ["pid": pid, "cwd": "/w", "sessionId": "s\(pid)", "kind": "interactive", "statusUpdatedAt": t0 + seconds * 1000]
    let data = try! JSONSerialization.data(withJSONObject: base.merging(fields) { $1 })
    return fromSessionJson(try! JSONDecoder().decode(SessionJson.self, from: data), isAlive: { _ in true },
                           transcriptExists: { $0.hasSuffix("/-w/s\(pid).jsonl") }, projectsDir: "/p")!
}

private func paneFile(at seconds: Double = 0, _ fields: [String: Any]) -> ClaudeRecord {
    file(cliPid, at: seconds, fields.merging(["tmux": "\(teamSession):@1.%1"]) { $1 })
}

private let shell = PsRow(pid: shellPid, ppid: 1, args: "-zsh")
private let cli = PsRow(pid: cliPid, ppid: shellPid, args: "claude --model opus")

private let devPane = Pane(session: teamSession, window: "@1", pane: "%1", pid: shellPid, dead: false, windowIndex: nil,
                           layout: nil, workerName: "dev", title: "", cwd: "/w")

private func read(_ claude: [ClaudeRecord], codex: [CodexRecord] = [], rows: [PsRow] = [shell, cli], screen: String = "❯ ",
                  spool: Int = 0, state: StateFile? = nil, teams: [RawTeam]? = nil, after previous: Board? = nil) -> Board {
    var d = CollectDeps.stub
    d.listPanes = { [devPane] }
    d.loadCodexSessions = { _ in codex }
    d.loadTeams = { _ in
        teams ?? [RawTeam(teamName: "demo", session: teamSession + ":0", startedAt: nil, teamAlive: true, workers: [
            RawWorker(name: "dev", paneId: "%1", alive: true, state: state?.state, reason: state?.reason,
                      stateUpdatedAt: state?.updatedAt, spool: spool, unread: 0, sentPending: 0),
        ])]
    }
    d.psSnapshot = { rows }
    d.loadClaudeSessions = { claude }
    d.capturePane = { _ in screen }
    return snapshot(deps: d, previous: previous).board
}

private func dev(_ b: Board) -> Worker { b.teams[0].workers[0] }

// MARK: a session moved to the background

private let parked = paneFile(["status": "busy", "parkedJobId": "b0f4b375"])
private func job(at seconds: Double, _ fields: [String: Any]) -> ClaudeRecord {
    file(950, at: seconds, fields.merging(["kind": "bg", "jobId": "b0f4b375"]) { $1 })
}

@Test func aSessionMovedToTheBackgroundIsInItsJobsState() {
    let idleWhenMoved = paneFile(["status": "idle", "parkedJobId": "b0f4b375"])
    #expect(displayState(dev(read([idleWhenMoved, job(at: 30, ["status": "busy"])]))) == .working)
    #expect(displayState(dev(read([parked, job(at: 90, ["status": "idle"])]))) == .waitingForUser(since: iso(90)))
    #expect(displayState(dev(read([parked, job(at: 60, ["status": "waiting", "waitingFor": "permission prompt"])]))) == .permission(since: iso(60)))
}

@Test func aSessionMovedToTheBackgroundIsOneLineWithTheJobsConversation() {
    let b = read([parked, job(at: 30, ["status": "busy"])])
    #expect(b.loose.isEmpty, "the job is the worker's, not a session of its own")
    #expect(dev(b).pid == cliPid && dev(b).tmux?.pane == "%1", "its place stays the pane")
    #expect(dev(b).transcript == "/p/-w/s950.jsonl")
}

@Test func aMovedSessionWithoutItsJobDoesNotWorkForever() {
    #expect(displayState(dev(read([parked]))) == .idle(since: iso(0)))
    let idleWhenMoved = paneFile(["status": "idle", "parkedJobId": "b0f4b375"])
    #expect(displayState(dev(read([idleWhenMoved]))) == .waitingForUser(since: iso(0)))
}

/// The sessions `~/.claude` holds once a session moved to the background and its job's process is gone.
private func afterTheJobsProcess(state: String?, procStart: String = "") throws -> [ClaudeRecord] {
    let home = try myTeamBase()
    defer { try? FileManager.default.removeItem(atPath: home) }
    let me = ProcessInfo.processInfo.processIdentifier
    try write("\(home)/sessions/\(me).json", """
        {"pid":\(me),"sessionId":"left","cwd":"/w","status":"busy","statusUpdatedAt":\(t0),"parkedJobId":"b0f4b375",
         "procStart":"\(procStart)","tmux":"\(teamSession):@1.%1"}
        """)
    for id in ["left", "moved"] { try write("\(home)/projects/-w/\(id).jsonl", "{}\n") }
    if let state {
        try write("\(home)/jobs/b0f4b375/state.json", """
            {"state":"\(state)","sessionId":"moved","cwd":"/w","lastTerminalAt":"\(iso(90))"}
            """)
    }
    return loadClaudeSessions(dir: "\(home)/sessions", projectsDir: "\(home)/projects", jobsDir: "\(home)/jobs")
}

@Test func aMovedSessionThatEndedStaysMyTurnOnceItsProcessIsGone() throws {
    for state in ["done", "stopped", "failed"] {
        let w = dev(read(try afterTheJobsProcess(state: state)))
        #expect(displayState(w) == .waitingForUser(since: iso(90)), "\(state)")
        #expect(w.myTurn && w.transcript?.hasSuffix("/-w/moved.jsonl") == true, "\(state)")
    }
    for state in ["starting", "working", nil] {
        #expect(displayState(dev(read(try afterTheJobsProcess(state: state)))) == .idle(since: iso(0)), "\(state ?? "no job file")")
    }
}

@Test func aMovedSessionWhoseOwnProcessIsGoneLeavesNothing() throws {
    let reused = PsRow(pid: Int(ProcessInfo.processInfo.processIdentifier), ppid: 1, args: "vim", lstart: "2026-12-25T01:00:00.000Z")
    let b = read(try afterTheJobsProcess(state: "done", procStart: "Thu Oct 29 10:35:09 2026"), rows: [shell, cli, reused])
    #expect(b.loose.isEmpty && !dev(b).myTurn)
}

@Test func theConversationAMovedSessionLeftIsNotOver() {
    let b = read([file(980, at: 0, ["status": "busy", "parkedJobId": "b0f4b375"]), job(at: 30, ["status": "busy"])])
    let facts = [980, 950].map { TranscriptFacts(path: "/p/-w/s\($0).jsonl", id: "s\($0)", agent: .claude, title: "t", cwd: "/w") }
    let history = historySessions(facts, codexTitles: [:], liveTranscripts: runningTranscripts(b))
    #expect(history.count == 2 && history.allSatisfy(\.live), "resuming either would run it twice")
}

@Test func aSpareProcessIsASessionOnlyOnceItTakesAConversation() throws {
    let home = try myTeamBase()
    defer { try? FileManager.default.removeItem(atPath: home) }
    let me = ProcessInfo.processInfo.processIdentifier
    func board(_ fields: String) throws -> Board {
        try write("\(home)/sessions/\(me).json", """
            {"pid":\(me),"sessionId":"f14d33bb","jobId":"f14d33bb","cwd":"/w","kind":"bg","statusUpdatedAt":\(t0),\(fields)}
            """)
        return read(loadClaudeSessions(dir: "\(home)/sessions", projectsDir: "\(home)/projects", jobsDir: "\(home)/jobs"))
    }
    let spare = try board(#""spare":true,"status":"idle""#)
    #expect(spare.loose.isEmpty && myTurnCount(spare) == 0)

    let working = try board(#""status":"busy""#)
    #expect(working.loose.map(\.pid) == [Int(me)] && myTurnCount(working) == 0)
    let answered = try board(#""status":"idle""#)
    #expect(answered.loose.map(\.pid) == [Int(me)] && myTurnCount(answered) == 1)
}

@Test func aJobNoPaneIsParkedOnStaysASessionOfItsOwn() {
    let b = read([paneFile(["status": "idle"]), job(at: 30, ["status": "busy"])])
    #expect(b.loose.map(\.pid) == [950])
    #expect(displayState(dev(b)) == .waitingForUser(since: iso(0)))
}

// MARK: a pane whose CLI is gone

@Test func aPaneLeftWithItsShellHasNoProcessFromTheSecondRead() {
    let first = read([], rows: [shell])
    #expect(displayState(dev(first)) == .idle(since: nil), "a worker just started has only its shell too")
    let second = read([], rows: [shell], after: first)
    #expect(displayState(dev(second)) == .noProcess)
    #expect(displayState(dev(read([], rows: [shell], after: second))) == .noProcess)
    #expect(displayState(dev(read([paneFile(["status": "busy"])], after: second))) == .working, "started again")
}

@Test func aCLIWithoutASessionFileIsNotAMissingOne() {
    for args in ["claude", "node /opt/homebrew/bin/gemini", "/opt/cursor-agent"] {
        let rows = [shell, PsRow(pid: cliPid, ppid: shellPid, args: args)]
        #expect(displayState(dev(read([], rows: rows, after: read([], rows: rows)))) == .idle(since: nil), "\(args)")
    }
    #expect(displayState(dev(read([], rows: [], after: read([], rows: [])))) == .idle(since: nil), "the processes did not read")
}

@Test func theScreenADeadCLILeftAsksForNothing() {
    let dialog = "Do you want to proceed?\n❯ 1. Yes\n  2. No"
    let first = read([], rows: [shell], screen: dialog)
    #expect(!dev(first).myTurn && !dev(first).permissionPrompt)
    #expect(dev(read([], rows: [shell, cli], screen: dialog)).permissionPrompt, "a CLI that is starting asks to trust the folder")
}

@Test func aWorkerThatReportedDoneAndLeftHasNoProcess() {
    let done = StateFile(state: "done", reason: nil, updatedAt: iso(0))
    #expect(displayState(dev(read([], rows: [shell], state: done, after: read([], rows: [shell], state: done)))) == .noProcess)
}

// MARK: an open dialog

@Test func theDialogsOwnReasonDecidesBeforeTheScreen() {
    func state(_ reason: String?, screen: String = "❯ ", spool: Int = 0) -> WorkerDisplayState {
        let fields = ["status": "waiting"].merging(reason.map { ["waitingFor": $0] } ?? [:]) { $1 }
        return displayState(dev(read([paneFile(at: 5, fields)], screen: screen, spool: spool)))
    }
    let planApproval = "Would you like to proceed?\n❯ 1. Yes, and use auto mode\n  2. Yes, manually approve edits\n  3. Tell Claude what to change"
    for reason in ["permission prompt", "worker request", "sandbox request"] {
        #expect(state(reason, screen: planApproval, spool: 1) == .permission(since: iso(5)), "\(reason)")
    }
    let yesNoQuestion = "Would you like to deploy?\n❯ 1. Yes\n  2. No\nEsc to cancel"
    #expect(state("input needed", screen: yesNoQuestion) == .waitingForUser(since: iso(5)))
    #expect(state("input needed", spool: 1) == .waitingForUser(since: iso(5)), "unread mail does not answer a question")
    // what says nothing of the dialog leaves it to the screen
    #expect(state("dialog open", screen: yesNoQuestion) == .permission(since: iso(5)))
    #expect(state(nil, screen: yesNoQuestion) == .permission(since: iso(5)))
    #expect(state("dialog open", spool: 1) == .idle(since: iso(5)))
}

@Test func aQuestionAskedAfterDoneShowsBeforeIt() {
    let done = StateFile(state: "done", reason: nil, updatedAt: iso(100))
    func state(_ fields: [String: Any]) -> WorkerDisplayState { displayState(dev(read([paneFile(at: 210, fields)], state: done))) }
    #expect(state(["status": "waiting", "waitingFor": "input needed"]) == .waitingForUser(since: iso(210)))
    #expect(state(["status": "idle"]) == .done(since: iso(100)))
}

@Test func aSessionOutsideTmuxSaysItsPermissionPrompt() {
    let b = read([file(980, at: 5, ["status": "waiting", "waitingFor": "permission prompt"])])
    #expect(b.loose.map(displayState) == [.permission(since: iso(5))])
}

// MARK: a background command

@Test func aBackgroundCommandLeftRunningIsSaidAndTheTurnIsStillMine() {
    let b = read([paneFile(at: 5, ["status": "shell"])])
    #expect(displayState(dev(b)) == .waitingForUser(since: iso(5), backgroundCommand: true))
    #expect(dev(b).myTurn, "the notification's rule stays")
    #expect(displayState(dev(read([paneFile(at: 5, ["status": "idle"])]))) == .waitingForUser(since: iso(5)))
}

// MARK: what the worker wrote

@Test func aWorkersOwnFailureShowsUntilALaterTurnBegins() {
    let blocked = StateFile(state: "blocked", reason: "no VPN", updatedAt: iso(100))
    func shown(_ status: String, since: Double, promptedAt: Double?, _ state: StateFile = blocked) -> StateFile? {
        let fields: [String: Any] = ["status": status].merging(promptedAt.map { ["promptedAt": t0 + $0 * 1000] } ?? [:]) { $1 }
        return reportedTrouble(dev(read([paneFile(at: since, fields)], state: state)))
    }
    #expect(shown("busy", since: 50, promptedAt: 50) == blocked, "written in this turn")
    #expect(shown("idle", since: 110, promptedAt: 50) == blocked, "the turn that wrote it ended")
    #expect(shown("busy", since: 200, promptedAt: 200) == nil)
    #expect(shown("idle", since: 210, promptedAt: 200) == nil, "a later turn began and ended")
    #expect(shown("busy", since: 200, promptedAt: nil) == nil, "a busy session without a prompt time began at its since")
    let failed = StateFile(state: "failed", reason: nil, updatedAt: iso(100))
    #expect(shown("idle", since: 110, promptedAt: 50, failed) == failed)
    for state in ["idle", "working", "done"] {
        #expect(shown("idle", since: 110, promptedAt: 50, StateFile(state: state, reason: "x", updatedAt: iso(100))) == nil, "\(state)")
    }
}

/// One read after another of a worker whose status.json holds `state`: Claude Code's status, its `since`, its prompt's time.
private func trouble(_ state: StateFile, _ reads: (status: String, since: Double, promptedAt: Double)...) -> [Bool] {
    var last: Board?
    return reads.map { r in
        var fields: [String: Any] = ["status": r.status, "promptedAt": t0 + r.promptedAt * 1000]
        if r.status == "waiting" { fields["waitingFor"] = "permission prompt" }
        last = read([paneFile(at: r.since, fields)], state: state, after: last)
        return reportedTrouble(dev(last!)) != nil
    }
}

private let blockedAt100 = StateFile(state: "blocked", reason: "no VPN", updatedAt: iso(100))

@Test func aFailureALaterTurnPassedStaysAwayOnceThatTurnEnds() {
    #expect(trouble(blockedAt100, ("busy", 50, 50), ("idle", 110, 50), ("busy", 200, 50), ("idle", 210, 50)) == [true, true, false, false],
            "the end of a background command starts a turn without a prompt")
    #expect(trouble(blockedAt100, ("idle", 110, 50), ("idle", 210, 200)) == [true, false], "a whole turn between two reads")
}

@Test func theTurnThatWroteTheFailureKeepsIt() {
    #expect(trouble(blockedAt100, ("busy", 50, 50), ("busy", 50, 110), ("idle", 130, 110)) == [true, true, true], "a prompt typed while it works")
    #expect(trouble(blockedAt100, ("busy", 50, 50), ("waiting", 110, 50), ("busy", 120, 50), ("idle", 130, 50)) == [true, true, true, true],
            "a permission given")
}

@Test func aCodexWorkersFailureGoesWithItsNextTurn() {
    let rows = [shell, PsRow(pid: cliPid, ppid: shellPid, args: "codex")]
    func shown(_ events: (type: String, at: Double)...) -> Bool {
        let tail = events.map { #"{"timestamp":"\#(iso($0.at))","type":"event_msg","payload":{"type":"\#($0.type)"}}"# }.joined(separator: "\n")
        let r = classifyRollout(tail)
        let codex = CodexRecord(pid: cliPid, ppid: shellPid, cwd: "/w", startedAt: nil, transcript: nil, threadId: nil, status: r.status,
                                since: r.since, turnStartedAt: r.turnStartedAt, title: "", termProgram: nil)
        return reportedTrouble(dev(read([], codex: [codex], rows: rows, state: blockedAt100))) != nil
    }
    #expect(shown(("task_started", 50), ("task_complete", 110)))
    #expect(!shown(("task_started", 50), ("task_complete", 110), ("task_started", 200), ("task_complete", 210)))
}

/// The worker of a team on disk whose status.json holds `status`, written at `writtenAt`.
private func devOnDisk(_ status: String, writtenAt: Double = 100, _ claude: ClaudeRecord) throws -> Worker {
    let base = try myTeamBase()
    defer { try? FileManager.default.removeItem(atPath: base) }
    let path = "\(try writeTeam(base, "demo", session: teamSession + ":0", workers: ["dev"]))/workers/dev/status.json"
    try write(path, status)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: t0 / 1000 + writtenAt)], ofItemAtPath: path)
    return dev(read([claude], teams: try loadTeams(base: base, panes: [devPane])))
}

@Test func whatMyTeamsHookWroteIsNotTheWorkersWord() throws {
    let asking = paneFile(at: 100, ["status": "waiting", "waitingFor": "permission prompt", "promptedAt": t0 + 50_000])
    let fields = #""state":"blocked","reason":"Claude needs your permission to use Bash","updated_at":"\#(iso(100))""#
    #expect(reportedTrouble(try devOnDisk("{\(fields),\"by\":\"hook\"}", asking)) == nil)
    #expect(reportedTrouble(try devOnDisk("{\(fields)}", asking))?.reason == "Claude needs your permission to use Bash")
}

@Test func aTurnThatEndedOnAnErrorShowsUntilTheNextOne() throws {
    let error = #""state":"blocked","reason":"API Error: 529","updated_at":"\#(iso(100))","turn_error":true"#
    func shown(_ status: String, _ claude: String, since: Double, prompted: Double) throws -> StateFile? {
        reportedTrouble(try devOnDisk(status, paneFile(at: since, ["status": claude, "promptedAt": t0 + prompted * 1000])))
    }
    let ended = try shown("{\(error),\"by\":\"hook\"}", "idle", since: 101, prompted: 50)
    #expect(ended?.turnError == true && ended?.reason == "API Error: 529")
    #expect(try shown("{\(error),\"by\":\"hook\"}", "busy", since: 200, prompted: 200) == nil, "a new turn")
    #expect(try shown("{\(error),\"by\":\"hook\"}", "idle", since: 210, prompted: 200) == nil, "a new turn, over")
    #expect(try shown("{\(error)}", "idle", since: 101, prompted: 50)?.turnError == false, "the worker's own word")
}

@Test func aFailureWithoutATimeIsAsOldAsItsFile() throws {
    func shown(_ status: String, prompted: Double) throws -> Bool {
        reportedTrouble(try devOnDisk(status, paneFile(at: 300, ["status": "idle", "promptedAt": t0 + prompted * 1000]))) != nil
    }
    for status in [#"{"state":"blocked","reason":"no VPN"}"#, #"{"state":"blocked","reason":"no VPN","updated_at":"just now"}"#] {
        #expect(try shown(status, prompted: 50), "\(status)")
        #expect(try !shown(status, prompted: 200), "\(status)")
    }
}
