import Foundation
import Testing
@testable import TowerCore

// MARK: - Fixture repos

private let isolation = ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"]

@discardableResult
private func sh(_ dir: String, _ args: [String]) throws -> String {
    let r = try runCommand(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-C", dir] + args, timeout: 30, env: isolation)
    #expect(r.status == 0, "git \(args) failed: \(r.stderr)")
    return r.stdout.trimmed
}

private func write(_ dir: String, _ file: String, _ content: String) throws {
    try content.write(toFile: "\(dir)/\(file)", atomically: true, encoding: .utf8)
}

private func commit(_ dir: String, _ file: String, _ content: String, _ msg: String = "c") throws {
    try write(dir, file, content)
    try sh(dir, ["add", "-A"])
    try sh(dir, ["commit", "-q", "-m", msg])
}

/// A temp directory; a repo on `main` with one commit when `repo`.
private func fixture(repo: Bool = true) throws -> String {
    let url = FileManager.default.temporaryDirectory.appending(path: "diff-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    // /var/folders is a symlink to /private/var and git reports the real path
    let dir = String(cString: realpath(url.path, nil))
    if repo {
        try sh(dir, ["init", "-q", "-b", "main"])
        try commit(dir, "a.txt", "1\n2\n3\n4\n5\n", "base")
        try write(dir, "b.txt", "x\ny\n")
        try sh(dir, ["add", "-A"])
        try sh(dir, ["commit", "-q", "-m", "b"])
    }
    return dir
}

private func result(_ dir: String, pinned: String? = nil, limit: Int = 2000) throws -> WorkspaceDiff {
    guard case .diff(let d) = workspaceDiff(at: dir, pinnedBase: pinned, lineLimit: limit) else {
        Issue.record("expected a repo at \(dir)")
        throw CommandError(description: "not a repo")
    }
    return d
}

private func baseRef(_ d: WorkspaceDiff) -> String? {
    if case .resolved(let ref, _) = d.base { ref } else { nil }
}

// MARK: - Acceptance 2

@Test func committedUncommittedAndUntrackedAreSeparated() throws {
    let dir = try fixture()
    let fork = try sh(dir, ["rev-parse", "HEAD"])
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "a.txt", "1\n2\nTHREE\n4\n5\n")
    try commit(dir, "c.txt", "new\n")
    try write(dir, "b.txt", "x\ny\nz\n")
    try write(dir, "n.txt", "untracked\n")

    let d = try result(dir)
    #expect(d.toplevel == dir)
    #expect(d.base == .resolved(ref: "main", mergeBase: fork))
    let committed = try #require(d.committed)
    #expect(committed.files.map(\.path) == ["a.txt", "c.txt"])
    #expect(committed.added == 2 && committed.removed == 1)
    #expect(d.uncommitted.files.map(\.path) == ["b.txt"])
    #expect(d.uncommitted.added == 2 && d.uncommitted.removed == 0)  // b.txt's line and untracked n.txt's
    #expect(d.uncommitted.untracked == ["n.txt"])
    #expect(((d.committed?.files ?? []) + d.uncommitted.files).allSatisfy { $0.hiddenLines == 0 })
}

@Test func originHeadNamesTheBase() throws {
    let dir = try fixture()
    try sh(dir, ["branch", "develop"])
    try sh(dir, ["update-ref", "refs/remotes/origin/develop", "develop"])
    try sh(dir, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop"])
    #expect(baseRef(try result(dir)) == "develop")
}

@Test func mainWithoutOriginHeadIsTheBaseAndMasterIsTheFallback() throws {
    let dir = try fixture()
    #expect(baseRef(try result(dir)) == "main")
    try sh(dir, ["branch", "-m", "main", "master"])
    #expect(baseRef(try result(dir)) == "master")
}

@Test func theNewerMergeBaseWinsBetweenLocalAndOrigin() throws {
    let behind = try fixture()
    try sh(behind, ["switch", "-q", "-c", "feature"])
    try commit(behind, "a.txt", "changed\n")
    try sh(behind, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    try sh(behind, ["switch", "-q", "-c", "work"])
    try commit(behind, "w.txt", "w\n")
    #expect(baseRef(try result(behind)) == "origin/main")

    let ahead = try fixture()
    try sh(ahead, ["branch", "old"])
    try sh(ahead, ["update-ref", "refs/remotes/origin/main", "old"])
    try sh(ahead, ["switch", "-q", "-c", "work"])
    try commit(ahead, "w.txt", "w\n")
    #expect(baseRef(try result(ahead)) == "main")
}

@Test func aPinnedBaseThatIsGoneIsReportedNotReplaced() throws {
    let dir = try fixture()
    try sh(dir, ["branch", "gone"])
    #expect(baseRef(try result(dir, pinned: "gone")) == "gone")
    try sh(dir, ["branch", "-D", "gone"])
    let d = try result(dir, pinned: "gone")
    #expect(d.base == .pinnedMissing("gone"))
    #expect(d.committed == nil)
}

@Test func aPinnedRemoteTrackingBaseIsUsedAsIs() throws {
    let dir = try fixture()
    try sh(dir, ["update-ref", "refs/remotes/origin/develop", "main"])
    #expect(baseRef(try result(dir, pinned: "origin/develop")) == "origin/develop")
}

@Test func noBaseLeavesCommittedOutAndUncommittedIntact() throws {
    let dir = try fixture()
    try sh(dir, ["branch", "-m", "main", "trunk"])
    try write(dir, "b.txt", "changed\n")
    let d = try result(dir)
    #expect(d.base == .none)
    #expect(d.committed == nil)
    #expect(d.uncommitted.files.map(\.path) == ["b.txt"])
}

@Test func onTheBaseBranchCommittedIsEmpty() throws {
    let dir = try fixture()
    try write(dir, "b.txt", "changed\n")
    let d = try result(dir)
    #expect(d.committed == DiffSection(files: [], untracked: []))
    #expect(d.uncommitted.files.map(\.path) == ["b.txt"])
}

@Test func notARepo() throws {
    let plain = try fixture(repo: false)
    #expect(workspaceDiff(at: plain, pinnedBase: nil) == .notARepo)
    #expect(workspaceDiff(at: plain + "/missing", pinnedBase: nil) == .notARepo)
}

/// A regression here does not fail: the read never ends.
@Test func aMissingFolderWrittenWithDotsIsNoRepository() throws {
    let plain = try fixture(repo: false)
    for path in ["\(plain)/missing/../x", "\(plain)/missing/../../x/./..", "/missing-\(UUID().uuidString)/../../..", "/../missing/.."] {
        #expect(workspaceDiff(at: path, pinnedBase: nil) == .notARepo, "\(path)")
    }
    let dir = try fixture()
    guard case .failed = workspaceDiff(at: "\(dir)/missing/../gone", pinnedBase: nil) else {
        return #expect(Bool(false), "a missing folder of a repository is a failure, however it is written")
    }
}

/// The folder of worktrees around a bare repository: its `.git` names the repository, and it has no work tree.
@Test func aFolderWhoseGitFileNamesABareRepositoryIsNoWorkTree() throws {
    let dir = try fixture(repo: false)
    try sh(dir, ["init", "-q", "--bare", "\(dir)/.bare"])
    try write(dir, ".git", "gitdir: ./.bare\n")
    try FileManager.default.createDirectory(atPath: "\(dir)/notes", withIntermediateDirectories: true)
    for folder in [dir, "\(dir)/notes"] { #expect(workspaceDiff(at: folder, pinnedBase: nil) == .notARepo, "\(folder)") }
}

@Test func linesBeyondTheLimitAreCutAndCounted() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "big.txt", (1...3000).map { "line \($0)\n" }.joined())
    try write(dir, "a.txt", "1\n2\nTHREE\n4\n5\n")

    let full = try result(dir, limit: 100_000)
    let bigLines = full.committed?.files.first?.lines.count ?? 0
    #expect(bigLines > 3000 && full.committed?.files.first?.hiddenLines == 0)

    let d = try result(dir)
    let big = d.committed?.files.first
    #expect(big?.lines.count == 2000)
    #expect(big?.hiddenLines == bigLines - 2000)
    #expect(big?.added == 3000)
    #expect(d.uncommitted.files.map(\.path) == ["a.txt"])
    #expect(d.uncommitted.files.first?.hiddenLines == 0)
}

@Test func theFileListHasTrackedAndUnignoredUntrackedFilesUnderTheScope() throws {
    let dir = try fixture()
    try FileManager.default.createDirectory(atPath: "\(dir)/sub/deep", withIntermediateDirectories: true)
    try write(dir, ".gitignore", "*.log\nbuild/\n")
    try commit(dir, "sub/deep/t.swift", "x\n")
    try write(dir, "sub/new.txt", "n\n")
    try write(dir, "sub/noise.log", "ignored\n")
    try FileManager.default.createDirectory(atPath: "\(dir)/build", withIntermediateDirectories: true)
    try write(dir, "build/out.o", "ignored\n")
    // deleted from the work tree, still tracked
    try FileManager.default.removeItem(atPath: "\(dir)/b.txt")
    #expect(workspaceFiles(toplevel: dir, scope: "")?.sorted() == [".gitignore", "a.txt", "b.txt", "sub/deep/t.swift", "sub/new.txt"])
    #expect(workspaceFiles(toplevel: dir, scope: "sub")?.sorted() == ["sub/deep/t.swift", "sub/new.txt"])
    #expect(workspaceFiles(toplevel: "\(dir)/missing", scope: "") == nil)
}

@Test func binaryFilesHaveNoLines() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try Data([0, 1, 2, 0xff, 0]).write(to: URL(fileURLWithPath: "\(dir)/img.bin"))
    try sh(dir, ["add", "-A"])
    try sh(dir, ["commit", "-q", "-m", "bin"])
    let f = try #require(try result(dir).committed?.files.first)
    #expect(f.path == "img.bin" && f.binary && f.lines.isEmpty && f.added == 0)
}

@Test func candidatesAreHeadsAndRemoteTrackingWithoutOriginHead() throws {
    let dir = try fixture()
    try sh(dir, ["branch", "feature/x"])
    try sh(dir, ["update-ref", "refs/remotes/origin/develop", "main"])
    try sh(dir, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/develop"])
    #expect(baseCandidates(toplevel: dir) == ["feature/x", "main", "origin/develop"])
}

// MARK: - Parser and safety

@Test func parserNumbersLinesFromHunkHeadersAndReadsRenamesAndBinaries() {
    let text = """
    diff --git a/src/a b.txt b/src/a b.txt
    index 111..222 100644
    --- a/src/a b.txt
    +++ b/src/a b.txt
    @@ -3,3 +3,4 @@ func f()
     keep
    -gone
    +new1
    +new2
     tail
    @@ -20 +21 @@
    -x
    +y
    \\ No newline at end of file
    diff --git a/old.txt b/new.txt
    similarity index 100%
    rename from old.txt
    rename to new.txt
    diff --git a/img.png b/img.png
    index 111..222 100644
    Binary files a/img.png and b/img.png differ

    """
    let files = parseUnifiedDiff(text)
    #expect(files.map(\.path) == ["src/a b.txt", "new.txt", "img.png"])
    #expect(files[0].added == 3 && files[0].removed == 2)
    #expect(files[0].lines.map(\.kind) == [.hunk, .context, .removed, .added, .added, .context, .hunk, .removed, .added])
    #expect(files[0].lines[1...5].map { [$0.old, $0.new] } == [[3, 3], [4, nil], [nil, 4], [nil, 5], [5, 6]])
    #expect(files[0].lines[7].old == 20 && files[0].lines[8].new == 21)
    #expect(files[0].lines[2].text == "gone")
    #expect(files[1].lines.isEmpty && !files[1].binary)
    #expect(files[2].binary && files[2].lines.isEmpty)
}

@Test func gitRunsOnlyReadOnlySubcommands() {
    // log: a task's commits since its start commit (T128); grep: a worktree's text search (T26); read only, like the rest
    #expect(Set(GitRead.allCases.map(\.rawValue)) == ["diff", "diff-index", "ls-files", "merge-base", "rev-parse", "symbolic-ref", "for-each-ref", "log", "show", "grep"])
}

// MARK: - T9a regressions

private func mtime(_ path: String) throws -> Date {
    try FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as! Date
}

@Test func collectingNeverRewritesTheIndex() throws {
    let dir = try fixture()
    Thread.sleep(forTimeInterval: 1.1)
    try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: "\(dir)/a.txt")
    let index = "\(dir)/.git/index"
    let (before, bytes) = (try mtime(index), try Data(contentsOf: URL(fileURLWithPath: index)))
    let d = try result(dir)
    #expect(try mtime(index) == before)
    #expect(try Data(contentsOf: URL(fileURLWithPath: index)) == bytes)
    #expect(d.uncommitted.files.isEmpty)
}

@Test func quotedPathsAreFilesOfTheirOwn() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "work"])
    for f in ["q\"uote.txt", "back\\slash.txt", "한글.txt"] { try write(dir, f, "one\n") }
    try sh(dir, ["add", "-A"])
    try sh(dir, ["commit", "-q", "-m", "three"])
    let numstat = try sh(dir, ["diff", "--numstat", "main...HEAD"]).split(separator: "\n")
    let added = numstat.reduce(0) { $0 + (Int($1.split(separator: "\t")[0]) ?? 0) }
    let removed = numstat.reduce(0) { $0 + (Int($1.split(separator: "\t")[1]) ?? 0) }
    let c = try #require(try result(dir).committed)
    #expect(c.files.count == numstat.count)
    #expect(c.added == added)
    #expect(c.removed == removed)
    #expect(Set(c.files.map(\.path)) == ["q\"uote.txt", "back\\slash.txt", "한글.txt"])
}

