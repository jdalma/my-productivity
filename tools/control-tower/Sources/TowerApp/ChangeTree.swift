import Observation
import TowerCore

// The "변경" area's file tree, built from a diff section already collected. No view code.

enum FileChange: Equatable, Sendable {
    case lines(added: Int, removed: Int)
    case binary
    case untracked
    /// A file of the full folder tree the diff does not touch.
    case unchanged
}

struct ChangeTreeNode: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        case directory([ChangeTreeNode])
        case file(FileChange)
    }

    /// One path component, or several joined by `/` for a chain of single-child directories.
    var name: String
    /// From the repo root: the file's diff path, or the directory's.
    var path: String
    var kind: Kind

    /// Not the path alone: a folder that became a link is a folder and a file of one path.
    var id: TreeLine { TreeLine(self, part: nil) }
}

/// Directories first, then files, each by name. A directory whose only child is a directory shares its line.
func changeTree(_ section: DiffSection) -> [ChangeTreeNode] { tree(leaves(section)) }

/// A full folder tree: every file `files` lists, a changed one with its change. A file changed in
/// both sections shows its uncommitted change, as the file view shows the work tree; a changed file the list lacks
/// (deleted and staged) is added. Without a diff every file is `.unchanged`.
func folderTree(files: [String], diff: WorkspaceDiff? = nil) -> [ChangeTreeNode] {
    var change: [String: FileChange] = [:]
    for section in [diff?.committed, diff?.uncommitted].compactMap({ $0 }) {
        for leaf in leaves(section) { change[leaf.path] = leaf.change }
    }
    return tree(Set(files).union(change.keys).map { Leaf(path: $0, change: change[$0] ?? .unchanged) })
}

/// The folders, by path, that hold a changed file somewhere below them: the full tree opens these by default.
func changedFolders(_ diff: WorkspaceDiff) -> Set<String> {
    var folders = Set<String>()
    for section in [diff.committed, diff.uncommitted].compactMap({ $0 }) {
        for leaf in leaves(section) {
            var dir = Substring(leaf.path)
            while let slash = dir.lastIndex(of: "/") {
                dir = dir[..<slash]
                guard folders.insert(String(dir)).inserted else { break }
            }
        }
    }
    return folders
}

/// A path the section lists twice, removed and then added as a file that became a link, is one leaf: with the lines of
/// both, or marked as the later one.
private func leaves(_ section: DiffSection) -> [Leaf] {
    let changes = section.files.map { ($0.path, $0.binary ? .binary : FileChange.lines(added: $0.added, removed: $0.removed)) }
        + section.untracked.map { ($0, .untracked) }
    return Dictionary(changes) { first, later in
        guard case .lines(let a, let r) = first, case .lines(let added, let removed) = later else { return later }
        return .lines(added: a + added, removed: r + removed)
    }.map { Leaf(path: $0, change: $1) }
}

private func tree(_ leaves: [Leaf]) -> [ChangeTreeNode] {
    build(leaves.map { (rest: $0.path.split(separator: "/").map(String.init), leaf: $0) }, under: "")
}

/// What the diff window's tree lists: the changed files of each section, or every file of the workspace.
enum TreeMode: Hashable {
    case changed, all
}

extension ChangeTreeNode {
    /// A directory's lines, nil for a file: what the tree's disclosure opens.
    var children: [ChangeTreeNode]? {
        if case .directory(let c) = kind { c } else { nil }
    }
}

/// A line of the diff window's tree as its list selects it, unique across the sections and the two modes.
struct TreeLine: Hashable {
    /// The section a changed view's line is in; nil in the full view.
    var part: DiffPart?
    var path: String
    var isFolder: Bool

    init(_ node: ChangeTreeNode, part: DiffPart?) {
        self.part = part
        path = node.path
        isFolder = node.children != nil
    }

    /// What `FolderTreeState.flippedFolders` holds for a folder.
    var id: String {
        switch part {
        case .committed: "c:" + path
        case .uncommitted: "u:" + path
        case nil: "a:" + path
        }
    }
}

