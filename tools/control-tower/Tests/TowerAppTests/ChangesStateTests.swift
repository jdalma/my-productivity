import Foundation
import os
import Testing
@testable import TowerApp

private let a = DiffFileKey(part: .uncommitted, path: "src/a.swift")
private let b = DiffFileKey(part: .committed, path: "src/b.swift")

@MainActor @Test func filesStartFoldedAndANewFileStaysFolded() {
    let s = ChangesState()
    s.select(workspace: "/w")
    #expect(!s.isExpanded(a))
    s.toggle(a)
    #expect(s.isExpanded(a))
    // a file that shows up on a later refresh has no entry, so it is folded
    #expect(!s.isExpanded(b))
    s.toggle(a)
    #expect(!s.isExpanded(a))
}

@MainActor @Test func revealUnfoldsTheFileAndItsSectionAndAsksForAScroll() {
    let s = ChangesState()
    s.showCommitted = false
    s.reveal(b)
    #expect(s.isExpanded(b))
    #expect(s.showCommitted)
    #expect(s.scrollTarget == b)
}

@MainActor @Test func foldingAllAndUnfoldingAllTouchOnlyTheGivenKeys() {
    let s = ChangesState()
    s.toggle(b)
    s.setExpanded([a], true)
    #expect(s.isExpanded(a) && s.isExpanded(b))
    s.setExpanded([a], false)
    #expect(!s.isExpanded(a) && s.isExpanded(b))
}

@MainActor @Test func switchingWorkspaceFoldsEverythingAgain() {
    let s = ChangesState()
    s.select(workspace: "/w1")
    s.toggle(a)
    s.select(workspace: "/w1")
    #expect(s.isExpanded(a))
    s.select(workspace: "/w2")
    #expect(!s.isExpanded(a))
}

@testable import TowerCore

private func loaded(_ text: String) -> Loaded {
    let lines = [DiffLine(kind: .hunk, old: nil, new: nil, text: "@@ -1 +1 @@"), DiffLine(kind: .added, old: nil, new: 1, text: text)]
    let d = WorkspaceDiff(toplevel: "/w", base: .none, committed: nil,
                          uncommitted: DiffSection(files: [FileDiff(path: "a.swift", added: 1, removed: 0, binary: false, lines: lines)], untracked: []))
    return Loaded(workspace: "/w", result: .diff(d), candidates: [])
}

private let shownFile = DiffFileKey(part: .uncommitted, path: "a.swift")

@MainActor private func colored(_ s: ChangesState) -> Bool {
    s.diff(for: "/w")?.uncommitted.files[0].lines[1].syntax.isEmpty == false
}

@MainActor @Test func aRefreshOfTheSameDiffDoesNotDropItsHighlight() async {
    let s = ChangesState()
    s.toggle(shownFile)
    s.accept(loaded("let a = 1"))
    #expect(!colored(s))  // one color first
    let t = Task { await s.highlight() }
    s.accept(loaded("let a = 1"))  // the 5 s refresh: same diff, nothing reassigned
    await t.value
    #expect(colored(s))
}

@MainActor @Test func aCancelledHighlightIsRedoneAndASupersededOneColorsNoOtherLines() async {
    let s = ChangesState()
    s.toggle(shownFile)
    s.accept(loaded("let a = 1"))
    let t = Task { await s.highlight() }
    t.cancel()
    await t.value
    #expect(!colored(s))
    await s.highlight()  // the task runs again, as .task(id:) does when the view comes back
    #expect(colored(s))

    s.accept(loaded("// a comment"))
    let old = Task { await s.highlight() }
    await Task.yield()
    s.accept(loaded("let b = 2"))
    await old.value
    let shown = s.diff(for: "/w")?.uncommitted.files[0].lines[1]
    let own = await highlightedLines([DiffLine(kind: .added, old: nil, new: 1, text: "let b = 2")], path: "a.swift")[0].syntax
    #expect(shown?.text == "let b = 2")
    #expect(shown?.syntax == [] || shown?.syntax == own, "never the colors of the lines it replaced")
}