@Test func aPinnedBaseIsTheRefThatWasPicked() throws {
    let gone = try fixture()
    try sh(gone, ["branch", "dev"])
    try sh(gone, ["update-ref", "refs/remotes/origin/dev", "dev"])
    try sh(gone, ["branch", "-D", "dev"])
    #expect(try result(gone, pinned: "dev").base == .pinnedMissing("dev"))

    let newer = try fixture()
    try sh(newer, ["switch", "-q", "-c", "feature"])
    try commit(newer, "a.txt", "changed\n")
    try sh(newer, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    try sh(newer, ["switch", "-q", "-c", "work"])
    try commit(newer, "w.txt", "w\n")
    #expect(baseRef(try result(newer)) == "origin/main")
    #expect(baseRef(try result(newer, pinned: "main")) == "main")
}

@Test func quotedPathsUnescapeCEscapesAndOctalBytes() {
    #expect(unquotePath(#""b/q\"uote.txt""#) == "b/q\"uote.txt")
    #expect(unquotePath(#""b/back\\slash\ttab""#) == "b/back\\slash\ttab")
    #expect(unquotePath(#""b/\355\225\234.txt""#) == "b/한.txt")
    #expect(unquotePath("b/plain.txt") == "b/plain.txt")
}

@Test func aFileAfterALargeOneStillHasItsLines() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "big.txt", (1...3000).map { "line \($0)\n" }.joined())
    try commit(dir, "small.txt", "s\n")
    try write(dir, "a.txt", "1\n2\nTHREE\n4\n5\n")

    let d = try result(dir)
    let committed = Dictionary(uniqueKeysWithValues: (d.committed?.files ?? []).map { ($0.path, $0) })
    #expect(committed["small.txt"]?.lines.map(\.text) == ["@@ -0,0 +1 @@", "s"])
    #expect(d.uncommitted.files.first?.lines.contains { $0.kind == .added && $0.text == "THREE" } == true)
}

