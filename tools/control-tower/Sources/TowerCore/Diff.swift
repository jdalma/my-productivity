import Foundation

// A workspace's changes against its base branch: committed (`<base>...HEAD`) and uncommitted
// (`git diff HEAD` plus untracked files, read as all-added diffs). Read-only: git runs only through `git(_:_:in:)`.

/// The only git subcommands TowerCore may run. Read-only by construction.
enum GitRead: String, CaseIterable {
    case diff, lsFiles = "ls-files", mergeBase = "merge-base", revParse = "rev-parse"
    case symbolicRef = "symbolic-ref", forEachRef = "for-each-ref"
    /// The uncommitted diff. Porcelain `git diff HEAD` refreshes and rewrites the index
    /// even under `--no-optional-locks`; this plumbing command never does.
    case diffIndex = "diff-index"
    /// A task's commits since its start commit (T128).
    case log
    /// A file as a commit holds it (`<rev>:<path>`), for a landing's diff and a finding's `<commit>:path` (G4 W1, W2).
    case show
    /// The text search of a worktree (G4 I10): reads the work tree, writes nothing.
    case grep
}

/// `-C dir` with the argument list as argv elements, never a shell. `--no-optional-locks` keeps
/// a status-like read from taking the index lock.
func git(_ cmd: GitRead, _ args: [String], in dir: String, maxOutput: Int? = nil, input: Data? = nil) throws -> CommandResult {
    try runCommand(["git", "--no-optional-locks", "-C", dir, cmd.rawValue] + args,
                   timeout: gitTimeLimit, env: gitEnvironment, input: input, maxOutput: maxOutput)
}

private let gitTimeLimit: TimeInterval = 20

/// Settings go through the environment, so argv has no config flag. They win over the repository's own, which is
/// another's input: a worker or a checked-in bare repository could name a program there for every refresh to run.
private let gitEnvironment: [String: String] = {
    let settings = [
        ("core.quotepath", "off"),  // paths unescaped
        ("core.fsmonitor", "false"),
        ("safe.bareRepository", "explicit"),
    ]
    var env = ["GIT_OPTIONAL_LOCKS": "0", "GIT_CONFIG_COUNT": "\(settings.count)"]
    for (i, (key, value)) in settings.enumerated() {
        env["GIT_CONFIG_KEY_\(i)"] = key
        env["GIT_CONFIG_VALUE_\(i)"] = value
    }
    return env
}()

/// The file at `path` on disk against `text`, an editor's buffer that is not saved (G4 I7, the banner's 비교): the
/// disk's lines removed, the buffer's added. `git diff --no-index` reads the text from its standard input and writes
/// nothing. No lines when the two are the same; nil when git fails.
public func bufferDiff(path: String, text: String) -> FileDiff? {
    let url = URL(fileURLWithPath: path)
    let name = url.lastPathComponent
    // 0: the same, 1: they differ
    guard let r = try? git(.diff, ["--no-index", "--no-color", "--no-ext-diff", "--no-textconv", "--", name, "-"], in: url.deletingLastPathComponent().path, input: Data(text.utf8)),
          r.status == 0 || r.status == 1 else { return nil }
    var file = parseUnifiedDiff(r.stdout).first ?? FileDiff(path: name, added: 0, removed: 0, binary: false, lines: [])
    file.path = name
    return file
}

/// Why `r` is no answer, as the app shows it; nil for a run that succeeded.
func gitFailure(_ cmd: GitRead, _ r: CommandResult) -> CommandError? {
    switch r.status {
    case 0: nil
    // the signals `runCommand` ends a child with at its time limit; git's own exit statuses are others
    case SIGTERM, SIGKILL: CommandError(description: "git \(cmd.rawValue) 실패: \(Int(gitTimeLimit))초 안에 끝나지 않음")
    default:
        CommandError(description: "git \(cmd.rawValue) 실패: "
            + (r.stderr.split(separator: "\n").first.map { String($0.prefix(300)) } ?? "종료 코드 \(r.status)"))
    }
}

/// Stdout of a successful run; throws why there is none.
private func read(_ cmd: GitRead, _ args: [String], in dir: String) throws -> String {
    let r = try git(cmd, args, in: dir)
    if let failure = gitFailure(cmd, r) { throw failure }
    return r.stdout
}