/// Reads that count their calls: the diff is `loaded("let a = 1")`, the file list `files`.
private struct CountedReads {
    let diffs = OSAllocatedUnfairLock(initialState: 0)
    let lists = OSAllocatedUnfairLock(initialState: 0)

    func reads(files: [String] = ["a.swift", "docs/x.md"]) -> DiffReads {
        let (diffs, lists) = (diffs, lists)
        return DiffReads(diff: { _, _ in diffs.withLock { $0 += 1 }; return loaded("let a = 1") },
                         files: { _, _ in lists.withLock { $0 += 1 }; return files })
    }
}

@MainActor @Test func choosingAWorkspaceReadsNothingUntilTheDiffWindowLoadsIt() async {
    let count = CountedReads()
    let s = ChangesState(reads: count.reads())
    // what selecting a worker did before T72: the state learns the workspace
    s.select(workspace: "/w")
    await s.loadFullTree()
    #expect(count.diffs.withLock { $0 } == 0)
    #expect(s.diff(for: "/w") == nil)
    await s.load(workspace: "/w")
    #expect(count.diffs.withLock { $0 } == 1)
    #expect(s.diff(for: "/w")?.uncommitted.files.map(\.path) == ["a.swift"])
}

@MainActor @Test func theFileListIsReadOnlyInTheFullViewAndOncePerDiff() async {
    let count = CountedReads()
    let s = ChangesState(reads: count.reads())
    await s.load(workspace: "/w")
    #expect(s.treeMode == .changed)
    await s.loadFullTree()
    #expect(count.lists.withLock { $0 } == 0)
    #expect(s.fullTree == nil)

    s.treeMode = .all
    await s.loadFullTree()
    #expect(count.lists.withLock { $0 } == 1)
    #expect(s.fullTree?.nodes.map(\.name) == ["docs", "a.swift"])
    #expect(s.fullTree?.changed == [])
    // the 5 s refresh of the same diff, or switching back and forth, lists nothing again
    await s.load(workspace: "/w")
    s.treeMode = .changed
    s.treeMode = .all
    await s.loadFullTree()
    #expect(count.lists.withLock { $0 } == 1)
}

@MainActor @Test func aFailedListSaysSoAndKeepsNoTree() async {
    let s = ChangesState(reads: DiffReads(diff: { _, _ in loaded("let a = 1") }, files: { _, _ in nil }))
    await s.load(workspace: "/w")
    s.treeMode = .all
    await s.loadFullTree()
    #expect(s.fullTree == nil)
    #expect(s.fullTreeFailed)
}

/// R124 L5: a list that failed is read again at the next refresh of the same diff, not only once the diff changes.
@MainActor @Test func aFailedListIsReadAgainAtTheNextRefresh() async {
    let fails = OSAllocatedUnfairLock(initialState: true)
    let s = ChangesState(reads: DiffReads(diff: { _, _ in loaded("let a = 1") },
                                          files: { _, _ in fails.withLock { $0 } ? nil : ["a.swift"] }))
    await s.load(workspace: "/w")
    s.treeMode = .all
    await s.loadFullTree()
    #expect(s.fullTreeFailed)
    fails.withLock { $0 = false }
    await s.load(workspace: "/w")
    #expect(!s.fullTreeFailed)
    #expect(s.fullTree?.nodes.map(\.name) == ["a.swift"])
}

private let docs = TreeLine(ChangeTreeNode(name: "docs", path: "docs", kind: .directory([])), part: nil)

@MainActor @Test func aFolderOpensAndClosesAgainstItsDefault() {
    let s = ChangesState(reads: CountedReads().reads())
    #expect(!s.tree.isOpen(docs, byDefault: false))
    s.tree.setOpen(docs, true, byDefault: false)
    #expect(s.tree.isOpen(docs, byDefault: false))
    #expect(s.tree.flippedFolders == ["a:docs"])
    s.tree.setOpen(docs, false, byDefault: false)
    #expect(s.tree.flippedFolders.isEmpty)
    // closing an open-by-default folder is the flip; reopening it forgets the flip
    s.tree.setOpen(docs, false, byDefault: true)
    #expect(!s.tree.isOpen(docs, byDefault: true))
    s.tree.setOpen(docs, true, byDefault: true)
    #expect(s.tree.flippedFolders.isEmpty)
}