// MARK: - Untracked files (T37)

@Test func untrackedFilesAreReadAsAllAddedDiffs() throws {
    let dir = try fixture()
    try FileManager.default.createDirectory(atPath: "\(dir)/src/com/example", withIntermediateDirectories: true)
    try write(dir, "src/com/example/A.kt", "package com.example\n\nclass A\n")
    try write(dir, "tail.txt", "x\ny")
    try write(dir, "empty.txt", "")
    try write(dir, "long.txt", "1\n2\n3\n4\n5\n")
    try Data([0x50, 0x4e, 0x47, 0x00, 0x01]).write(to: URL(fileURLWithPath: "\(dir)/img.bin"))
    try FileManager.default.createSymbolicLink(atPath: "\(dir)/link.txt", withDestinationPath: "tail.txt")
    let status = try sh(dir, ["status", "--porcelain"])  // porcelain status may refresh the index, so first
    let index = "\(dir)/.git/index"
    let stamp = try FileManager.default.attributesOfItem(atPath: index)[.modificationDate] as? Date

    let d = try result(dir, limit: 4)
    let byPath = Dictionary(uniqueKeysWithValues: d.uncommitted.newFiles.map { ($0.path, $0) })
    #expect(d.uncommitted.untracked.sorted() == ["empty.txt", "img.bin", "link.txt", "long.txt", "src/com/example/A.kt", "tail.txt"])
    #expect(byPath["link.txt"] == nil)  // a symlink stays a path
    let a = try #require(byPath["src/com/example/A.kt"])
    #expect(a.lines.map(\.kind) == [.hunk, .added, .added, .added])
    #expect(a.lines.first?.text == "@@ -0,0 +1,3 @@")
    #expect(a.lines.dropFirst().map(\.new) == [1, 2, 3])
    #expect(a.lines.dropFirst().map(\.text) == ["package com.example", "", "class A"])
    #expect(a.added == 3 && a.removed == 0 && !a.binary && a.hiddenLines == 0)
    #expect(a.split.count == 4)
    #expect(byPath["tail.txt"]?.lines.dropFirst().map(\.text) == ["x", "y"])
    #expect(byPath["empty.txt"] == FileDiff(path: "empty.txt", added: 0, removed: 0, binary: false, lines: [], change: .added))
    #expect(byPath["img.bin"]?.binary == true && byPath["img.bin"]?.lines == [])
    let long = try #require(byPath["long.txt"])
    #expect(long.added == 5 && long.lines.count == 4 && long.hiddenLines == 2)
    #expect(d.uncommitted.added == 3 + 2 + 5)
    #expect(d.uncommitted.files.isEmpty)  // tower-cli's uncommitted_files stays tracked files only

    #expect(try FileManager.default.attributesOfItem(atPath: index)[.modificationDate] as? Date == stamp)
    #expect(try sh(dir, ["status", "--porcelain"]) == status)
}