/// `read` for a lookup, which exits 1 when what it looks for is not there: nil then.
private func lookUp(_ cmd: GitRead, _ args: [String], in dir: String) throws -> String? {
    let r = try git(cmd, args, in: dir)
    if r.status == 1 { return nil }
    if let failure = gitFailure(cmd, r) { throw failure }
    return r.stdout
}

/// Stdout of a successful run; nil when git is missing or exits non-zero.
func out(_ cmd: GitRead, _ args: [String], in dir: String) -> String? {
    guard let r = try? git(cmd, args, in: dir), r.status == 0 else { return nil }
    return r.stdout
}

public struct DiffLine: Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case hunk, context, added, removed }
    public var kind: Kind
    public var old: Int?
    public var new: Int?
    /// The line without its `+`/`-`/space marker; the whole `@@ … @@` header for a hunk.
    public var text: String
    /// Character offsets of `text` that differ from the paired line, computed once at parse time (WordDiff.swift).
    public var changes: [Range<Int>] = []
    /// Syntax colors, filled after parsing by `highlightedLines` (Syntax.swift).
    public var syntax: [SyntaxSpan] = []
}

public struct FileDiff: Hashable, Sendable {
    /// What happened to the file besides its lines.
    public enum Change: Hashable, Sendable {
        case modified, added, deleted
        case renamed(from: String)
    }

    /// Its git mode before and after, "100644" and "100755".
    public struct ModeChange: Hashable, Sendable {
        public var old: String
        public var new: String
    }

    public var path: String
    public var added: Int
    public var removed: Int
    public var binary: Bool
    public var lines: [DiffLine]
    /// Lines past the per-file limit, left out of `lines`.
    public var hiddenLines = 0
    /// The side-by-side rows of `lines`, computed with the word changes from the same pairs.
    public var split: [SplitRow] = []
    public var change = Change.modified
    /// nil when the mode stayed as it was.
    public var modeChange: ModeChange?
}

public struct DiffSection: Hashable, Sendable {
    public var files: [FileDiff]
    public var untracked: [String]
    /// Untracked files read as all-added diffs, in `untracked` order. A path without one here (a symlink,
    /// an unreadable or oversized file, or one past `newFileLimit`) shows as a path only.
    public var newFiles: [FileDiff] = []
    /// Why git could not read the section or a part of it: it then holds only what git did read. nil when git read it all.
    public var failure: String?
    /// Counts untracked lines too, as `git diff` does after `git add -N`.
    public var added: Int { (files + newFiles).reduce(0) { $0 + $1.added } }
    public var removed: Int { files.reduce(0) { $0 + $1.removed } }
}

public enum BaseChoice: Hashable, Sendable {
    case resolved(ref: String, mergeBase: String)
    /// The pinned base no longer exists. Never replaced by another base.
    case pinnedMissing(String)
    /// git failed while looking for the base: why.
    case failed(String)
    case none
}

public struct WorkspaceDiff: Hashable, Sendable {
    public var toplevel: String
    /// The folder the diff is limited to, relative to `toplevel` without a trailing slash; "" for the whole repo.
    public var scope: String = ""
    public var base: BaseChoice
    /// nil without a base; when git failed to look for one, a section that says so.
    public var committed: DiffSection?
    public var uncommitted: DiffSection
}

public enum WorkspaceDiffResult: Hashable, Sendable {
    case notARepo
    /// git could not open the repository the folder is in: why.
    case failed(String)
    case diff(WorkspaceDiff)
}

/// A workspace's added and removed lines against its base: the committed and the uncommitted sections of
/// `workspaceDiff` added up. A line committed and then changed again counts in both.
public struct DiffTotal: Hashable, Sendable {
    public var added: Int
    public var removed: Int

    public init(added: Int = 0, removed: Int = 0) {
        self.added = added
        self.removed = removed
    }

    public var isEmpty: Bool { added == 0 && removed == 0 }
}

// MARK: - Entry points

public func repoToplevel(at path: String) -> String? {
    out(.revParse, ["--show-toplevel"], in: path)?.trimmed.nonEmpty
}

