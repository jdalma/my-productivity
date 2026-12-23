import Testing
@testable import TowerApp
@testable import TowerCore

private let target = AttachTarget(session: "claude-x", window: "@4", pane: "%7", othersAttached: false)

@Test func aRowBeingResumedIsNotResumedAgain() {
    var r = SessionResumes()
    let begun1 = r.begin("/t")
    #expect(begun1)
    let begun2 = r.begin("/t")
    #expect(!begun2, "the second click of a double click on ▶")
    #expect(r.targets.isEmpty)
    r.made("/t", name: "claude-x")
    #expect(r.names == ["/t": "claude-x"], "kept, and looked for again, while tmux has not told its pane")
    #expect(r.targets.isEmpty)
    r.found("/t", target)
    #expect(r.targets == ["/t": target])
    let begun3 = r.begin("/t")
    #expect(!begun3)
    r.end("/t")
    let begun4 = r.begin("/t")
    #expect(begun4)
}

@Test func aLateAnswerDoesNotBringBackAResumeThatEnded() {
    var r = SessionResumes()
    _ = r.begin("/t")
    r.made("/t", name: "claude-x")
    r.end("/t")
    r.found("/t", target)
    #expect(r.targets.isEmpty)
}

@Test func aResumeGoesToTheRowOfTheSessionInItsPane() {
    func session(_ pane: String) -> Session {
        let tmux = TmuxRef(session: "claude-x", window: "@4", pane: pane)
        return Session(handle: handleOf(tmux, pid: 9), agent: .claude, pid: 9, cwd: "/w", startedAt: nil, status: .wait,
                       myTurn: false, since: nil, permissionPrompt: false, title: "", tmux: tmux, transcript: nil,
                       lastUser: "", lastAssistant: "", termProgram: nil)
    }
    let other = Board(at: "", teams: [], loose: [session("%8")])
    #expect(resumedScreen(target, in: other, home: "") == nil)
    let board = Board(at: "", teams: [], loose: [session("%8"), session("%7")])
    #expect(resumedScreen(target, in: board, home: "") == .live("pane:claude-x:%7#9"))
}