@Test func onlyTheFirstUntrackedFilesAreRead() throws {
    let dir = try fixture()
    for i in 0..<(newFileLimit + 5) { try write(dir, String(format: "n%04d.txt", i), "\(i)\n") }
    try write(dir, "big.txt", String(repeating: "a", count: newFileByteLimit + 1))
    let d = try result(dir)
    #expect(d.uncommitted.untracked.count == newFileLimit + 6)
    // only the first paths are looked at: the oversized one takes a slot and stays a path
    #expect(d.uncommitted.newFiles.map(\.path) == d.uncommitted.untracked.prefix(newFileLimit).filter { $0 != "big.txt" })
}

@Test func crlfUntrackedFilesSplitLikeTrackedOnes() throws {
    let dir = try fixture()
    try write(dir, "crlf.txt", "a\r\nb\r\nc\r\n")
    try write(dir, "tail.txt", "a\r\nb")
    let d = try result(dir)
    let byPath = Dictionary(uniqueKeysWithValues: d.uncommitted.newFiles.map { ($0.path, $0) })
    #expect(byPath["crlf.txt"]?.added == 3)
    #expect(byPath["crlf.txt"]?.lines.dropFirst().map(\.text) == ["a\r", "b\r", "c\r"])  // as the tracked parser keeps them
    #expect(byPath["tail.txt"]?.lines.dropFirst().map(\.text) == ["a\r", "b"])
}

@Test func aRewrittenUntrackedFileIsReadAgain() throws {
    let dir = try fixture()
    try write(dir, "n.txt", "one\n")
    #expect(try result(dir).uncommitted.newFiles.first?.lines.last?.text == "one")
    try write(dir, "n.txt", "one\ntwo\n")
    #expect(try result(dir).uncommitted.newFiles.first?.lines.last?.text == "two")
}

// MARK: - Scope (T49)

/// A repo on `feature` with a committed, an uncommitted and an untracked change in `a/`, in `odd`, and at the root.
private func scopedFixture(odd: String = "b") throws -> String {
    let dir = try fixture()
    for d in ["a", odd] {
        try FileManager.default.createDirectory(atPath: "\(dir)/\(d)", withIntermediateDirectories: true)
        try write(dir, "\(d)/kept.txt", "1\n")
        try write(dir, "\(d)/edited.txt", "1\n")
    }
    try sh(dir, ["add", "-A"])
    try sh(dir, ["commit", "-q", "-m", "dirs"])
    try sh(dir, ["switch", "-q", "-c", "feature"])
    for d in ["a", odd] { try commit(dir, "\(d)/kept.txt", "1\n2\n") }
    try commit(dir, "a.txt", "1\n2\nTHREE\n4\n5\n")
    for d in ["a", odd] {
        try write(dir, "\(d)/edited.txt", "1\n2\n")
        try write(dir, "\(d)/new.txt", "n\n")
    }
    try write(dir, "b.txt", "x\ny\nz\n")
    try write(dir, "n.txt", "untracked\n")
    return dir
}

private func paths(_ d: WorkspaceDiff) -> [String] {
    ((d.committed?.files ?? []) + d.uncommitted.files + d.uncommitted.newFiles).map(\.path) + d.uncommitted.untracked
}

@Test func aSubfolderSeesOnlyItsOwnChangesWithRepoPaths() throws {
    let dir = try scopedFixture()
    let d = try result("\(dir)/a")
    #expect(d.toplevel == dir && d.scope == "a")
    #expect(d.committed?.files.map(\.path) == ["a/kept.txt"])
    #expect(d.uncommitted.files.map(\.path) == ["a/edited.txt"])
    #expect(d.uncommitted.untracked == ["a/new.txt"])
    #expect(d.uncommitted.newFiles.map(\.path) == ["a/new.txt"])
    #expect(try result("\(dir)/a/").scope == "a")
}