private struct Workspace {
    var top: String
    var scope: String
    var base: BaseChoice
    /// literal: a folder named with `*`, `:(`, spaces or Hangul is the folder itself
    var spec: [String] { scope.isEmpty ? [] : [":(literal)\(scope)/"] }

    init(at path: String, pinnedBase: (_ toplevel: String) -> String?) throws {
        let lines = try read(.revParse, ["--show-toplevel", "--show-prefix"], in: path).split(separator: "\n", omittingEmptySubsequences: false)
        top = String(lines[0])
        scope = String(lines.dropFirst().first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        do { base = try resolveBase(top: top, pinned: pinnedBase(top)) } catch {
            base = headFailure(error, top).map { .failed("\($0)") } ?? .none
        }
    }

    enum Output { case patch, lineCounts }

    /// The sections' raw diffs; `committed` is nil without a base.
    func text(_ output: Output) -> (committed: Result<String, any Error>?, uncommitted: Result<String, any Error>) {
        let counts = output == .lineCounts
        var committed: Result<String, any Error>?
        switch base {
        case .resolved(let ref, _): committed = Result { try diffText(.diff, (counts ? ["--numstat"] : []) + ["\(ref)...HEAD"], spec, top) }
        case .failed(let why): committed = .failure(CommandError(description: why))
        case .pinnedMissing, .none: break
        }
        func uncommitted(from rev: String) -> Result<String, any Error> {
            Result { try diffText(.diffIndex, [counts ? "--numstat" : "-p", rev], spec, top) }
        }
        let head = uncommitted(from: "HEAD")
        guard case .failure(let error) = head else { return (committed, head) }
        return (committed, headFailure(error, top).map { .failure($0) } ?? uncommitted(from: emptyTree))
    }

    func untracked() throws -> [String] {
        try read(.lsFiles, ["--others", "--exclude-standard", "-z", "--"] + spec, in: top).split(separator: "\0").map(String.init)
    }
}

/// The tree without files, which git knows in every SHA-1 repository.
private let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

/// Why git failed with `error` on a command that reads HEAD; nil when HEAD names a branch without a commit, as after
/// `git init`: git fails there, and nothing is wrong.
private func headFailure(_ error: any Error, _ top: String) -> (any Error)? {
    guard (try? git(.revParse, ["--verify", "--quiet", "HEAD"], in: top))?.status == 1 else { return error }
    // 1 also when the branch's ref is broken; `symbolic-ref` fails only then
    guard out(.symbolicRef, ["--quiet", "HEAD"], in: top) == nil else { return nil }
    return CommandError(description: "HEAD가 가리키는 브랜치의 ref가 깨졌거나 읽을 수 없음")
}

/// Whether a repository is at `path` or above it by its files: git then failed to open one, it did not miss one.
private func hasRepository(at path: String) -> Bool {
    // a missing folder has no real path, and above a ".." left in one the walk never reaches "/"
    var folder = URL(fileURLWithPath: realPath(path) ?? path).standardizedFileURL
    while true {
        let git = folder.appending(path: ".git").path
        var isFolder: ObjCBool = false
        // a worktree's .git is a file; a .git folder without a HEAD is no repository, and git looks above it
        if FileManager.default.fileExists(atPath: git, isDirectory: &isFolder),
           !isFolder.boolValue || FileManager.default.fileExists(atPath: git + "/HEAD") { return true }
        if folder.path == "/" { return false }
        folder.deleteLastPathComponent()
    }
}

public let defaultFileLineLimit = 2000

/// The line counts of `workspaceDiff` without its diffs; nil outside a git work tree, and when git could not read a
/// part of them. `pins` is the picked base of each repo by toplevel. Untracked files count as the diff window counts
/// them (`NewFileMemo`), a binary file as no lines.
/// `taskBase` (T58), the start commit of the worker's task, counts the committed lines from it instead, when it is a
/// commit there; else the base as without it. It is the board's, another worker's input: it is read after
/// `--end-of-options` and only its full sha reaches the diff.
public func diffTotal(at path: String, pins: [String: String] = [:], taskBase: String? = nil) -> DiffTotal? {
    guard var w = try? Workspace(at: path, pinnedBase: { pins[$0] }) else { return nil }
    if let taskBase, !taskBase.isEmpty,
       let sha = out(.revParse, ["--verify", "--quiet", "--end-of-options", "\(taskBase)^{commit}"], in: w.top)?.trimmed.nonEmpty,
       let base = try? mergeBase(sha, w.top) {
        w.base = .resolved(ref: sha, mergeBase: base)
    }
    let text = w.text(.lineCounts)
    guard let committed = try? text.committed?.get() ?? "", let uncommitted = try? text.uncommitted.get(),
          let untracked = try? w.untracked() else { return nil }
    var total = DiffTotal()
    for line in (committed + uncommitted).split(separator: "\n") {
        let counts = line.split(separator: "\t", maxSplits: 2)
        guard counts.count == 3 else { continue }
        // "-" for a binary file
        total.added += Int(counts[0]) ?? 0
        total.removed += Int(counts[1]) ?? 0
    }
    total.added += newFileMemo.files(top: w.top, paths: untracked, limit: defaultFileLineLimit).reduce(0) { $0 + $1.added }
    return total
}

/// `lineLimit` caps each file on its own: a large file never empties the files after it.
public func workspaceDiff(at path: String, pinnedBase: String?, lineLimit: Int = defaultFileLineLimit) -> WorkspaceDiffResult {
    let w: Workspace
    do { w = try Workspace(at: path, pinnedBase: { _ in pinnedBase }) } catch {
        // "false": git opened the repository and the folder is no work tree of it, as one around a bare repository
        let noWorkTree = out(.revParse, ["--is-inside-work-tree"], in: path)?.trimmed == "false"
        return hasRepository(at: path) && !noWorkTree ? .failed("\(error)") : .notARepo
    }
    func section(_ slot: ParseMemo.Slot, _ text: Result<String, any Error>) -> DiffSection {
        switch text {
        case .success(let text): DiffSection(files: parseMemo.files(slot, text, lineLimit), untracked: [])
        case .failure(let why): DiffSection(files: [], untracked: [], failure: "\(why)")
        }
    }
    let text = w.text(.patch)
    var uncommitted = section(.uncommitted, text.uncommitted)
    do {
        uncommitted.untracked = try w.untracked()
        uncommitted.newFiles = newFileMemo.files(top: w.top, paths: uncommitted.untracked, limit: lineLimit)
    } catch {
        uncommitted.failure = uncommitted.failure ?? "\(error)"
    }
    return .diff(WorkspaceDiff(toplevel: w.top, scope: w.scope, base: w.base,
                               committed: text.committed.map { section(.committed, $0) }, uncommitted: uncommitted))
}

/// Local heads and remote-tracking branches, for the base picker. Never `origin/HEAD`.
public func baseCandidates(toplevel: String) -> [String] {
    let refs = (out(.forEachRef, ["--format=%(refname)", "refs/heads", "refs/remotes"], in: toplevel) ?? "")
        .split(separator: "\n").map(String.init)
    return refs.compactMap { ref in
        if let b = ref.stripPrefix("refs/heads/") { return b }
        guard let r = ref.stripPrefix("refs/remotes/"), !r.hasSuffix("/HEAD") else { return nil }
        return r
    }.sorted()
}

/// The files of the diff window's full folder tree: tracked ones (a tracked file deleted from the work tree still
/// listed) and untracked ones git does not ignore, under `scope` ("" for the whole repo), paths from `toplevel`;
/// nil when git fails. An unmerged path, listed once per stage, is listed once.
public func workspaceFiles(toplevel: String, scope: String) -> [String]? {
    let spec = scope.isEmpty ? [] : [":(literal)\(scope)/"]
    guard let z = out(.lsFiles, ["--cached", "--others", "--exclude-standard", "-z", "--"] + spec, in: toplevel) else { return nil }
    var seen = Set<Substring>()
    return z.split(separator: "\0").filter { seen.insert($0).inserted }.map(String.init)
}

/// A folder outside any git repository, as the IDE area's tree reads it: its own top, no base and no changes.
public func plainFolderDiff(at path: String) -> WorkspaceDiff {
    WorkspaceDiff(toplevel: path, base: .none, committed: nil, uncommitted: DiffSection(files: [], untracked: []))
}

/// A folder's files outside git, and whether the walk stopped at its limit before seeing them all.
public struct FolderFiles: Equatable, Sendable {
    public var paths: [String]
    public var truncated: Bool
}

/// Folders of dependencies and build output, which a `.gitignore` would leave out and whose files can outnumber the
/// limit and push the sources out of the tree.
public let folderSkippedNames: Set<String> = ["node_modules", "build", "dist", "target", "DerivedData", "Pods", "venv", "__pycache__"]

public let folderFileLimit = 5000

/// The files under `path`, relative to it, for a folder outside git: hidden files and folders and `folderSkippedNames`
/// are left out, as a `.gitignore` leaves most of them. At most `limit`, so a session started in a home folder does not
/// stall the tree.
public func folderFiles(at path: String, limit: Int = folderFileLimit) -> FolderFiles {
    // the walk does not enter a link to a folder: from the folder itself
    let top = URL(fileURLWithPath: realPath(path) ?? path)
    guard let walk = FileManager.default.enumerator(at: top, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                                                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
        return FolderFiles(paths: [], truncated: false)
    }
    let depth = top.pathComponents.count
    var files: [String] = []
    for case let url as URL in walk {
        let kind = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
        if kind?.isDirectory == true, folderSkippedNames.contains(url.lastPathComponent) {
            walk.skipDescendants()
            continue
        }
        guard kind?.isRegularFile == true else { continue }
        if files.count == limit { return FolderFiles(paths: files, truncated: true) }
        files.append(url.pathComponents.dropFirst(depth).joined(separator: "/"))
    }
    return FolderFiles(paths: files, truncated: false)
}

private extension String {
    func stripPrefix(_ p: String) -> String? { hasPrefix(p) ? String(dropFirst(p.count)) : nil }
}

// MARK: - A landing's files at its commits (G4 W2)

public struct ChangedFile: Hashable, Sendable {
    public enum Status: Hashable, Sendable {
        case added, modified, deleted, renamed, copied, typeChanged
    }
    public var status: Status
    /// The path at `head`; at `base` for a deleted file.
    public var path: String
    /// A renamed or copied file's path at `base`.
    public var oldPath: String?
}

/// The files `head` changes from `base` in `dir`, as `git diff --name-status` lists them (renames found); nil when
/// either is no revision there. Both come after `--end-of-options`: a landing's commits are another worker's input.
public func diffFiles(dir: String, base: String, head: String) -> [ChangedFile]? {
    guard let z = out(.diff, ["--no-ext-diff", "--name-status", "-z", "-M", "--end-of-options", base, head, "--"], in: dir) else { return nil }
    var fields = z.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)[...]
    var files: [ChangedFile] = []
    while let code = fields.popFirst(), let kind = code.first {
        let status: ChangedFile.Status? = switch kind {
        case "A": .added
        case "M": .modified
        case "D": .deleted
        case "R": .renamed
        case "C": .copied
        case "T": .typeChanged
        default: nil
        }
        guard let status else { break }
        if status == .renamed || status == .copied {
            guard let old = fields.popFirst(), let new = fields.popFirst() else { break }
            files.append(ChangedFile(status: status, path: new, oldPath: old))
        } else {
            guard let path = fields.popFirst() else { break }
            files.append(ChangedFile(status: status, path: path, oldPath: nil))
        }
    }
    return files
}

