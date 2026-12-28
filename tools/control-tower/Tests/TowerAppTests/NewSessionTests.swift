import AppKit
import Foundation
import SwiftUI
import Testing
@testable import TowerApp
import TowerCore
import TowerTestSupport

private let t0 = Date(timeIntervalSince1970: 1_000)
private let asked = NewSession(folder: "/w/shop", purpose: "느린 검색을 고친다")

@Test func aSessionsTeamIsNamedAfterItsFolderAsMyTeamNamesIt() {
    func name(_ folder: String, taken: Set<String> = []) -> String { soloTeamName(folder: folder, stateBase: "/none") { taken.contains($0) } }
    #expect(name("/w/My Repo.v2") == "solo-my-repo-v2")
    #expect(name("/w/__api__") == "solo-api")
    #expect(name("/w/작업") == "solo", "my-team asks for a name here: the folder's has no letter or digit it takes")
    #expect(name("/w/\(String(repeating: "a", count: 44))-bcd") == "solo-" + String(repeating: "a", count: 44))
}

@Test func aSecondSessionInAFolderGetsTheNextFreeNumber() {
    func name(_ folder: String, taken: Set<String>) -> String { soloTeamName(folder: folder, stateBase: "/none") { taken.contains($0) } }
    #expect(name("/w/search", taken: ["solo-search"]) == "solo-search-2")
    #expect(name("/w/search", taken: ["solo-search", "solo-search-2"]) == "solo-search-3")
    #expect(name("/w/작업", taken: ["solo"]) == "solo-2")
    let long = "solo-" + String(repeating: "a", count: 45)
    let second = name("/w/" + String(repeating: "a", count: 60), taken: [long])
    #expect(second == String(long.prefix(48)) + "-2", "my-team refuses a name over 50 characters")
}

@Test func aSessionInAFolderWithAStoppedOneGetsTheNextNumber() throws {
    let base = try stateBase(["solo-shop": [:], "solo-shop-2": [:]])
    defer { try? FileManager.default.removeItem(atPath: base) }
    #expect(soloTeamName(folder: "/w/shop", stateBase: base) { _ in false } == "solo-shop-3", "my-team would move the stopped one's state aside")
    #expect(soloTeamName(folder: "/w/lab", stateBase: base) { _ in false } == "solo-lab")
}

private func stateBase(_ manifestsByFolder: [String: [String: Any]]) throws -> String {
    let base = NSTemporaryDirectory() + "state-\(UUID().uuidString)"
    for (name, manifest) in manifestsByFolder {
        try FileManager.default.createDirectory(atPath: "\(base)/\(name)", withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: manifest).write(to: URL(fileURLWithPath: "\(base)/\(name)/manifest.json"))
    }
    return base
}

private func manifest(_ team: String, solo: Bool = true, folder: String = "/tmp", started: String, purpose: String? = nil, args: [String] = []) -> [String: Any] {
    let worker: [String: Any] = ["cwd": folder, "launch_args": args, "agent_type": "claude", "role": NSNull()]
    var m: [String: Any] = ["team_name": team, "solo": solo, "started_at": started,
                            "workers": [worker.merging(["name": "reviewer", "cwd": "/w/other"]) { $1 }, worker.merging(["name": "dev"]) { $1 }]]
    m["purpose"] = purpose
    return m
}

