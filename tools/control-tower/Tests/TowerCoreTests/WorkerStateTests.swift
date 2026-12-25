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

private func read(_ claude: [ClaudeRecord], rows: [PsRow] = [shell, cli], screen: String = "❯ ", spool: Int = 0,
                  state: StateFile? = nil, after previous: Board? = nil) -> Board {
    var d = CollectDeps.stub
    d.listPanes = {
        [Pane(session: teamSession, window: "@1", pane: "%1", pid: shellPid, dead: false, windowIndex: nil, layout: nil,
              workerName: "dev", title: "", cwd: "/w")]
    }
    d.loadTeams = { _ in
        [RawTeam(teamName: "demo", session: teamSession + ":0", startedAt: nil, teamAlive: true, workers: [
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