@MainActor @Test func aPickedFileShowsInTheDiffOrTheFileViewAndAFolderShowsNothing() async {
    let s = ChangesState(reads: CountedReads().reads())
    await s.load(workspace: "/w")
    s.pick(docs)
    #expect(s.scrollTarget == nil && s.history.current == nil && s.tree.flippedFolders.isEmpty)

    // a changed file of the full view: found in the uncommitted section
    s.pick(.file("a.swift"))
    #expect(s.scrollTarget == DiffFileKey(part: .uncommitted, path: "a.swift"))
    #expect(s.isExpanded(DiffFileKey(part: .uncommitted, path: "a.swift")))
    #expect(s.history.current == nil)
    // an unchanged file: the file view, from its first line
    s.pick(.file("docs/x.md"))
    #expect(s.history.current == CodeLocation(path: "docs/x.md", line: 1))
    // a changed view's line keeps its own section, and the diff comes back over the file view
    s.pick(.file("b.swift", part: .committed))
    #expect(s.scrollTarget == DiffFileKey(part: .committed, path: "b.swift"))
    #expect(s.history.current == nil)
}

@MainActor @Test func anotherWorkspaceForgetsTheFoldersAndTheFullTree() async {
    let s = ChangesState(reads: CountedReads().reads())
    s.select(workspace: "/w")
    await s.load(workspace: "/w")
    s.treeMode = .all
    await s.loadFullTree()
    s.tree.setOpen(docs, true, byDefault: false)
    s.select(workspace: "/w2")
    #expect(s.tree.flippedFolders.isEmpty)
    #expect(s.fullTree == nil)
}

@MainActor @Test func aNewDiffWindowShowsItsTreeWhateverTheOldStoredChoiceSays() {
    let key = "diffTreeVisible"  // the setting before T80, kept on machines that hid the old right-hand tree
    let old = UserDefaults.standard.object(forKey: key)
    defer { UserDefaults.standard.set(old, forKey: key) }
    UserDefaults.standard.set(false, forKey: key)
    let window = ChangesState()
    #expect(window.treeVisible)
    window.treeVisible = false
    // hiding it in one window leaves the next one alone
    #expect(ChangesState().treeVisible)
}

/// T123 R6 L1: walking the tree with ↑↓ leaves what it passed as it was. A changed file it unfolded folds again when
/// the next file is picked, one the user had open stays open, and unchanged files passed add nothing to the history.
@MainActor @Test func walkingTheTreeLeavesThePassedFilesFoldedAndTheHistoryAsItWas() async {
    let s = ChangesState(reads: CountedReads().reads())
    await s.load(workspace: "/w")
    let a = DiffFileKey(part: .uncommitted, path: "a.swift")
    let b = DiffFileKey(part: .committed, path: "b.swift")
    let c = DiffFileKey(part: .committed, path: "c.swift")
    s.toggle(c)  // the user's own
    s.pick(.file("a.swift"))
    s.pick(.file("b.swift", part: .committed))
    #expect(!s.isExpanded(a), "passed: folded again")
    #expect(s.isExpanded(b), "the picked file is open")
    s.pick(.file("c.swift", part: .committed))
    s.pick(.file("a.swift"))
    #expect(!s.isExpanded(b))
    #expect(s.isExpanded(c), "open before the walk: stays open")
    #expect(s.isExpanded(a))

    for path in ["docs/x.md", "docs/y.md", "docs/z.md"] { s.pick(.file(path)) }
    #expect(s.history.current == CodeLocation(path: "docs/z.md", line: 1))
    s.history.back()
    #expect(s.history.current == nil, "one step back is the diff, not the files passed")
}

/// R46 L2: a file the pick unfolded becomes the user's once the user folds or unfolds it: picking the next file then
/// leaves it as the user left it.
@MainActor @Test func aPickedFileTheUserTogglesStaysAsTheUserLeftIt() async {
    let s = ChangesState(reads: CountedReads().reads())
    await s.load(workspace: "/w")
    let a = DiffFileKey(part: .uncommitted, path: "a.swift")
    s.pick(.file("a.swift"))
    #expect(s.isExpanded(a))
    s.toggle(a)
    s.toggle(a)
    s.pick(.file("b.swift", part: .committed))
    #expect(s.isExpanded(a), "unfolded by the user: stays open")
}