@Test func theRepoRootSeesEverything() throws {
    let dir = try scopedFixture()
    let d = try result(dir)
    #expect(d.scope == "")
    #expect(d.committed?.files.map(\.path) == ["a.txt", "a/kept.txt", "b/kept.txt"])
    #expect(d.uncommitted.files.map(\.path) == ["a/edited.txt", "b.txt", "b/edited.txt"])
    #expect(d.uncommitted.untracked.sorted() == ["a/new.txt", "b/new.txt", "n.txt"])
}

@Test func aFolderWithSpacesHangulAndPathspecMagicIsTakenLiterally() throws {
    let odd = ":(glob)b *한글"
    let dir = try scopedFixture(odd: odd)
    let d = try result("\(dir)/\(odd)")
    #expect(d.scope == odd)
    #expect(paths(d).sorted() == ["\(odd)/edited.txt", "\(odd)/kept.txt", "\(odd)/new.txt", "\(odd)/new.txt"])
}

/// A rename across the scope's edge is a delete inside the old folder and an add inside the new one.
@Test func aRenameOutOfTheFolderIsADeleteThereAndAnAddInTheOther() throws {
    let dir = try scopedFixture()
    try sh(dir, ["mv", "a/kept.txt", "b/moved.txt"])
    let a = try #require(try result("\(dir)/a").uncommitted.files.first { $0.path == "a/kept.txt" })
    #expect(a.removed == 2 && a.added == 0)
    let b = try #require(try result("\(dir)/b").uncommitted.files.first { $0.path == "b/moved.txt" })
    #expect(b.added == 2 && b.removed == 0)
    let root = try result(dir).uncommitted.files.map(\.path)
    #expect(root.contains("b/moved.txt") && !root.contains("a/kept.txt"))  // the root still sees one rename
}

@Test func twoFoldersOfOneRepoNeverMix() throws {
    let dir = try scopedFixture()
    for _ in 0..<2 {
        #expect(paths(try result("\(dir)/a")) == ["a/kept.txt", "a/edited.txt", "a/new.txt", "a/new.txt"])
        #expect(paths(try result("\(dir)/b")) == ["b/kept.txt", "b/edited.txt", "b/new.txt", "b/new.txt"])
    }
}

private func sections(_ dir: String) throws -> DiffTotal {
    let d = try result(dir)
    return DiffTotal(added: (d.committed?.added ?? 0) + d.uncommitted.added, removed: (d.committed?.removed ?? 0) + d.uncommitted.removed)
}

@Test func theTotalOfCommittedChangesAlone() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "a.txt", "1\n2\nTHREE\n4\n5\n")
    try commit(dir, "c.txt", "new\n")
    #expect(diffTotal(at: dir) == DiffTotal(added: 2, removed: 1))
    #expect(try sections(dir) == DiffTotal(added: 2, removed: 1))
}

@Test func theTotalOfUncommittedChangesAlone() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try write(dir, "b.txt", "x\nz\n")
    try write(dir, "staged.txt", "s\n")
    try sh(dir, ["add", "staged.txt"])
    #expect(diffTotal(at: dir) == DiffTotal(added: 2, removed: 1))
    #expect(try sections(dir) == DiffTotal(added: 2, removed: 1))
}

@Test func theTotalAddsCommittedUncommittedAndUntrackedLines() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "a.txt", "1\n2\nTHREE\n4\n5\n")
    try write(dir, "a.txt", "1\n2\nthree\n4\n")
    try write(dir, "n.txt", "u1\nu2\nu3\n")
    try Data([0, 1, 2, 0xff, 0]).write(to: URL(fileURLWithPath: "\(dir)/img.bin"))
    #expect(diffTotal(at: dir) == DiffTotal(added: 1 + 1 + 3, removed: 1 + 2))
    #expect(try sections(dir) == diffTotal(at: dir))
}

/// T58: a branch stacked on another worker's unmerged branch counts its own lines from its task's start commit.
@Test func aTaskBaseCountsOnlyTheStackedBranchsOwnLines() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "parent"])
    try commit(dir, "p.txt", "p1\np2\np3\n")
    let parentTip = try sh(dir, ["rev-parse", "HEAD"])
    try sh(dir, ["switch", "-q", "-c", "child"])
    try commit(dir, "c.txt", "c1\n")
    try write(dir, "b.txt", "x\n")
    try write(dir, "n.txt", "u1\nu2\n")
    let own = DiffTotal(added: 1 + 2, removed: 1)
    #expect(diffTotal(at: dir, taskBase: parentTip) == own)
    #expect(diffTotal(at: dir, taskBase: String(parentTip.prefix(7))) == own, "an abbreviated sha resolves too")
    let fromMain = DiffTotal(added: 3 + 1 + 2, removed: 1)
    #expect(diffTotal(at: dir) == fromMain)
    #expect(diffTotal(at: dir, taskBase: nil) == fromMain)
    #expect(diffTotal(at: dir, taskBase: "") == fromMain)
    #expect(diffTotal(at: dir, taskBase: "0123456789abcdef0123456789abcdef01234567") == fromMain, "a commit not in the repo")
    #expect(diffTotal(at: dir, taskBase: "--output=\(dir)/x") == fromMain, "an option-like base is a revision git cannot find")
    #expect(!FileManager.default.fileExists(atPath: "\(dir)/x"))
}

@Test func theTotalOfAnUnchangedWorkspaceIsEmptyAndOfAFolderOutsideGitIsNone() throws {
    let dir = try fixture()
    #expect(diffTotal(at: dir) == DiffTotal())
    #expect(diffTotal(at: dir)?.isEmpty == true)
    #expect(diffTotal(at: try fixture(repo: false)) == nil)
    #expect(diffTotal(at: "\(dir)/missing") == nil)
}