/// A file as a commit holds it.
public enum RevisionFile: Hashable, Sendable {
    /// No such revision, no such path in it, or a folder.
    case missing
    /// A NUL in the first 8000 bytes, as `readWorkingFile` decides.
    case binary
    case text(String)
}

/// `path` (from the repository's top) as `rev` holds it in `dir`. `rev` comes after `--end-of-options`, as in
/// `diffFiles`; `--no-textconv` keeps a repository's own textconv driver from running.
public func fileAt(dir: String, rev: String, path: String) -> RevisionFile {
    let spec = "\(rev):\(path)"
    guard let text = out(.show, ["--no-textconv", "--end-of-options", spec], in: dir) else { return .missing }
    // a folder prints its listing under this header
    // ponytail: a blob whose content starts with the very same header line reads as a folder; cat-file -t if one does
    if text.hasPrefix("tree \(spec)\n\n") { return .missing }
    return text.utf8.prefix(8000).contains(0) ? .binary : .text(text)
}

// MARK: - Base resolution

/// `spec` limits the paths; a rename across its edge is a delete inside it or an add inside it.
private func diffText(_ cmd: GitRead, _ revs: [String], _ spec: [String], _ top: String) throws -> String {
    try read(cmd, ["--no-color", "--no-ext-diff", "--no-textconv", "-M", "--src-prefix=a/", "--dst-prefix=b/"] + revs + ["--"] + spec, in: top)
}