/// T132: a folder outside git that has more files than the walk reads says so in its tree; one read whole does not.
@MainActor @Test func aFolderTreeCutAtTheLimitSaysSo() async {
    for truncated in [true, false] {
        let folder = FolderFiles(paths: ["src/a.ts"], truncated: truncated)
        let s = ChangesState(reads: DiffReads(
            diff: { w, _ in Loaded(workspace: w, result: .diff(plainFolderDiff(at: w)), candidates: [], folder: folder) },
            files: { _, _ in nil }))
        await s.load(workspace: "/w")
        await s.loadFullTree()
        #expect(s.fullTree?.nodes.map(\.name) == ["src"])
        #expect(s.fullTree?.truncated == truncated)
    }
}

// MARK: - Reads slower than the board's refresh, and failed ones

/// The board refreshes about every 6 s and cancels the view's task: a read slower than that is not started again and
/// still shows, a failure at git's 20 s limit above all.
@MainActor @Test func aReadSlowerThanTheRefreshIsReadOnceAndShows() async {
    let (count, gate) = (OSAllocatedUnfairLock(initialState: 0), DispatchSemaphore(value: 0))
    let s = ChangesState(reads: DiffReads(diff: { w, _ in
        count.withLock { $0 += 1 }
        gate.wait()
        return Loaded(workspace: w, result: .failed("git diff가 20초 안에 끝나지 않음"), candidates: [])
    }, files: { _, _ in nil }))
    s.select(workspace: "/w")
    let first = Task { await s.refresh(workspace: "/w") }
    while count.withLock({ $0 }) == 0 { await Task.yield() }
    first.cancel()
    let second = Task { await s.refresh(workspace: "/w") }
    for _ in 0..<100 { await Task.yield() }
    // one for each read a broken guard could have started
    for _ in 0..<2 { gate.signal() }
    await first.value
    await second.value
    #expect(count.withLock { $0 } == 1)
    #expect(s.loaded?.result == .failed("git diff가 20초 안에 끝나지 않음"))
}

/// A folder left while its read was under way: its late result does not replace the new folder's.
@MainActor @Test func aLateReadOfTheFolderLeftIsDropped() async {
    let (started, gate) = (OSAllocatedUnfairLock(initialState: false), DispatchSemaphore(value: 0))
    let s = ChangesState(reads: DiffReads(diff: { w, _ in
        if w == "/old" { started.withLock { $0 = true }; gate.wait() }
        return Loaded(workspace: w, result: .notARepo, candidates: [])
    }, files: { _, _ in nil }))
    let old = Task { await s.refresh(workspace: "/old") }
    while !started.withLock({ $0 }) { await Task.yield() }
    await s.refresh(workspace: "/new")
    gate.signal()
    await old.value
    #expect(s.loaded?.workspace == "/new")
}

// MARK: - Syntax colors

private func twoFiles(_ a: String, _ b: String) -> Loaded {
    func file(_ path: String, _ text: String) -> FileDiff {
        FileDiff(path: path, added: 1, removed: 0, binary: false, lines: [DiffLine(kind: .added, old: nil, new: 1, text: text)])
    }
    let d = WorkspaceDiff(toplevel: "/w", base: .none, committed: nil,
                          uncommitted: DiffSection(files: [file("a.swift", a)], untracked: ["n.swift"], newFiles: [file("n.swift", b)]))
    return Loaded(workspace: "/w", result: .diff(d), candidates: [])
}

/// The files the diff shows in syntax colors.
@MainActor private func coloredFiles(_ s: ChangesState) -> [String] {
    guard let u = s.diff(for: "/w")?.uncommitted else { return [] }
    return (u.files + u.newFiles).filter { $0.lines.contains { !$0.syntax.isEmpty } }.map(\.path)
}

@MainActor @Test func onlyUnfoldedFilesAreColored() async {
    let s = ChangesState()
    s.accept(twoFiles("let a = 1", "let n = 1"))
    await s.highlight()
    #expect(coloredFiles(s) == [])
    s.toggle(DiffFileKey(part: .uncommitted, path: "n.swift"))
    await s.highlight()
    #expect(coloredFiles(s) == ["n.swift"])
}