@Test func theTotalIsOfTheFolderAndOfThePickedBase() throws {
    let dir = try scopedFixture()
    #expect(try sections("\(dir)/a") == diffTotal(at: "\(dir)/a"))
    #expect(diffTotal(at: "\(dir)/a") != diffTotal(at: dir))

    let repo = try fixture()
    try sh(repo, ["switch", "-q", "-c", "mid"])
    try commit(repo, "m.txt", "m\n")
    try sh(repo, ["switch", "-q", "-c", "feature"])
    try commit(repo, "f.txt", "f1\nf2\n")
    #expect(diffTotal(at: repo) == DiffTotal(added: 3, removed: 0))
    #expect(diffTotal(at: repo, pins: [repo: "mid"]) == DiffTotal(added: 2, removed: 0))
}

// MARK: - A landing's files and their content at a commit (G4 W2, T18)

@Test func theFilesTwoCommitsDifferInByStatus() throws {
    let dir = try fixture()
    let base = try sh(dir, ["rev-parse", "HEAD"])
    try sh(dir, ["mv", "b.txt", "moved.txt"])
    try write(dir, "a.txt", "1\n2\nTHREE\n4\n5\n")
    try write(dir, "new file.txt", "n\n")
    try sh(dir, ["add", "-A"])
    try sh(dir, ["commit", "-q", "-m", "change"])
    let head = try sh(dir, ["rev-parse", "HEAD"])
    try commit(dir, "gone.txt", "g\n")
    let withGone = try sh(dir, ["rev-parse", "HEAD"])
    try sh(dir, ["rm", "-q", "gone.txt"])
    try sh(dir, ["commit", "-q", "-m", "rm"])

    #expect(diffFiles(dir: dir, base: base, head: head) == [
        ChangedFile(status: .modified, path: "a.txt", oldPath: nil),
        ChangedFile(status: .renamed, path: "moved.txt", oldPath: "b.txt"),
        ChangedFile(status: .added, path: "new file.txt", oldPath: nil),
    ])
    #expect(diffFiles(dir: dir, base: withGone, head: "HEAD") == [ChangedFile(status: .deleted, path: "gone.txt", oldPath: nil)])
    #expect(diffFiles(dir: dir, base: head, head: head) == [])
    #expect(diffFiles(dir: dir, base: "nosuchrev", head: head) == nil)
    // a revision that looks like an option is a revision git cannot find, never an option
    #expect(diffFiles(dir: dir, base: "--output=\(dir)/x", head: head) == nil)
    #expect(!FileManager.default.fileExists(atPath: "\(dir)/x"))
}

@Test func aFileAsACommitHoldsIt() throws {
    let dir = try fixture()
    let base = try sh(dir, ["rev-parse", "HEAD~1"])
    try commit(dir, "a.txt", "changed\n")
    #expect(fileAt(dir: dir, rev: base, path: "a.txt") == .text("1\n2\n3\n4\n5\n"))
    #expect(fileAt(dir: dir, rev: "HEAD", path: "a.txt") == .text("changed\n"))
    #expect(fileAt(dir: dir, rev: base, path: "b.txt") == .missing)  // added after base
    #expect(fileAt(dir: dir, rev: "nosuchrev", path: "a.txt") == .missing)
    try FileManager.default.createDirectory(atPath: "\(dir)/sub", withIntermediateDirectories: true)
    try commit(dir, "sub/c.txt", "c\n")
    #expect(fileAt(dir: dir, rev: "HEAD", path: "sub") == .missing)  // a tree is no file
    try Data([0x61, 0x00, 0x62]).write(to: URL(fileURLWithPath: "\(dir)/bin.dat"))
    try sh(dir, ["add", "-A"])
    try sh(dir, ["commit", "-q", "-m", "bin"])
    #expect(fileAt(dir: dir, rev: "HEAD", path: "bin.dat") == .binary)
    #expect(fileAt(dir: dir, rev: "--output=\(dir)/y", path: "a.txt") == .missing)
    #expect(!FileManager.default.fileExists(atPath: "\(dir)/y"))
}

@Test func aFolderOutsideGitListsItsFilesWithoutHiddenOnesUpToALimit() throws {
    let dir = try fixture(repo: false)
    try FileManager.default.createDirectory(atPath: dir + "/src/deep", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: dir + "/.cache", withIntermediateDirectories: true)
    try write(dir, "a.txt", "1\n")
    try write(dir, "src/deep/b.swift", "2\n")
    try write(dir, ".env", "secret\n")
    try write(dir, ".cache/c", "3\n")
    #expect(Set(folderFiles(at: dir).paths) == ["a.txt", "src/deep/b.swift"])
    #expect(!folderFiles(at: dir).truncated)
    let one = folderFiles(at: dir, limit: 1)
    #expect(one.paths.count == 1 && one.truncated)
    let d = plainFolderDiff(at: dir)
    #expect(d.toplevel == dir && d.committed == nil && d.uncommitted.files.isEmpty)
}

/// T132: node_modules past the limit pushed the source files out of the tree; the walk does not enter such folders.
@Test func aFolderOutsideGitSkipsDependencyAndBuildFolders() throws {
    let dir = try fixture(repo: false)
    for heavy in ["node_modules/pkg", "build", "dist", "target", "DerivedData", "app/node_modules"] {
        try FileManager.default.createDirectory(atPath: dir + "/" + heavy, withIntermediateDirectories: true)
        for i in 0..<3 { try write(dir, "\(heavy)/f\(i).js", "x\n") }
    }
    try FileManager.default.createDirectory(atPath: dir + "/src", withIntermediateDirectories: true)
    try write(dir, "src/main.ts", "1\n")
    try write(dir, "app/index.ts", "2\n")
    try write(dir, "src/build", "a script, not a folder\n")
    let listed = folderFiles(at: dir, limit: 5)
    #expect(Set(listed.paths) == ["src/main.ts", "app/index.ts", "src/build"])
    #expect(!listed.truncated)
}

