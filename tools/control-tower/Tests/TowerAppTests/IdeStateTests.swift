import AppKit
import SwiftUI
import Testing
@testable import TowerCore
@testable import TowerApp
import TowerTestSupport

// The board's IDE area marks the files a worker wrote lately (G4 I14 W3, T35): not the app's own saves.
// A task board link in the board window's editor (G4 I12, D#17): opened read-only at its line once the window shows
// the worker's worktree, never unlocked, with the task's open findings marked.

private func folder() throws -> String {
    let url = FileManager.default.temporaryDirectory.appending(path: "ide-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // /var is a link to /private/var: the editor names files by their real path
    return String(cString: realpath(url.path, nil))
}

/// A stand-in for the built editor page: the page never says ready, so commands wait, as they do while Monaco loads.
private func page(_ html: String = "<html></html>") throws -> URL {
    let dir = try folder()
    try html.write(toFile: dir + "/index.html", atomically: true, encoding: .utf8)
    return URL(fileURLWithPath: dir)
}

/// Polls until `done`, for up to `testPatience`: early in the whole run over a thousand tests share the main actor
/// and the threads, and work that takes a second alone took 20 s there. The bound only matters when the test fails.
@MainActor
private func until(_ done: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(testPatience)
    while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
}

/// W3: a file written in the worktree by something other than the app is marked as the worker's.
@MainActor @Test func aFileWrittenFromOutsideIsMarkedAsTheWorkers() async throws {
    let work = try folder()
    try "x\n".write(toFile: work + "/a.swift", atomically: true, encoding: .utf8)
    let state = IdeState(page: try page())
    state.show(root: work)
    state.worker = "analyst"
    try await Task.sleep(for: .milliseconds(300))  // the watch starts
    try "y\n".write(toFile: work + "/a.swift", atomically: true, encoding: .utf8)
    try await until { state.session?.writes.last[work + "/a.swift"] != nil }
    #expect(state.session?.writtenWarning(work + "/a.swift")?.hasPrefix("analyst가 ") == true)
    state.areaGone()
}

/// R36 L1: the app's own save of an unlocked file is not marked; a worker's write of another file in the same batch
/// window is.
@MainActor @Test func theAppsOwnSaveIsNotMarkedAsTheWorkers() async throws {
    let work = try folder()
    try "x\n".write(toFile: work + "/mine.swift", atomically: true, encoding: .utf8)
    try "x\n".write(toFile: work + "/theirs.swift", atomically: true, encoding: .utf8)
    let state = IdeState(page: try page())
    state.show(root: work)
    let files = try #require(state.editor?.files)
    guard case .file(_, let hash) = await files.handle(.readFile(path: work + "/mine.swift")) else { Issue.record("no read"); return }
    _ = await files.setReadOnly(work + "/mine.swift", false)
    // The setup's writes above are not the app's, and on a loaded machine their events can come after the watch has
    // started (T45: the cause of the R40a failure, which slept 300 ms for them). Events come in order: once a file
    // written now is seen, theirs have come too. The save must then add nothing for mine.swift.
    try "s\n".write(toFile: work + "/sentinel.txt", atomically: true, encoding: .utf8)
    try await until { state.session?.writes.last[work + "/sentinel.txt"] != nil }
    let before = state.session?.writes.last[work + "/mine.swift"]
    let saved = Date()
    guard case .written = await files.handle(.writeFile(path: work + "/mine.swift", text: "saved\n", baseHash: hash)) else {
        Issue.record("not saved"); return
    }
    // a worker's write after the save: once it is seen, so is the save's event
    try "y\n".write(toFile: work + "/theirs.swift", atomically: true, encoding: .utf8)
    try await until { (state.session?.writes.last[work + "/theirs.swift"]).map { $0 >= saved } == true }
    #expect(state.session?.writes.last[work + "/mine.swift"] == before)
    state.areaGone()
}

/// The last markers the page was sent for `path`.
@MainActor private func marked(_ state: IdeState, _ path: String) -> [EditorMarker]? {
    state.editor?.waiting.reversed().lazy.compactMap { c -> [EditorMarker]? in
        if case .setMarkers(path, let m) = c { m } else { nil }
    }.first
}

@MainActor @Test func aLinkWaitsForTheWorkersWorktreeThenOpensReadOnlyAtItsLineWithItsMarkers() async throws {
    let state = IdeState(page: try page())
    let other = try folder(), work = try folder(), file = work + "/area.swift"
    try "a\nb\nc\n".write(toFile: file, atomically: true, encoding: .utf8)
    state.show(root: other)  // the board window shows another worker

    let finding = FindingPlace(id: "R1 M1", severity: "must", summary: "`area.swift:2` rounds", repo: work)
    await state.take(IdeOpenRequest(root: work, target: .file(path: file, line: 2), findings: [finding]))
    #expect(state.shown == nil && state.session?.root == other)  // not in another worktree's editor

    state.show(root: work)  // the board selects the worker's row
    try await until { marked(state, file) != nil }
    #expect(state.shown == file && state.readOnly)
    #expect(state.editor?.waiting.contains(.showFile(path: file, text: "a\nb\nc\n", line: 2)) == true)
    #expect(marked(state, file) == [EditorMarker(line: 2, severity: .error, message: "R1 M1 `area.swift:2` rounds")])

    // never unlocked: it is no buffer of the editor's
    await state.session?.toggleLock()
    #expect(state.readOnly)
}

@MainActor @Test func aLinkOfTheWorktreeShownOpensAtOnceAndACommitsFileIsReadFromGit() async throws {
    let state = IdeState(page: try page())
    let work = try folder()
    state.show(root: work)
    try "x\n".write(toFile: work + "/a.md", atomically: true, encoding: .utf8)
    await state.take(IdeOpenRequest(root: work, target: .file(path: work + "/a.md", line: 1), findings: []))
    #expect(state.shown == work + "/a.md")

    // a commit that is not there: nothing shown in its place
    await state.take(IdeOpenRequest(root: work, target: .commit(repo: work, commit: "abc1234", path: "a.md", line: 1), findings: []))
    #expect(state.status == "열 수 없음")
}

/// R34a L3: a link's file is a document of its own in the page, not the buffer of the same path. What the buffer
/// goes through (unlocked before, the disk changing it, its lock sent again) never reaches what the link shows.
@MainActor @Test func aLinkToAnUnlockedBuffersFileIsADocumentOfItsOwn() async throws {
    let state = IdeState(page: try page())
    let work = try folder(), file = work + "/a.swift"
    try "a\nb\n".write(toFile: file, atomically: true, encoding: .utf8)
    state.show(root: work)
    await state.session?.open(file)
    await state.session?.toggleLock()
    #expect(!state.readOnly)

    await state.take(IdeOpenRequest(root: work, target: .file(path: file, line: 2), findings: []))
    let sent = state.editor?.waiting ?? []
    // shown as its own document; the buffer's file is not opened again over it
    #expect(sent.last(where: { if case .showFile = $0 { true } else { false } }) == .showFile(path: file, text: "a\nb\n", line: 2))
    #expect(sent.filter { if case .openFile(file, _, _, _, _) = $0 { true } else { false } }.count == 1)
    #expect(state.readOnly && state.shown == file)

    // a link's document is no buffer: the lock does nothing to it
    await state.session?.toggleLock()
    #expect(state.readOnly)
}

@MainActor @Test func aDeletedFilesTabShowsItsBufferAgain() async throws {
    let state = IdeState(page: try page())
    let work = try folder(), edited = work + "/a.swift", other = work + "/b.swift"
    for f in [edited, other] { try "x\n".write(toFile: f, atomically: true, encoding: .utf8) }
    state.show(root: work)
    await state.session?.open(edited)
    state.editor?.onDirty?(edited, true)
    await state.session?.open(other)
    try FileManager.default.removeItem(atPath: edited)

    await state.session?.open(edited)
    #expect(state.shown == edited && state.status == "")
    #expect(state.editor?.waiting.last { if case .setMarkers = $0 { false } else { true } } == .showBuffer(path: edited))
    try await until { state.banner == .deleted(path: edited, dirty: true) }
    #expect(state.banner == .deleted(path: edited, dirty: true))

    await state.session?.open(work + "/never.swift")
    #expect(state.shown == edited && state.status == "열 수 없음")
    state.areaGone()
}

@MainActor @Test func aFileRenamedOntoADeletedOpenOneLeavesOneTabWithItsEdit() async throws {
    let state = IdeState(page: try page())
    let work = try folder(), a = work + "/a.txt", b = work + "/b.txt"
    for f in [a, b] { try "x\n".write(toFile: f, atomically: true, encoding: .utf8) }
    state.show(root: work)
    let session = try #require(state.session)
    await session.open(b)
    await session.open(a)
    state.editor?.onDirty?(a, true)
    try FileManager.default.removeItem(atPath: b)
    await session.toggleFileOps()

    await session.run(.rename(a, to: "b.txt"))
    #expect(state.status == "이름을 바꿈")
    #expect(session.buffers.tabs == [b] && session.buffers.unsaved == [b] && state.shown == b)
    #expect(state.editor?.waiting.contains(.renameFile(from: a, to: b)) == true)
    state.areaGone()
}

@MainActor @Test func aRenameThatWouldDropAnUnsavedEditIsRefused() async throws {
    let state = IdeState(page: try page())
    let work = try folder(), a = work + "/a.txt", b = work + "/b.txt", closed = work + "/closed.txt"
    for f in [a, b, closed] { try (f + "\n").write(toFile: f, atomically: true, encoding: .utf8) }
    state.show(root: work)
    let session = try #require(state.session)
    await session.open(a)
    await session.open(b)
    state.editor?.onDirty?(b, true)
    try FileManager.default.removeItem(atPath: b)
    await session.toggleFileOps()

    await session.run(.rename(a, to: "b.txt"))
    #expect(state.status == "하지 않음: 같은 이름의 지워진 파일에 저장하지 않은 편집이 있음")
    #expect(session.buffers.tabs == [a, b] && session.buffers.unsaved == [b])
    #expect(FileManager.default.fileExists(atPath: a) && !FileManager.default.fileExists(atPath: b))

    await session.run(.rename(closed, to: "b.txt"))
    #expect(state.status == "이름을 바꿈")
    try await until { state.banner == .changed(path: b) }
    #expect(state.banner == .changed(path: b) && session.buffers.unsaved == [b], "a file that is not open takes no buffer's place")
    state.areaGone()
}

/// The page locks a file it hears is deleted, so one that comes back needs its lock sent again.
@MainActor @Test func anUnlockedFileThatComesBackIsUnlockedInThePageToo() async throws {
    let state = IdeState(page: try page())
    let work = try folder(), file = work + "/a.swift"
    try "x\n".write(toFile: file, atomically: true, encoding: .utf8)
    state.show(root: work)
    await state.session?.open(file)
    await state.session?.toggleLock()
    state.editor?.onDirty?(file, true)
    try FileManager.default.removeItem(atPath: file)
    try await until { state.editor?.waiting.last == .fileDeleted(path: file) }
    try "other\n".write(toFile: file, atomically: true, encoding: .utf8)
    try await until { state.banner == .changed(path: file) }
    try await until { state.editor?.waiting.last == .setReadOnly(path: file, readOnly: false) }
    #expect(state.editor?.waiting.last == .setReadOnly(path: file, readOnly: false))
    #expect(!state.readOnly)
    state.areaGone()
}

@MainActor @Test func aLinksFileShowsNoWarningOfTheBufferBehindIt() async throws {
    let state = IdeState(page: try page())
    let work = try folder(), edited = work + "/a.swift", linked = work + "/b.swift"
    for f in [edited, linked] { try "x\n".write(toFile: f, atomically: true, encoding: .utf8) }
    state.show(root: work)
    await state.session?.open(edited)
    #expect(!state.showsTabs, "one file, no tabs")
    state.editor?.onDirty?(edited, true)
    try "other\n".write(toFile: edited, atomically: true, encoding: .utf8)
    state.editor?.onWrite?(edited, .conflict(diskHash: sha256(Data("other\n".utf8))))
    #expect(state.banner == .changed(path: edited))

    await state.take(IdeOpenRequest(root: work, target: .file(path: linked, line: 1), findings: []))
    #expect(state.shown == linked)
    #expect(state.banner == nil && state.shownBuffer == nil)
    #expect(state.showsTabs)

    await state.session?.open(edited)
    #expect(state.banner == .changed(path: edited))
    state.areaGone()
}

@MainActor @Test func aFileThatChangesWhileItsBatchIsTakenKeepsItsWarning() async throws {
    let slow = try page("""
        <script>
        const released = new Promise((r) => { window.release = r })
        window.ctBridge = { receive: async (m) => {
          if (m.kind === 'fileChangedOnDisk' && m.path.endsWith('/a.txt')) await released
          return { result: 'ok' }
        } }
        webkit.messageHandlers.ct.postMessage({ kind: 'ready' })
        </script>
        """)
    let state = IdeState(page: slow)
    let work = try folder(), a = work + "/a.txt", edited = work + "/b.txt", last = work + "/c.txt"
    for f in [a, last, edited] { try "base\n".write(toFile: f, atomically: true, encoding: .utf8) }
    state.show(root: work)
    let session = try #require(state.session), web = try #require(state.editor?.web)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = web
    for f in [a, last, edited] { await session.open(f) }
    try await until { state.editor?.waiting.isEmpty == true }
    state.editor?.onDirty?(edited, true)

    // in one batch a.txt is taken first and held. `edited` gets the bytes its edit started from: read ahead and
    // taken after the worker's write, they would clear the warning
    for (f, text) in [(a, "new\n"), (edited, "base\n"), (last, "new\n")] { try text.write(toFile: f, atomically: true, encoding: .utf8) }
    try await until { session.buffers.files[a]?.disk != .same }
    try "worker\n".write(toFile: edited, atomically: true, encoding: .utf8)
    try await until { state.banner == .changed(path: edited) }
    _ = try await web.callAsyncJavaScript("window.release()", contentWorld: .page)
    try await until { session.buffers.files[last]?.base == sha256(Data("new\n".utf8)) }
    #expect(state.banner == .changed(path: edited))
    state.areaGone()
    window.close()
}

/// The page answers a save only once another file shows: the warning is the saved file's.
@MainActor @Test func aRefusedSaveWarnsOnTheFileThatWasSaved() async throws {
    let answering = try page("""
        <script>
        let refuse
        window.ctBridge = { receive: (m) => {
          if (m.kind === 'save') return new Promise((r) => { refuse = () => r({ result: 'refused', reason: 'readOnly' }) })
          if (m.kind === 'setReadOnly') refuse?.()
          return { result: 'ok' }
        } }
        webkit.messageHandlers.ct.postMessage({ kind: 'ready' })
        </script>
        """)
    let state = IdeState(page: answering)
    let work = try folder(), saved = work + "/a.swift", other = work + "/b.swift", linked = work + "/c.swift"
    for f in [saved, other, linked] { try "x\n".write(toFile: f, atomically: true, encoding: .utf8) }
    state.show(root: work)
    let session = try #require(state.session), web = try #require(state.editor?.web)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = web
    await session.open(saved)
    try await until { state.editor?.waiting.isEmpty == true }

    async let first: Void = session.save()
    await session.open(other)
    await session.toggleLock()
    await first
    #expect(state.status == "저장 안 함: 잠겨 있음 (잠금 해제 뒤 저장)")
    #expect(session.buffers.files[saved]?.saveProblem != nil)
    #expect(session.buffers.files[other]?.saveProblem == nil)

    // ⌘S on a link's file is refused, and not on the account of the buffer behind it
    await state.take(IdeOpenRequest(root: work, target: .file(path: linked, line: 1), findings: []))
    async let second: Void = session.save()
    try await Task.sleep(for: .milliseconds(100))
    await state.editor?.setReadOnly(other, true)
    await second
    #expect(session.buffers.files[other]?.saveProblem == nil)
    state.areaGone()
    window.close()
}

/// T39: ⌘P and ⌘⇧F open the search panel of the worktree the area shows; a result opens its file read-only (D#5 b)
/// at its line. A file picked by name closes the panel; text results stay for the next hit.
@MainActor @Test func aSearchResultOpensItsFileReadOnlyAtItsLine() async throws {
    let state = IdeState(page: try page())
    let work = try folder(), file = work + "/src/a.swift"
    try FileManager.default.createDirectory(atPath: work + "/src", withIntermediateDirectories: true)
    try "a\nb\n".write(toFile: file, atomically: true, encoding: .utf8)
    state.search(.files)
    #expect(state.searching == nil)  // no worktree shown: nowhere to search

    state.show(root: work)
    state.search(.text)
    #expect(state.searching == .text)
    await state.openFound("src/a.swift", line: 2)
    #expect(state.shown == file && state.readOnly)
    #expect(state.editor?.waiting.contains { if case .openFile(file, _, _, 2, true) = $0 { true } else { false } } == true)
    #expect(state.searching == .text)

    state.search(.files)
    await state.openFound("src/a.swift", line: nil)
    #expect(state.searching == nil)

    // the editor's ⌘P and ⌘⇧F, which the page sends on instead of keeping them
    state.editor?.onSearch?(.text)
    #expect(state.searching == .text)
    state.areaGone()
    state.search(.files)
    #expect(state.searching == .text)  // the area left the window: no panel to open
}

/// T122: the IDE area's tree starts on every folder; the diff window's still starts on the changed files.
@MainActor @Test func theIdeTreeStartsOnEveryFolderAndTheDiffWindowsOnTheChangedFiles() {
    #expect(IdeState(makeEditor: { _ in nil }).changes.treeMode == .all)
    #expect(ChangesState().treeMode == .changed)
}

/// T121: a session's folder outside git still has a tree, and its file opens in the editor.
@MainActor @Test func aFolderOutsideGitHasATreeOfItsFiles() async throws {
    let work = try folder()
    try "x\n".write(toFile: work + "/a.swift", atomically: true, encoding: .utf8)
    let state = IdeState(page: try page())
    state.show(root: work)
    await state.changes.load(workspace: work)
    #expect(state.changes.diff(for: work)?.toplevel == work)
    #expect(state.changes.treeMode == .all, "a folder without changes starts on its files")
    await state.changes.loadFullTree()
    #expect(state.changes.fullTree?.nodes.map(\.path) == ["a.swift"])
    // a file made later shows at the next refresh
    try "y\n".write(toFile: work + "/b.swift", atomically: true, encoding: .utf8)
    await state.changes.load(workspace: work)
    await state.changes.loadFullTree()
    #expect(state.changes.fullTree?.nodes.map(\.path) == ["a.swift", "b.swift"])
    state.areaGone()
}

/// T121: a file opened on a screen with a terminal turns that screen to the editor; a worker's screen has none.
@MainActor @Test func aFileOpenedOnATerminalsScreenShowsTheEditorThere() async throws {
    let work = try folder()
    try "x\n".write(toFile: work + "/a.swift", atomically: true, encoding: .utf8)
    let state = IdeState(page: try page())
    state.show(root: work)
    await state.changes.load(workspace: work)
    state.screen = "team:x"
    state.pick(TreeLine(ChangeTreeNode(name: "a.swift", path: "a.swift", kind: .file(.unchanged)), part: nil))
    #expect(state.screens.showsEditor("team:x"))
    state.screen = nil
    state.pick(TreeLine(ChangeTreeNode(name: "a.swift", path: "a.swift", kind: .file(.unchanged)), part: nil))
    #expect(state.screens == { var s = IdeScreens(); s.show(editor: true, on: "team:x"); return s }())
    state.areaGone()
}

/// R124 L3: a file opened in one worktree shows again when the window comes back from another worktree's screen.
@MainActor @Test func aFileOpenedShowsAgainAfterAnotherWorktreesScreen() async throws {
    let (work, other) = (try folder(), try folder())
    try "x\n".write(toFile: work + "/a.swift", atomically: true, encoding: .utf8)
    let state = IdeState(page: try page())
    state.show(root: work)
    await state.session?.open(work + "/a.swift")
    #expect(state.shown == work + "/a.swift")
    state.show(root: other)
    #expect(state.shown == nil)
    state.show(root: work)
    try await until { state.shown != nil }
    #expect(state.shown == work + "/a.swift")
    // a window closed starts afresh
    state.close()
    state.show(root: work)
    try await Task.sleep(for: .milliseconds(200))
    #expect(state.shown == nil)
    state.close()
}

/// R124 L2: a team's tree is its orchestrator's folder, with no worker in tmux as well.
@Test func aTeamsTreeIsItsOrchestratorsFolderWithNoWorkerInTmux() {
    func worker(_ name: String, _ role: String, cwd: String) -> Worker {
        let s = Session(handle: name, agent: .claude, pid: 1, cwd: cwd, startedAt: nil, status: .wait, myTurn: false, since: nil,
                        permissionPrompt: false, title: "", tmux: nil, transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
        return Worker(session: s, workerName: name, role: role, description: "", paneId: "", alive: true, spool: 0, inbox: 0,
                      sentPending: 0, oldestPendingAt: nil, stateFile: nil)
    }
    func team(_ workers: [Worker]) -> Team { Team(name: "t", sessionName: "my-team-t", startedAt: nil, attached: false, workers: workers) }
    let t = team([worker("dev", "worker", cwd: "/dev"), worker("pm", "orchestrator", cwd: "/pm")])
    #expect(attachTarget(team: t) == nil)
    #expect(teamTreeRoot(t) == "/pm")
    #expect(teamTreeRoot(team([worker("dev", "worker", cwd: "/dev")])) == "/dev")
    #expect(teamTreeRoot(team([])) == nil)
}

/// R168 L1: a file a task board link showed, which is no buffer of the editor's, shows again too.
@MainActor @Test func aLinksFileShowsAgainAfterAnotherWorktreesScreen() async throws {
    let (work, other) = (try folder(), try folder())
    let file = work + "/a.swift"
    try "a\nb\n".write(toFile: file, atomically: true, encoding: .utf8)
    let state = IdeState(page: try page())
    state.show(root: work)
    await state.take(IdeOpenRequest(root: work, target: .file(path: file, line: 2), findings: []))
    #expect(state.shown == file && state.buffers.shown == nil)
    state.show(root: other)
    #expect(state.shown == nil)
    state.show(root: work)
    try await until { state.shown != nil }
    #expect(state.shown == file && state.readOnly)
    #expect(state.editor?.waiting.contains(.showFile(path: file, text: "a\nb\n", line: 2)) == true)
    state.close()
}

/// R168a L1: a link whose file cannot be read leaves the file shown as it was, and it is that file which shows again.
@MainActor @Test func aLinkThatCannotBeReadLeavesTheLinkShownToShowAgain() async throws {
    let (work, other) = (try folder(), try folder())
    let file = work + "/a.swift"
    try "a\nb\n".write(toFile: file, atomically: true, encoding: .utf8)
    let state = IdeState(page: try page())
    state.show(root: work)
    await state.take(IdeOpenRequest(root: work, target: .file(path: file, line: 2), findings: []))
    await state.take(IdeOpenRequest(root: work, target: .commit(repo: work, commit: "abc1234", path: "gone.md", line: 1), findings: []))
    #expect(state.status == "열 수 없음" && state.shown == file)
    state.show(root: other)
    state.show(root: work)
    try await until { state.shown != nil }
    #expect(state.shown == file)
    state.close()
}

/// R168 L2: the screen of a team with no worker in tmux draws the IDE area, which shows the orchestrator's folder.
@MainActor @Test func aTeamWithNoWorkerInTmuxHasTheIdeAreaOnItsScreen() async throws {
    let work = try folder()
    let s = Session(handle: "pm", agent: .claude, pid: 1, cwd: work, startedAt: nil, status: .wait, myTurn: false, since: nil,
                    permissionPrompt: false, title: "", tmux: nil, transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
    let pm = Worker(session: s, workerName: "pm", role: "orchestrator", description: "", paneId: "", alive: true, spool: 0, inbox: 0,
                    sentPending: 0, oldestPendingAt: nil, stateFile: nil)
    let team = Team(name: "t", sessionName: "my-team-t", startedAt: nil, attached: false, workers: [pm])
    let state = IdeState(page: try page())
    let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 800, height: 500), styleMask: .borderless,
                          backing: .buffered, defer: false)
    window.contentView = NSHostingView(rootView: VStack { TeamWithoutTerminal(team: team, at: "", ide: state) })
    window.orderBack(nil)
    defer { window.contentView = nil; window.orderOut(nil) }
    try await until { state.session != nil }
    #expect(state.session?.root == work)
    state.close()
}

