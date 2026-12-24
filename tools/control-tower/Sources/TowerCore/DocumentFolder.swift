import Foundation

public enum DocumentKind: String, Hashable, Sendable, CaseIterable {
    case markdown
    case html
    case pdf
    case image
    case text
    /// An Excalidraw drawing; `.excalidraw.md` is Markdown and `.excalidraw.svg` an image.
    case excalidraw

    public init?(path: String) {
        switch (path as NSString).pathExtension.lowercased() {
        case "md": self = .markdown
        case "html", "htm": self = .html
        case "pdf": self = .pdf
        case "png", "jpg", "jpeg", "gif", "webp", "svg": self = .image
        case "txt", "csv", "json", "log": self = .text
        case "excalidraw": self = .excalidraw
        default: return nil
        }
    }
}

public struct FolderDocument: Hashable, Sendable {
    public var path: String
    /// From the team's documents folder.
    public var relative: String
    public var kind: DocumentKind
    /// A Markdown file's first heading; the file's name for one without, and for the other kinds.
    public var title: String
    public var stamp: FileStamp
    /// The topmost folder around it, from the documents folder, that is a source project or a dependency folder.
    public var project: String?

    public init(path: String, relative: String, kind: DocumentKind, title: String, stamp: FileStamp, project: String? = nil) {
        self.path = path
        self.relative = relative
        self.kind = kind
        self.title = title
        self.stamp = stamp
        self.project = project
    }
}

public enum FolderDocuments: Hashable, Sendable {
    case missing
    /// The latest change first.
    case listed([FolderDocument])
}

/// The first heading in the first `titleReadLimit` bytes of the Markdown file at `path`, nil without one. A `#` line
/// inside a code fence is not a heading. The file is opened without following a link in its last place.
public func markdownTitle(_ path: String) -> String? {
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let data = try? file.read(upToCount: titleReadLimit) else { return nil }
    var fenced = false
    for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init) {
        if line.trimmed.hasPrefix("```") || line.trimmed.hasPrefix("~~~") {
            fenced.toggle()
        } else if !fenced, let m = line.wholeMatch(of: #/\s{0,3}#{1,6}\s+(.+?)\s*#*\s*/#) {
            return plainOneLine(String(m.1)).nonEmpty
        }
    }
    return nil
}

let titleReadLimit = 8192

private let buildFiles: Set = ["package.json", "Package.swift", "pyproject.toml", "setup.py", "Cargo.toml", "go.mod", "pom.xml", "build.gradle",
                               "build.gradle.kts", "composer.json", "Gemfile", "build.zig", "CMakeLists.txt"]
private let dependencyFolders: Set = ["node_modules", "site-packages"]

/// Every document under `folder`, however deep: regular files of a `DocumentKind`. A symbolic link is neither
/// followed nor listed, so nothing outside the folder is; hidden files, what is inside a bundle and the index file
/// itself are left out. A file whose time and size are as in `known` keeps its title unread.
public func listFolderDocuments(_ folder: String, known: [FolderDocument] = [], title: (String) -> String? = markdownTitle) -> FolderDocuments {
    var isFolder: ObjCBool = false
    guard let root = realPath(folder), FileManager.default.fileExists(atPath: root, isDirectory: &isFolder), isFolder.boolValue else { return .missing }
    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
    guard let walk = FileManager.default.enumerator(at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: keys,
                                                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return .missing }
    let before = Dictionary(known.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
    var found: [FolderDocument] = [], projects: Set<String> = []
    for case let url as URL in walk {
        if buildFiles.contains(url.lastPathComponent), url.path.hasPrefix(root + "/") {
            projects.insert((String(url.path.dropFirst(root.count + 1)) as NSString).deletingLastPathComponent)
        }
        guard let kind = DocumentKind(path: url.path), url.path.hasPrefix(root + "/"),
              let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true,
              let modified = v.contentModificationDate, let size = v.fileSize else { continue }
        let relative = String(url.path.dropFirst(root.count + 1))
        guard relative != "index.md" else { continue }
        let stamp = FileStamp(modified: modified, size: size)
        let name = url.lastPathComponent
        let was = before[url.path]
        let shown = was?.stamp == stamp ? was!.title : (kind == .markdown ? title(url.path) : nil) ?? name
        found.append(FolderDocument(path: url.path, relative: relative, kind: kind, title: shown, stamp: stamp))
    }
    var looked: [String: Bool] = [:]
    func isProject(_ folder: String) -> Bool {
        if let known = looked[folder] { return known }
        let found = projects.contains(folder) || dependencyFolders.contains((folder as NSString).lastPathComponent)
            || access("\(root)/\(folder)/.git", F_OK) == 0
        looked[folder] = found
        return found
    }
    for i in found.indices { found[i].project = folders(above: found[i].relative).first(where: isProject) }
    return .listed(found.sorted { ($0.stamp.modified, $1.relative) > ($1.stamp.modified, $0.relative) })
}

/// The folder a listed file must still be in when it is opened: the team's documents folder, or the file's own.
public func folderToStayIn(_ path: String, documents: String) -> String {
    isInside(path, realPath(documents) ?? documents) ? documents : (path as NSString).deletingLastPathComponent
}

/// What a file the folder's list holds opens, judged again by where its path leads now: the file only while its real
/// path is still in `folder`.
public func documentTarget(path: String, folder: String) -> DocumentTarget {
    guard let real = realPath(path) else { return .missing(path) }
    return isInside(real, realPath(folder) ?? URL(fileURLWithPath: folder).standardizedFileURL.path) ? .file(real) : .blocked(.outside)
}
