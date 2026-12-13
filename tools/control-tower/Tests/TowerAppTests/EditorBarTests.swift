import Foundation
import Testing
import TowerCore
@testable import TowerApp

// A worker's screen has no head: its window's subtitle and the editor's own bar carry what the head did.

private func board(cache: CacheSnapshot?) -> Board {
    var s = Session(handle: "pane:my-team-t:%1", agent: .claude, pid: 1, cwd: "/w", startedAt: nil, status: .wait,
                    myTurn: false, since: nil, permissionPrompt: false, title: "", tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1"),
                    transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
    s.cache = cache
    let w = Worker(session: s, workerName: "a", role: "worker", description: "", paneId: "%1",
                   alive: true, spool: 0, inbox: 0, sentPending: 0, oldestPendingAt: nil, stateFile: nil)
    return Board(at: "2026-12-10T00:00:00.000Z",
                 teams: [Team(name: "t", sessionName: "my-team-t", startedAt: nil, attached: true, workers: [w])], loose: [])
}

private func subtitle(_ cache: CacheSnapshot?, now: Double) throws -> String {
    let m = sidebarModel(board: board(cache: cache), history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me")
    let row = try #require(m.liveRows.first)
    return screenTitle(Screen(row.id), model: m, history: [], usage: UsageLedger().report(.week), now: now).subtitle
}

@Test func aWorkersSubtitleSaysItsCache() throws {
    let cache = CacheSnapshot(at: 1000, lifetime: 300, tokens: 41_000)
    #expect(try subtitle(cache, now: 1000 + 130).hasSuffix(" · 캐시 3분 남음 (추정)"))
    #expect(try subtitle(cache, now: 1000 + 400).hasSuffix(" · 캐시 만료됨 · 다시 쓰기 약 4.1만 토큰 (추정)"))
    #expect(try !subtitle(nil, now: 1000).contains("캐시"))
}

/// A screen with a head shows the cache there (`CacheStateBadge`): its subtitle does not say it again.
@Test func aSessionWithAHeadLeavesTheCacheOutOfItsSubtitle() throws {
    var s = Session(handle: "pane:solo:%8", agent: .claude, pid: 1, cwd: "/w", startedAt: nil, status: .wait, myTurn: false,
                    since: nil, permissionPrompt: false, title: "", tmux: TmuxRef(session: "solo", window: "@2", pane: "%8"),
                    transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
    s.cache = CacheSnapshot(at: 1000, lifetime: 300, tokens: 41_000)
    let m = sidebarModel(board: Board(at: "2026-12-10T00:00:00.000Z", teams: [], loose: [s]), history: [], query: "",
                         filter: .claude, historyLimit: 0, home: "/Users/me")
    let row = try #require(m.liveRows.first)
    #expect(!screenTitle(Screen(row.id), model: m, history: [], usage: UsageLedger().report(.week), now: 1100).subtitle.contains("캐시"))
}

@Test func aSaveThatFailsOrIsRefusedIsAProblemToShow() {
    #expect(saveProblem(.failed(message: "disk full")) == "저장 실패: disk full")
    #expect(saveProblem(.refused(.readOnly))?.hasPrefix("저장 안 함: ") == true)
    #expect(saveProblem(.written(hash: "h")) == nil)
    #expect(saveProblem(.conflict(diskHash: "h")) == nil, "a conflict has its own banner")
}

@MainActor @Test func aTabSaysItsMarksInWords() {
    var b = EditorBuffers()
    b.open("/w/a.swift", hash: "h1", readOnly: false)
    #expect(IdeTabs.spoken(b.files["/w/a.swift"], written: false) == "")
    _ = b.setDirty("/w/a.swift", true)
    _ = b.diskChanged("/w/a.swift", hash: "h2")
    #expect(IdeTabs.spoken(b.files["/w/a.swift"], written: true) == "저장하지 않은 편집, 디스크의 파일이 바뀜, 워커가 최근에 고침")
    _ = b.diskChanged("/w/a.swift", hash: nil)
    #expect(IdeTabs.spoken(b.files["/w/a.swift"], written: false).hasSuffix("디스크에서 삭제됨"))
}

@Test func theEditorButtonSaysItHoldsUnsavedEdits() {
    #expect(unsavedEditsText(0) == nil)
    #expect(unsavedEditsText(2) == "저장하지 않은 편집 2개")
}