@Test func aFolderReachedThroughALinkListsItsFilesFromItself() throws {
    let dir = try fixture(repo: false)
    try write(dir, "a.txt", "1\n")
    let link = FileManager.default.temporaryDirectory.appending(path: "link-\(UUID().uuidString)").path
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: dir)
    #expect(folderFiles(at: link).paths == ["a.txt"])
}

// MARK: - A git that fails is no empty diff

private func removeObject(_ dir: String, _ rev: String) throws {
    let sha = try sh(dir, ["rev-parse", rev])
    try FileManager.default.removeItem(atPath: "\(dir)/.git/objects/\(sha.prefix(2))/\(sha.dropFirst(2))")
}

@Test func aSectionGitCannotReadSaysWhyAndKeepsWhatItDidRead() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "a.txt", "changed\n")
    try write(dir, "n.txt", "new\n")
    try removeObject(dir, "HEAD^{tree}")
    let d = try result(dir)
    #expect(d.committed?.failure?.contains("git diff") == true)
    #expect(d.uncommitted.failure?.contains("bad tree object HEAD") == true, "\(d.uncommitted.failure ?? "no failure")")
    #expect(d.uncommitted.untracked == ["n.txt"])
    #expect(diffTotal(at: dir) == nil, "a count of what git could not read is no count")
}

@Test func aFailureInOneSectionLeavesTheOtherAsItIs() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "a.txt", "changed\n")
    try write(dir, ".git/index", "junk")
    let d = try result(dir)
    #expect(d.committed?.failure == nil)
    #expect(d.committed?.files.map(\.path) == ["a.txt"])
    #expect(d.uncommitted.failure?.contains("index") == true)
}

@Test func aBaseGitCannotLookUpIsNotAMissingBase() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try commit(dir, "a.txt", "one\n")
    try commit(dir, "a.txt", "two\n")
    try removeObject(dir, "HEAD~1")
    try write(dir, "b.txt", "changed\n")
    let d = try result(dir)
    guard case .failed(let why) = d.base else { return #expect(Bool(false), "\(d.base)") }
    #expect(why.contains("git merge-base"))
    #expect(d.committed?.failure == why)
    #expect(d.uncommitted.failure == nil && d.uncommitted.files.map(\.path) == ["b.txt"])
}

@Test func aRepositoryGitCannotOpenIsAFailureAndAFolderWithoutOneIsNot() throws {
    let dir = try fixture()
    let tree = "\(dir)-tree"
    try sh(dir, ["worktree", "add", "-q", tree])
    try FileManager.default.moveItem(atPath: dir, toPath: "\(dir)-moved")
    for folder in [tree, "\(tree)/gone"] {
        guard case .failed(let why) = workspaceDiff(at: folder, pinnedBase: nil) else { Issue.record("\(folder)"); continue }
        #expect(why.contains("fatal: "))
    }
    #expect(diffTotal(at: tree) == nil)
    // git passes over a .git folder with no repository in it
    let plain = try fixture(repo: false)
    try FileManager.default.createDirectory(atPath: "\(plain)/.git", withIntermediateDirectories: true)
    #expect(workspaceDiff(at: plain, pinnedBase: nil) == .notARepo)
}

@Test func aRepositoryWithoutACommitShowsItsStagedFiles() throws {
    let dir = try fixture(repo: false)
    try sh(dir, ["init", "-q", "-b", "main"])
    #expect(try result(dir).uncommitted == DiffSection(files: [], untracked: []))
    try write(dir, "s.txt", "1\n2\n")
    try sh(dir, ["add", "-A"])
    let d = try result(dir)
    #expect(d.base == .none && d.committed == nil)
    #expect(d.uncommitted.failure == nil && d.uncommitted.files.map(\.path) == ["s.txt"])
    #expect(diffTotal(at: dir) == DiffTotal(added: 2, removed: 0))
}

@Test func aBranchWithoutACommitBesideOthersIsNoFailure() throws {
    let dir = try fixture()
    try sh(dir, ["switch", "-q", "--orphan", "fresh"])
    try write(dir, "s.txt", "1\n")
    try sh(dir, ["add", "-A"])
    let d = try result(dir)
    #expect(d.base == .none && d.committed == nil)
    #expect(d.uncommitted.failure == nil && d.uncommitted.files.map(\.path) == ["s.txt"])
}

@Test(arguments: ["garbage\n", ""]) func aBrokenBranchIsNotABranchWithoutACommit(ref: String) throws {
    // the only branch, and one beside a branch that can be the base
    for other in [false, true] {
        let dir = try fixture()
        if other { try sh(dir, ["switch", "-q", "-c", "feature"]) }
        try write(dir, "n.txt", "new\n")
        try write(dir, ".git/refs/heads/\(other ? "feature" : "main")", ref)
        let d = try result(dir)
        #expect(d.uncommitted.failure?.contains("HEAD") == true && d.uncommitted.files.isEmpty, "\(d.uncommitted)")
        #expect(d.uncommitted.untracked == ["n.txt"])
        #expect(diffTotal(at: dir) == nil)
        guard other else { continue }
        guard case .failed(let why) = d.base else { Issue.record("\(d.base)"); continue }
        #expect(d.uncommitted.failure == why && d.committed?.failure == why)
    }
}