private func hasRef(_ full: String, _ top: String) throws -> Bool {
    try lookUp(.revParse, ["--verify", "--quiet", "\(full)^{commit}"], in: top) != nil
}

private func mergeBase(_ ref: String, _ top: String) throws -> String? {
    try lookUp(.mergeBase, ["HEAD", ref], in: top)?.trimmed.nonEmpty
}

/// Pinned base first and final, exactly the ref that was picked; else origin/HEAD's branch, `main`, `master`.
private func resolveBase(top: String, pinned: String?) throws -> BaseChoice {
    if let pinned {
        guard try hasRef("refs/heads/\(pinned)", top) || hasRef("refs/remotes/\(pinned)", top) else { return .pinnedMissing(pinned) }
        return try mergeBase(pinned, top).map { .resolved(ref: pinned, mergeBase: $0) } ?? .none
    }
    let head = try lookUp(.symbolicRef, ["--quiet", "refs/remotes/origin/HEAD"], in: top)?.trimmed.stripPrefix("refs/remotes/origin/")
    for name in [head, "main", "master"].compactMap({ $0 }) {
        if let b = try pickNamed(name, top) { return b }
    }
    return .none
}

/// A branch name `b` exists as `refs/heads/b` and/or `refs/remotes/origin/b`. With both, the ref
/// whose merge-base with HEAD is newer wins; a tie goes to the local one.
private func pickNamed(_ b: String, _ top: String) throws -> BaseChoice? {
    let local = try hasRef("refs/heads/\(b)", top) ? mergeBase(b, top) : nil
    let remote = try hasRef("refs/remotes/origin/\(b)", top) ? mergeBase("origin/\(b)", top) : nil
    switch (local, remote) {
    case (let l?, let r?):
        let remoteNewer = try l != r && lookUp(.mergeBase, ["--is-ancestor", l, r], in: top) != nil
        return remoteNewer ? .resolved(ref: "origin/\(b)", mergeBase: r) : .resolved(ref: b, mergeBase: l)
    case (let l?, nil): return .resolved(ref: b, mergeBase: l)
    case (nil, let r?): return .resolved(ref: "origin/\(b)", mergeBase: r)
    case (nil, nil): return nil
    }
}

