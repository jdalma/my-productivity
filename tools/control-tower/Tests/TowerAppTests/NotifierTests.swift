import Testing
import TowerCore
@testable import TowerApp

private func session(_ handle: String, myTurn: Bool) -> Session {
    Session(
        handle: handle, agent: .claude, pid: 1, cwd: "/x", startedAt: nil, status: myTurn ? .wait : .busy,
        myTurn: myTurn, since: nil, permissionPrompt: false, title: "", tmux: nil, transcript: nil,
        lastUser: "", lastAssistant: "", termProgram: nil)
}

private func board(_ sessions: Session...) -> Board {
    Board(at: "", teams: [], loose: sessions)
}

@Test func firstSnapshotNeverNotifies() {
    #expect(newlyMyTurn(prev: nil, next: board(session("a", myTurn: true))).isEmpty)
}

@Test func falseToTrueNotifiesOnce() {
    let before = board(session("a", myTurn: false), session("b", myTurn: true))
    let after = board(session("a", myTurn: true), session("b", myTurn: true))
    #expect(newlyMyTurn(prev: before, next: after).map(\.handle) == ["a"])
    #expect(newlyMyTurn(prev: after, next: after).isEmpty)
}

@Test func newSessionAlreadyWaitingDoesNotNotify() {
    #expect(newlyMyTurn(prev: board(), next: board(session("a", myTurn: true))).isEmpty)
}

@Test func teamWorkersCount() {
    let w = { (t: Bool) in
        Worker(session: session("pane:s:%1", myTurn: t), workerName: "w", role: nil, description: "", paneId: "%1",
               alive: true, spool: 0, inbox: 0, sentPending: 0, oldestPendingAt: nil, stateFile: nil)
    }
    let team = { (t: Bool) in Board(at: "", teams: [Team(name: "t", sessionName: "s", startedAt: nil, attached: true, workers: [w(t)])], loose: []) }
    #expect(newlyMyTurn(prev: team(false), next: team(true)).map(\.handle) == ["pane:s:%1"])
}

/// T164 U35: a failure posted with no board window to show it comes back, title and reason, when it is clicked.
@Test func aFailureNotificationClickedBringsTheFailureBack() {
    let f = Failure(title: "“shop” 팀을 띄우지 못함", reason: "error: no such folder /w\n터미널에서 …")
    #expect(notificationClick(failureInfo(f)) == .failure(f))
    #expect(notificationClick(["handle": "pane:s:%1"]) == .session("pane:s:%1"))
    #expect(notificationClick(["team": "t", "decision": "D#3"]) == .decision(team: "t", id: "D#3"))
    #expect(notificationClick([:]) == nil)
}

@Test func aBotsNotificationSaysWhatCameAndOpensIt() {
    func said(_ notice: BotNotice, title: String? = nil) -> [String] {
        let n = botNotification("아침 보고", notice, reportTitle: title)
        return [n.title, n.body]
    }
    #expect(said(.report("r.md"), title: "PR 3건") == ["아침 보고 · 보고서", "PR 3건"])
    #expect(said(.failed("시간 초과")) == ["아침 보고 · 실행 실패", "시간 초과"])
    #expect(said(.stopped("시간 초과")) == ["아침 보고 · 정기 실행 멈춤", "5번 이어서 실패했습니다. 시간 초과"])
    #expect(notificationClick(botInfo("a", .report("r.md"))) == .bot("a", .report(name: "r.md")))
    #expect(notificationClick(botInfo("a", .failed("시간 초과"))) == .bot("a", .failure(reason: "시간 초과")))
    #expect(notificationClick(botInfo("a", .stopped("시간 초과"))) == .bot("a", .failure(reason: "시간 초과")))
}