@MainActor @Test func aFileWhoseLinesStayedKeepsItsColorsWhenAnotherChanges() async {
    let s = ChangesState()
    s.setExpanded([DiffFileKey(part: .uncommitted, path: "a.swift"), DiffFileKey(part: .uncommitted, path: "n.swift")], true)
    s.accept(twoFiles("let a = 1", "let n = 1"))
    await s.highlight()
    #expect(coloredFiles(s) == ["a.swift", "n.swift"])
    s.accept(twoFiles("let a = 1", "let n = 2"))
    #expect(coloredFiles(s) == ["a.swift"], "shown at once with the colors it had")
    #expect(s.diff(for: "/w")?.uncommitted.newFiles[0].lines[0].text == "let n = 2")
    await s.highlight()
    #expect(coloredFiles(s) == ["a.swift", "n.swift"])
}

/// A coloring that ends late, after its diff was replaced and the new one colored.
@MainActor @Test func aLateColoringOfReplacedLinesDoesNotTakeTheNewColors() async {
    let (started, gate) = (OSAllocatedUnfairLock(initialState: false), AsyncStream.makeStream(of: Void.self))
    let s = ChangesState(color: { lines, path in
        if lines[0].text == "let old = 1" {
            started.withLock { $0 = true }
            for await _ in gate.stream { break }
        }
        return await highlightedLines(lines, path: path)
    })
    s.toggle(DiffFileKey(part: .uncommitted, path: "a.swift"))
    s.accept(twoFiles("let old = 1", ""))
    // not cancelled: the lines decide, and a cancelled task would leave the gate by itself
    let old = Task { await s.highlight() }
    while !started.withLock({ $0 }) { await Task.yield() }
    s.accept(twoFiles("let new = 1", ""))
    await s.highlight()
    #expect(coloredFiles(s) == ["a.swift"])
    gate.continuation.finish()
    await old.value
    #expect(coloredFiles(s) == ["a.swift"])
}

/// A file that became a link: git lists its path twice, removed and added.
@MainActor @Test func bothEntriesOfOnePathAreColored() async {
    func entry(_ kind: DiffLine.Kind, _ text: String) -> FileDiff {
        let removed = kind == .removed
        return FileDiff(path: "a.swift", added: removed ? 0 : 1, removed: removed ? 1 : 0, binary: false,
                        lines: [DiffLine(kind: kind, old: removed ? 1 : nil, new: removed ? nil : 1, text: text)])
    }
    func both(_ added: String) -> Loaded {
        let d = WorkspaceDiff(toplevel: "/w", base: .none, committed: nil,
                              uncommitted: DiffSection(files: [entry(.removed, "let a = 1"), entry(.added, added)], untracked: []))
        return Loaded(workspace: "/w", result: .diff(d), candidates: [])
    }
    let s = ChangesState()
    s.toggle(DiffFileKey(part: .uncommitted, path: "a.swift"))
    s.accept(both("let b = 2"))
    await s.highlight()
    #expect(coloredFiles(s) == ["a.swift", "a.swift"])
    s.accept(both("let c = 3"))
    #expect(coloredFiles(s) == ["a.swift"], "the entry whose lines stayed keeps its colors")
    await s.highlight()
    #expect(coloredFiles(s) == ["a.swift", "a.swift"])
}

/// The folder of worktrees around a bare repository has files and no changes.
@Test func theIdeTreeListsTheFilesOfAFolderBesideItsBareRepository() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "bare-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    #expect(try runCommand(["git", "init", "-q", "--bare", "\(dir)/.bare"], timeout: 30).status == 0)
    try "gitdir: ./.bare\n".write(toFile: "\(dir)/.git", atomically: true, encoding: .utf8)
    try "hi\n".write(toFile: "\(dir)/a.txt", atomically: true, encoding: .utf8)
    let loaded = DiffReads.ide.diff(dir, [:])
    #expect(loaded.folder?.paths == ["a.txt"])
    #expect(loaded.result == .diff(plainFolderDiff(at: dir)))
}