// MARK: - Cap

/// Keeps at most `limit` lines of each file; counts stay whole. Word changes and split rows are computed
/// on the kept lines only, so lines nobody sees cost nothing.
private func cap(_ files: [FileDiff], _ limit: Int) -> [FileDiff] {
    files.map { f in
        var cut = f
        if f.lines.count > limit {
            cut.hiddenLines = f.lines.count - limit
            cut.lines = Array(f.lines.prefix(limit))
        }
        let runs = changeRuns(cut.lines)
        markWordChanges(&cut.lines, runs)
        cut.split = splitRows(cut.lines, runs)
        return cut
    }
}

/// The last parsed, capped and word-marked files of each section's raw text, so a 5 s refresh of an
/// unchanged diff computes nothing.
final class ParseMemo: @unchecked Sendable {
    enum Slot { case committed, uncommitted }
    private let lock = NSLock()
    private var slots: [Slot: (text: String, limit: Int, files: [FileDiff])] = [:]
    /// Read outside the lock, by tests only, after the calls they count have returned.
    private(set) var parses = 0

    func files(_ slot: Slot, _ text: String, _ limit: Int) -> [FileDiff] {
        lock.withLock {
            if let s = slots[slot], s.text == text, s.limit == limit { return s.files }
            parses += 1
            let files = cap(parseUnifiedDiff(text), limit)
            slots[slot] = (text, limit, files)
            return files
        }
    }
}