@Test func theStoppedSessionsAreTheSoloTeamsThatDoNotRunNewestFirst() throws {
    let base = try stateBase([
        "solo-old": manifest("solo-old", started: "2026-12-01T09:00:00.000Z"),
        "solo-new": manifest("solo-new", folder: "/w/gone-\(UUID().uuidString)", started: "2026-12-27T09:00:00.000Z"),
        "solo-mid": manifest("solo-mid", started: "2026-12-20T09:00:00.000Z", purpose: "느린 검색\n고치기", args: ["--model", "opus"]),
        "solo-up": manifest("solo-up", started: "2026-12-28T09:00:00.000Z"),
        "shop": manifest("shop", solo: false, started: "2026-12-28T09:00:00.000Z"),
        "solo-old.1790000000000.bak": manifest("solo-old", started: "2026-12-28T09:00:00.000Z"),
        "solo-broken": ["team_name": "solo-broken", "solo": true],
    ])
    defer { try? FileManager.default.removeItem(atPath: base) }
    let stopped = stoppedSessions(running: ["solo-up"], stateBase: base)
    #expect(stopped.map(\.team) == ["solo-new", "solo-mid", "solo-old"])
    #expect(stopped.map(\.folderGone) == [true, false, false])
    #expect(stopped[1] == StoppedSession(team: "solo-mid", folder: "/tmp", purpose: "느린 검색\n고치기", launchArgs: ["--model", "opus"],
                                         startedAt: "2026-12-20T09:00:00.000Z", folderGone: false))
    #expect(stoppedSessions(running: [], stateBase: base + "/none").isEmpty)
}

@Test func aStoppedSessionGoesOnWithItsNamePurposeAndFirstArguments() {
    let s = StoppedSession(team: "solo-shop-2", folder: "/w/shop", purpose: "느린 검색을 고친다", launchArgs: ["--model", "opus"], startedAt: "", folderGone: false)
    #expect(reopenArgv(s, myTeam: "/bin/my-team")
        == ["/bin/my-team", "solo", "--name", "solo-shop-2", "--continue", "--purpose", "느린 검색을 고친다", "--detached", "--", "--model", "opus"])
}

@Test func aStoppedSessionsLineSaysWhenItRanAndWhatForOrWhyItCannotOpen() throws {
    let now = Date(timeIntervalSince1970: try #require(parseISO("2026-12-28T09:00:00.000Z")) / 1000)
    func line(_ purpose: String, gone: Bool = false, launching: Bool = false) -> String {
        stoppedSessionSubtitle(StoppedSession(team: "solo-shop", folder: "/w/shop", purpose: purpose, launchArgs: [], startedAt: "2025-12-03T09:00:00.000Z", folderGone: gone),
                               launching: launching, now: now)
    }
    #expect(line("") == "2025-12-03")
    #expect(line("\n느린 검색을 고친다\n먼저 원인을 찾는다") == "2025-12-03 · 느린 검색을 고친다")
    #expect(line(String(repeating: "가", count: 60)) == "2025-12-03 · " + String(repeating: "가", count: 40) + "…")
    #expect(line("느린 검색", launching: true) == "띄우는 중 · 느린 검색")
    #expect(line("느린 검색", gone: true) == "폴더가 없어 다시 열 수 없음 · 2025-12-03 · 느린 검색")
}

@Test func theSessionsCommandHasItsPurposeOnlyWhenOneWasWritten() {
    #expect(soloArgv(team: "solo-shop", purpose: "두 줄\n\"목적\" `x`", myTeam: "/bin/my-team")
        == ["/bin/my-team", "solo", "--name", "solo-shop", "--purpose", "두 줄\n\"목적\" `x`", "--detached", "--", "--dangerously-skip-permissions"])
    for blank in ["", " \n "] {
        #expect(soloArgv(team: "solo-shop", purpose: blank, myTeam: "/bin/my-team")
            == ["/bin/my-team", "solo", "--name", "solo-shop", "--detached", "--", "--dangerously-skip-permissions"])
    }
}

