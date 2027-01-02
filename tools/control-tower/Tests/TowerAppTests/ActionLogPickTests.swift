import Foundation
import Testing
import TowerCore
@testable import TowerApp

// The action log counts what the user did: a screen picked is a line, a screen drawn again is none.

private func row(_ id: String, team: String?) -> LiveRow {
    let session = Session(handle: "pane:t:\(id)", agent: .claude, pid: 1, cwd: "/x", startedAt: nil, status: .wait,
                          myTurn: true, since: nil, permissionPrompt: false, title: "", tmux: nil, transcript: nil,
                          lastUser: "", lastAssistant: "", termProgram: nil)
    return LiveRow(id: .live(id), session: session, worker: nil, teamName: team, title: id, folder: id, path: "",
                   badge: .working, matched: nil)
}

@Test func aPickedScreenIsOneEventAndTheScreenAlreadyShownIsNone() {
    let rows = [row("w", team: "t"), row("solo", team: nil)]
    #expect(pickEvent(from: Screen(.dashboard), to: Screen(.live("w")), liveRows: rows) == .workerOpened)
    #expect(pickEvent(from: Screen(.live("w")), to: Screen(.live("solo")), liveRows: rows) == .sessionOpened)
    #expect(pickEvent(from: Screen(.live("solo")), to: Screen(.history("/h.jsonl")), liveRows: rows) == .historyOpened)
    #expect(pickEvent(from: Screen(.history("/h.jsonl")), to: Screen(.dashboard), liveRows: rows) == .dashboardOpened)
    #expect(pickEvent(from: Screen(.dashboard), to: Screen(.bot("b")), liveRows: rows) == .botOpened)

    #expect(pickEvent(from: Screen(.dashboard), to: Screen(.team("t")), liveRows: rows) == .workerOpened)
    #expect(pickEvent(from: Screen(.team("t")), to: Screen(.team("t")), liveRows: rows) == nil)

    #expect(pickEvent(from: Screen(.dashboard), to: Screen(.dashboard), liveRows: rows) == nil)
    #expect(pickEvent(from: Screen(.live("w")), to: Screen(.live("w")), liveRows: rows) == nil)
}

@MainActor @Test func theEditorShowingAWorktreeIsNoEventAndASearchOpenedIsOne() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "ide-log-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir + "/a", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: dir + "/b", withIntermediateDirectories: true)
    try "<html></html>".write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
    var events: [ActionEvent] = []
    let state = IdeState(page: URL(fileURLWithPath: dir)) { events.append($0) }
    state.show(root: dir + "/a")
    state.show(root: dir + "/b")
    state.show(root: dir + "/a")
    #expect(events.isEmpty)

    state.search(.files)
    state.search(.files)
    #expect(events == [.searchFilesOpened])
    state.close()
}