let parseMemo = ParseMemo()

// MARK: - Untracked files

/// Untracked paths looked at per refresh, and the largest file read; the rest show as paths, so a tree of
/// unignored build output costs a bounded read.
let newFileLimit = 200
let newFileByteLimit = 1 << 20

/// Sendable because every read and write of `byTop` holds `lock`, as in `ParseMemo`.
/// The last diff of each untracked file by toplevel, kept while its size and modification date hold,
/// so a 5 s refresh only stats them.
final class NewFileMemo: @unchecked Sendable {
    private struct Entry { var size: Int, date: Date, limit: Int, file: FileDiff? }
    private let lock = NSLock()
    private var byTop: [String: [String: Entry]] = [:]

    func files(top: String, paths: [String], limit: Int) -> [FileDiff] {
        lock.withLock {
            let old = byTop[top] ?? [:]
            var kept: [String: Entry] = [:]
            for path in paths.prefix(newFileLimit) {
                let full = URL(fileURLWithPath: top).appending(path: path).path
                // attributes of the path itself: a symlink is not followed
                guard let a = try? FileManager.default.attributesOfItem(atPath: full), a[.type] as? FileAttributeType == .typeRegular,
                      let size = a[.size] as? Int, let date = a[.modificationDate] as? Date else { continue }
                if let e = old[path], e.size == size, e.date == date, e.limit == limit { kept[path] = e; continue }
                let data = size <= newFileByteLimit ? try? Data(contentsOf: URL(fileURLWithPath: full)) : nil
                kept[path] = Entry(size: size, date: date, limit: limit,
                                   file: data.flatMap { $0.count <= newFileByteLimit ? newFileDiff(path, $0, limit) : nil })
            }
            byTop[top] = kept
            return paths.prefix(newFileLimit).compactMap { kept[$0]?.file }
        }
    }
}

let newFileMemo = NewFileMemo()

/// A new file as `git diff` shows it: one `@@ -0,0 +1,n @@` hunk of added lines, none when empty.
/// Binary as git decides it: a NUL in the first 8000 bytes; text that is not UTF-8 counts too.
func newFileDiff(_ path: String, _ data: Data, _ limit: Int) -> FileDiff {
    guard !data.prefix(8000).contains(0), let text = String(data: data, encoding: .utf8) else {
        return FileDiff(path: path, added: 0, removed: 0, binary: true, lines: [], change: .added)
    }
    // "\r\n" is one Character, so a Character split would leave a CRLF file one line; the tracked parser keeps "a\r"
    var all = text.components(separatedBy: "\n")
    if all.last?.isEmpty == true { all.removeLast() }
    guard !all.isEmpty else { return FileDiff(path: path, added: 0, removed: 0, binary: false, lines: [], change: .added) }
    let hunk = DiffLine(kind: .hunk, old: nil, new: nil, text: "@@ -0,0 +1\(all.count == 1 ? "" : ",\(all.count)") @@")
    let lines = all.enumerated().map { DiffLine(kind: .added, old: nil, new: $0.offset + 1, text: $0.element) }
    return cap([FileDiff(path: path, added: all.count, removed: 0, binary: false, lines: [hunk] + lines, change: .added)], limit)[0]
}

// MARK: - Parser