/// What a folder tree keeps while it is shown, whoever shows it: the folders opened or closed, the line picked.
@MainActor @Observable
final class FolderTreeState {
    /// Folder line ids (`TreeLine.id`) the user opened or closed against their default, both modes.
    private(set) var flippedFolders: Set<String> = []
    /// The line the list selects.
    var picked: TreeLine?

    /// A folder is open by `byDefault`, unless the user opened or closed it against that.
    func isOpen(_ folder: TreeLine, byDefault: Bool) -> Bool { byDefault != flippedFolders.contains(folder.id) }

    func setOpen(_ folder: TreeLine, _ open: Bool, byDefault: Bool) {
        if open == byDefault { flippedFolders.remove(folder.id) } else { flippedFolders.insert(folder.id) }
    }

    /// Another root is another tree: its folders start at their defaults, nothing picked.
    func reset() {
        flippedFolders = []
        picked = nil
    }
}

private struct Leaf {
    var path: String
    var change: FileChange
}

private func build(_ items: [(rest: [String], leaf: Leaf)], under prefix: String) -> [ChangeTreeNode] {
    let files = items.filter { $0.rest.count == 1 }
        .map { ChangeTreeNode(name: $0.rest[0], path: $0.leaf.path, kind: .file($0.leaf.change)) }
        .sorted { $0.name < $1.name }
    let byDir = Dictionary(grouping: items.filter { $0.rest.count > 1 }, by: { $0.rest[0] })
    let dirs = byDir.keys.sorted().map { name -> ChangeTreeNode in
        let path = prefix.isEmpty ? name : "\(prefix)/\(name)"
        let children = build(byDir[name]!.map { (Array($0.rest.dropFirst()), $0.leaf) }, under: path)
        if children.count == 1, case .directory = children[0].kind {
            return ChangeTreeNode(name: "\(name)/\(children[0].name)", path: children[0].path, kind: children[0].kind)
        }
        return ChangeTreeNode(name: name, path: path, kind: .directory(children))
    }
    return dirs + files
}

enum DiffPart: Hashable {
    case committed, uncommitted
}

/// A file's place in the "변경" area: the key folding state and tree clicks use, stable across refreshes.
struct DiffFileKey: Hashable {
    var part: DiffPart
    var path: String
    /// Which of the path's rows in the view, for a path its section lists more than once. Folding and tree clicks go by
    /// the path, as its first row: 0.
    var row = 0
}

/// The keys of the rows that show `paths`, in order: no two the same, a path listed again too.
func rowKeys(_ paths: [String], part: DiffPart) -> [DiffFileKey] {
    var rows: [String: Int] = [:]
    return paths.map { path in
        defer { rows[path, default: 0] += 1 }
        return DiffFileKey(part: part, path: path, row: rows[path, default: 0])
    }
}

/// A file header's directory (with its trailing `/`, '' at the root) and file name, the tree's leaf name.
func splitPath(_ path: String) -> (dir: String, name: String) {
    guard let slash = path.lastIndex(of: "/") else { return ("", path) }
    return (String(path[...slash]), String(path[path.index(after: slash)...]))
}

/// `+N` and `−N`, each left out at 0.
func changeCounts(added: Int, removed: Int) -> [String] {
    (added > 0 ? ["+\(added)"] : []) + (removed > 0 ? ["−\(removed)"] : [])
}

/// What a file's header says of it beside its counts; nil for a file with changed lines only.
func changeNote(_ file: FileDiff) -> String? {
    let change: String? = switch file.change {
    case .modified: nil
    case .added: "새 파일"
    case .deleted: "지운 파일"
    case .renamed(let old): "이름 바꿈, 이전 \(old)"
    }
    // "100644": the last three digits are the permissions
    let mode = file.modeChange.map { "권한 \($0.old.suffix(3)) → \($0.new.suffix(3))" }
    let notes = [change, mode].compactMap { $0 }
    return notes.isEmpty ? nil : notes.joined(separator: " · ")
}

/// A diff line as shown: tabs as four spaces. The collected text keeps its tabs.
func displayLine(_ text: String) -> String {
    text.replacingOccurrences(of: "\t", with: "    ")
}