@Test func aSessionStartsInItsFolderWithItsPurposeAsWritten() async throws {
    let dir = NSTemporaryDirectory() + "solo-\(UUID().uuidString)"
    let folder = dir + "/내 폴더"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let bin = "\(dir)/my-team"
    try "#!/bin/sh\npwd -P > \"$(dirname \"$0\")/cwd\"\nprintf %s \"$5\" > \"$(dirname \"$0\")/purpose\"\n".write(toFile: bin, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin)
    let purpose = "느린 `검색`\n\"고친다\" $HOME"
    try await FocusRunner.run([soloArgv(team: "solo", purpose: purpose, myTeam: bin)], cwd: folder, dryRun: nil)
    let cwd = try String(contentsOfFile: "\(dir)/cwd", encoding: .utf8).trimmingCharacters(in: .newlines)
    #expect(URL(fileURLWithPath: cwd).resolvingSymlinksInPath() == URL(fileURLWithPath: folder).resolvingSymlinksInPath())
    #expect(try Array(Data(contentsOf: URL(fileURLWithPath: "\(dir)/purpose"))) == Array(purpose.utf8))

    do {
        try await FocusRunner.run([soloArgv(team: "solo", purpose: "", myTeam: bin)], cwd: dir + "/gone", dryRun: nil)
        Issue.record("a folder that is gone starts nothing")
    } catch {
        #expect(sessionFailure(NewSession(folder: dir + "/gone"), kept: true, error: error).reason.contains("폴더 없음: \(dir)/gone"))
    }
}

/// claude asks whether to trust a folder it has not seen while `my-team solo` still runs: the user answers in the
/// session's terminal, so its screen does not wait for the start to return.
@Test func aSessionsScreenOpensAsSoonAsTheBoardSeesItRun() {
    var launches = TeamLaunches()
    _ = launches.begin("solo-shop", at: t0, picks: 3, session: asked)
    _ = launches.begin("shop", at: t0, picks: 3)
    #expect(launches.sessionsToShow(running: [], picks: 3).isEmpty)
    #expect(launches.sessionsToShow(running: ["solo-shop", "shop"], picks: 4).isEmpty, "the user went to another screen")
    #expect(launches.sessionsToShow(running: ["solo-shop", "shop"], picks: 3) == ["solo-shop"], "a team's opens when its start returns")
    _ = launches.settle(running: ["solo-shop"], now: t0.addingTimeInterval(5))
    #expect(launches.sessionsToShow(running: ["solo-shop"], picks: 3).isEmpty, "once")
}

@Test func aSessionWhoseStartReturnedFirstStillOpensAndIsReportedWhenItNeverShows() {
    var launches = TeamLaunches()
    _ = launches.begin("solo-shop", at: t0, picks: 0, session: asked)
    _ = launches.ran("solo-shop", config: asked.folder, at: t0.addingTimeInterval(10), picks: 0)
    #expect(launches.sessionsToShow(running: ["solo-shop"], picks: 0) == ["solo-shop"])
    let late = launches.settle(running: [], now: t0.addingTimeInterval(10 + TeamLaunches.wait))
    #expect(late.map(\.session) == [asked])
}

@Test func aFailedStartGivesThePurposeBackUnlessAnotherWasWritten() {
    var fields = NewSession(folder: "/w/lab")
    #expect(fields.takeBack(asked) && fields == asked)
    var other = NewSession(folder: "/w/lab", purpose: "다른 일")
    #expect(!other.takeBack(asked) && other == NewSession(folder: "/w/lab", purpose: "다른 일"))
    var chosen = NewSession(folder: "/w/lab")
    #expect(!chosen.takeBack(NewSession(folder: "/w/gone")) && chosen.folder == "/w/lab", "a 지난 세션 that failed leaves the folder chosen for a new one")
}

@Test func aFailedStartSaysWhyAndWhereThePurposeIs() {
    let error = CommandError(argv: ["my-team"], output: "first\n[my-team] error: no tmux", status: 1)
    let kept = sessionFailure(asked, kept: true, error: error)
    #expect(kept.title == "“shop” 폴더에서 세션을 열지 못함")
    #expect(kept.reason == "[my-team] error: no tmux\n적은 목적은 실행 메뉴의 ‘새 세션…’에 그대로 있습니다.")
    #expect(sessionFailure(asked, kept: false, error: error).reason == "[my-team] error: no tmux\n적은 목적: 느린 검색을 고친다")
    #expect(sessionFailure(NewSession(folder: "/w/shop"), kept: true, error: error).reason == "[my-team] error: no tmux")
}