/// Parses `git diff` output (unified, no color, `a/` `b/` prefixes). Line numbers come from hunk headers.
func parseUnifiedDiff(_ text: String) -> [FileDiff] {
    var files: [FileDiff] = []
    var cur: FileDiff?
    var inHunk = false
    var old = 0, new = 0

    for line in text.components(separatedBy: "\n") {
        if let rest = line.stripPrefix("diff --git ") {
            if let f = cur { files.append(f) }
            cur = FileDiff(path: headerPath(rest), added: 0, removed: 0, binary: false, lines: [])
            inHunk = false
            continue
        }
        guard cur != nil, !line.isEmpty else { continue }
        if line.hasPrefix("@@ ") {
            (old, new) = hunkStarts(line)
            cur?.lines.append(DiffLine(kind: .hunk, old: nil, new: nil, text: line))
            inHunk = true
        } else if inHunk {
            switch line.first {
            case "+":
                cur?.lines.append(DiffLine(kind: .added, old: nil, new: new, text: String(line.dropFirst())))
                cur?.added += 1
                new += 1
            case "-":
                cur?.lines.append(DiffLine(kind: .removed, old: old, new: nil, text: String(line.dropFirst())))
                cur?.removed += 1
                old += 1
            case " ":
                cur?.lines.append(DiffLine(kind: .context, old: old, new: new, text: String(line.dropFirst())))
                old += 1
                new += 1
            default: break  // "\ No newline at end of file"
            }
        } else if let p = line.stripPrefix("rename from ") {
            cur?.change = .renamed(from: unquotePath(p))
        } else if line.hasPrefix("new file mode ") {
            cur?.change = .added
        } else if line.hasPrefix("deleted file mode ") {
            cur?.change = .deleted
        } else if let mode = line.stripPrefix("old mode ") {
            cur?.modeChange = FileDiff.ModeChange(old: mode, new: mode)
        } else if let mode = line.stripPrefix("new mode ") {
            cur?.modeChange?.new = mode
        } else if let p = line.stripPrefix("rename to ") {
            cur?.path = unquotePath(p)
        } else if let p = line.stripPrefix("+++ "), p != "/dev/null" {
            let path = unquotePath(p.hasSuffix("\t") ? String(p.dropLast()) : p)
            cur?.path = path.stripPrefix("b/") ?? path
        } else if line.hasPrefix("Binary files ") {
            cur?.binary = true
        }
    }
    if let f = cur { files.append(f) }
    return files
}

/// The part after `diff --git `: `a/P b/P`, `a/old b/new`, or C-quoted `"a/…" "b/…"`.
/// Renames and text files are corrected by later headers.
private func headerPath(_ header: String) -> String {
    if header.hasPrefix("\""), let second = header.dropFirst().firstRange(of: "\" ")?.upperBound {
        let b = unquotePath(String(header[second...]))
        return b.stripPrefix("b/") ?? b
    }
    let rest = header.stripPrefix("a/") ?? header
    let n = rest.count
    if (n - 3) % 2 == 0, n >= 3 {
        let p = rest.prefix((n - 3) / 2)
        if rest == "\(p) b/\(p)" { return String(p) }
    }
    return rest.range(of: " b/").map { String(rest[$0.upperBound...]) } ?? rest
}

/// `@@ -12,3 +14,4 @@ …` → (12, 14).
func hunkStarts(_ header: String) -> (Int, Int) {
    let parts = header.split(separator: " ")
    func start(_ s: Substring) -> Int { Int(s.dropFirst().split(separator: ",").first ?? "") ?? 0 }
    return parts.count >= 3 ? (start(parts[1]), start(parts[2])) : (0, 0)
}

/// git C-quotes a path holding `"`, `\\` or a control character: `"a/q\\"uote"`, octal bytes like `\\355`.
/// Anything not wrapped in quotes is returned unchanged.
func unquotePath(_ s: String) -> String {
    guard s.count >= 2, s.hasPrefix("\""), s.hasSuffix("\"") else { return s }
    let escapes: [UInt8: UInt8] = [UInt8(ascii: "a"): 7, UInt8(ascii: "b"): 8, UInt8(ascii: "t"): 9, UInt8(ascii: "n"): 10,
                                   UInt8(ascii: "v"): 11, UInt8(ascii: "f"): 12, UInt8(ascii: "r"): 13]
    let body = Array(s.utf8.dropFirst().dropLast())
    var bytes: [UInt8] = []
    var i = 0
    while i < body.count {
        let c = body[i]
        i += 1
        guard c == UInt8(ascii: "\\"), i < body.count else { bytes.append(c); continue }
        let e = body[i]
        if (UInt8(ascii: "0")...UInt8(ascii: "3")).contains(e), i + 3 <= body.count {
            bytes.append(body[i..<i + 3].reduce(0) { $0 &* 8 &+ ($1 &- UInt8(ascii: "0")) })
            i += 3
        } else {
            bytes.append(escapes[e] ?? e)
            i += 1
        }
    }
    return String(decoding: bytes, as: UTF8.self)
}