@Test func aGitStoppedAtItsTimeLimitSaysSo() {
    func why(_ status: Int32, _ stderr: String = "") -> String? {
        gitFailure(.diff, CommandResult(status: status, stdout: "", stderr: stderr))?.description
    }
    #expect(why(0) == nil)
    #expect(why(SIGTERM)?.contains("20초") == true)
    #expect(why(SIGKILL)?.contains("20초") == true)
    #expect(why(128, "fatal: one\nhint: two\n") == "git diff 실패: fatal: one")
    #expect(why(3) == "git diff 실패: 종료 코드 3")
}

// MARK: - A repository's own programs never run

/// A script in `dir` that leaves a mark when it runs, and the mark's path.
private func marker(_ dir: String, _ name: String, prints: String = "") throws -> (script: String, mark: String) {
    let (script, mark) = ("\(dir)/.git/\(name).sh", "\(dir)/.git/\(name).ran")
    try "#!/bin/sh\n: > '\(mark)'\n\(prints)\n".write(toFile: script, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script)
    return (script, mark)
}

@Test func readingADiffNeverRunsTheRepositorysFileMonitor() throws {
    let dir = try fixture()
    let monitor = try marker(dir, "fsmonitor")
    try sh(dir, ["config", "core.fsmonitor", monitor.script])
    try write(dir, "b.txt", "changed\n")
    try write(dir, "n.txt", "new\n")
    let d = try result(dir)
    #expect(d.uncommitted.files.map(\.path) == ["b.txt"] && d.uncommitted.untracked == ["n.txt"])
    #expect(!FileManager.default.fileExists(atPath: monitor.mark), "the repository's file monitor ran")
}

@Test func aBareRepositoryInsideAFolderIsNotOpened() throws {
    let dir = try fixture()
    try sh(dir, ["init", "-q", "--bare", "\(dir)/assets"])
    // what a checked-in bare repository can say of itself: a work tree, and with it programs of its own
    try sh("\(dir)/assets", ["config", "core.bare", "false"])
    try sh("\(dir)/assets", ["config", "core.worktree", "\(dir)/assets"])
    guard case .failed(let why) = workspaceDiff(at: "\(dir)/assets", pinnedBase: nil) else {
        return #expect(Bool(false), "the bare repository was opened")
    }
    #expect(why.contains("safe.bareRepository"))
}

@Test func comparingABufferRunsNoExternalDiff() throws {
    let dir = try fixture()
    let (external, conv) = (try marker(dir, "external"), try marker(dir, "textconv", prints: "echo same"))
    try sh(dir, ["config", "diff.external", external.script])
    try sh(dir, ["config", "diff.shown.textconv", conv.script])
    try write(dir, ".gitattributes", "*.txt diff=shown\n")
    let d = try #require(bufferDiff(path: "\(dir)/b.txt", text: "x\nY\n"))
    #expect(d.added == 1 && d.removed == 1)
    #expect(!FileManager.default.fileExists(atPath: external.mark), "the external diff ran")
    #expect(!FileManager.default.fileExists(atPath: conv.mark), "the text converter ran")
}

// MARK: - What happened to a file besides its lines

@Test func renamedDeletedAddedAndModeChangedFilesSayWhatHappened() throws {
    let dir = try fixture()
    for f in ["moved.txt", "gone.txt", "run.sh", "both.txt"] { try commit(dir, f, "\(f)\n1\n2\n3\n4\n5\n") }
    try sh(dir, ["switch", "-q", "-c", "feature"])
    try FileManager.default.createDirectory(atPath: "\(dir)/sub", withIntermediateDirectories: true)
    try sh(dir, ["mv", "moved.txt", "sub/한 글.txt"])
    try sh(dir, ["rm", "-q", "gone.txt"])
    try sh(dir, ["mv", "both.txt", "both2.txt"])
    for f in ["run.sh", "both2.txt"] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(dir)/\(f)") }
    try write(dir, "empty.txt", "")
    try write(dir, "a.txt", "changed\n")
    try sh(dir, ["add", "-A"])
    try sh(dir, ["commit", "-q", "-m", "all"])
    try write(dir, "n.txt", "new\n")

    let d = try result(dir)
    let files = Dictionary(uniqueKeysWithValues: try #require(d.committed).files.map { ($0.path, $0) })
    let executable = FileDiff.ModeChange(old: "100644", new: "100755")
    #expect(files["sub/한 글.txt"]?.change == .renamed(from: "moved.txt") && files["sub/한 글.txt"]?.modeChange == nil)
    #expect(files["gone.txt"]?.change == .deleted && files["gone.txt"]?.removed == 6)
    #expect(files["run.sh"]?.change == .modified && files["run.sh"]?.modeChange == executable)
    #expect(files["both2.txt"]?.change == .renamed(from: "both.txt") && files["both2.txt"]?.modeChange == executable)
    #expect(files["empty.txt"]?.change == .added)
    #expect(files["a.txt"]?.change == .modified && files["a.txt"]?.modeChange == nil)
    #expect(d.uncommitted.newFiles.map(\.change) == [.added])
}

/// A changed line that reads like one of git's headers is a line.
@Test func aLineThatReadsLikeAHeaderIsNotOne() {
    let files = parseUnifiedDiff("""
    diff --git a/a b/a
    index 111..222 100644
    --- a/a
    +++ b/a
    @@ -1,2 +1,2 @@
     deleted file mode 100644
    -x
    +rename from b
    """)
    #expect(files.count == 1 && files[0].change == .modified && files[0].lines.count == 4)
}