@Test func recentFoldersAreTheHistorysNewestFirstWithoutWorktreesAndMissingOnes() {
    func session(_ folder: String) -> HistorySession {
        HistorySession(id: folder, agent: .claude, title: "", workspace: folder, branch: nil, createdAt: nil, updatedAt: "",
                       lastPrompt: nil, transcriptPath: folder, live: false, resumeCommand: [])
    }
    let history = ["/w/b", "/w/a/.worktrees/dev", "/w/a", "/w/b", "/w/gone", "/w/a/.claude/worktrees/x", "", "/w/c"].map(session)
    #expect(recentFolders(history, isGone: { $0 == "/w/gone" }) == ["/w/b", "/w/a", "/w/c"])
    #expect(recentFolders(history, limit: 2, isGone: { _ in false }) == ["/w/b", "/w/a"])
}

/// A worker's row has no pid until the board finds its process, and one that asks whether to trust its folder has
/// none for as long as it asks: the screen opened meanwhile goes on as the row with the pid.
@Test func aScreenOpenedBeforeItsProcessWasKnownFollowsItsRow() throws {
    func board(pid: Int, handle: String = "pane:s:%2") -> Board {
        let s = Session(handle: handle, agent: .claude, pid: pid, cwd: "/w", startedAt: nil, status: .wait, myTurn: false,
                        since: nil, permissionPrompt: false, title: "", tmux: nil, transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
        let w = Worker(session: s, workerName: "dev", role: "orchestrator", description: "", paneId: "%2", alive: true, spool: 0,
                       inbox: 0, sentPending: 0, oldestPendingAt: nil, stateFile: nil)
        return Board(at: "", teams: [Team(name: "solo-shop", sessionName: "s", startedAt: nil, attached: false, workers: [w])], loose: [])
    }
    let before = RowID.live("pane:s:%2#0"), after = RowID.live("pane:s:%2#71")
    #expect(knownRow(of: before, in: board(pid: 71)) == after)
    #expect(knownRow(of: before, in: board(pid: 0)) == nil)
    #expect(knownRow(of: before, in: board(pid: 71, handle: "pane:s:%20")) == nil)
    #expect(knownRow(of: after, in: board(pid: 72)) == nil, "a process that ended is not followed to the next one")
    #expect(knownRow(of: .team("solo-shop"), in: board(pid: 71)) == nil)

    var nav = ScreenHistory()
    nav.go(Screen(before))
    nav.go(Screen(.team("t")))
    nav.back()
    nav.rename(before, to: after)
    #expect(nav.current == Screen(after) && nav.canGoForward && nav.canGoBack)
}

@MainActor @Test func theSheetOpensTheSessionWithThePurposeAsItStandsInTheField() async throws {
    @MainActor final class Model { var session = NewSession(); var opened: [NewSession] = [] }
    let model = Model()
    let sheet = OffscreenWindow(NewSessionSheet(session: Binding { model.session } set: { model.session = $0 },
                                                recent: ["/w/shop", "/w/lab"], open: { model.opened.append(model.session) }), height: 400)
    defer { sheet.close() }
    #expect(try await sheet.until { sheet.shows("열기") })
    #expect(try await sheet.until { model.session.folder == "/w/shop" })

    func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
    let field = try #require(sheet.window.contentView.map(views)?.compactMap { $0 as? NSTextField }.first { $0.isEditable })
    #expect(sheet.window.makeFirstResponder(field))
    let editor = try #require(field.currentEditor() as? NSTextView)
    let nowhere = NSRange(location: NSNotFound, length: 0)
    editor.insertText("느린 검색\n고치", replacementRange: nowhere)
    editor.setMarkedText(NSAttributedString(string: "기"), selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)

    let open = try #require(sheet.nodes.first { sheet.says($0, "열기") && sheet.get($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue })
    _ = open.perform(NSSelectorFromString("accessibilityPerformPress"))
    #expect(try await sheet.until { !model.opened.isEmpty })
    #expect(model.opened == [NewSession(folder: "/w/shop", purpose: "느린 검색\n고치기")])
}
