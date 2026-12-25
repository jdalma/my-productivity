import Foundation

public enum DocumentPlace: String, Hashable, Sendable, CaseIterable {
    /// The team's documents folder.
    case folder
    /// Anywhere else on the disk, usually a repository a worker works in.
    case repo
    case artifact
}

/// Why a document is not a line of its own but in its folder's one line.
public struct DocumentFold: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        /// A copy of a source project, or a dependency folder.
        case project
        /// Many pictures or text files (logs, JSON): what a check left, not what someone reads.
        case bulk
    }

    public var place: DocumentPlace
    /// As the lines show it: from the documents folder, or from the repository's name.
    public var folder: String
    public var reason: Reason
}

public struct DocumentFacts: Hashable, Sendable {
    public var kind: DocumentKind
    public var places: [DocumentPlace]
    public var worker: String?
    public var tasks: [String]
    /// When the file last changed; for an artifact without a listed file, when it was published.
    public var modified: Date
    public var artifact: PublishedArtifact?
    public var fold: DocumentFold?
}

public struct TeamDocumentList: Hashable, Sendable {
    /// The index's groups.
    public var picked: [DocumentSection]
    /// The other documents, the latest first.
    public var found: [DocumentRow]

    public init(picked: [DocumentSection] = [], found: [DocumentRow] = []) {
        self.picked = picked
        self.found = found
    }
}

public struct DocumentQuery: Hashable, Sendable {
    public var words: String
    public var kind: DocumentKind?
    public var place: DocumentPlace?

    public init(words: String = "", kind: DocumentKind? = nil, place: DocumentPlace? = nil) {
        self.words = words
        self.kind = kind
        self.place = place
    }
}

private let bulkLimit = 4

func teamDocumentList(index: [DocumentSection], folder: [FolderDocument], outputs: TeamOutputs,
                      repositoryRoot: (_ path: String) -> String?) -> TeamDocumentList {
    var found = folder.map { d in
        let credit = outputs.folderCredits[d.path]
        return DocumentRow(id: foundRowID(d.path), line: DocumentLine(title: d.title, link: d.relative, note: d.relative), target: .file(d.path),
                           facts: DocumentFacts(kind: d.kind, places: [.folder], worker: credit?.worker,
                                                tasks: sortedTasks(taskIDs(in: d.relative) + (credit?.tasks ?? [])), modified: d.stamp.modified))
    } + outputs.documents.map { d in
        let root = repositoryRoot(d.path) ?? (d.path as NSString).deletingLastPathComponent
        let note = (root as NSString).lastPathComponent + d.path.dropFirst(root.count)
        return DocumentRow(id: foundRowID(d.path), line: DocumentLine(title: d.title, link: d.path, note: note), target: .file(d.path),
                           facts: DocumentFacts(kind: d.kind, places: [.repo], worker: d.worker, tasks: sortedTasks(taskIDs(in: note) + d.tasks),
                                                modified: d.modified))
    }
    setFolds(&found, projects: folder.map(\.project))

    var at = Dictionary(found.indices.map { (found[$0].target, $0) }, uniquingKeysWith: { a, _ in a })
    for a in outputs.artifacts {
        let target: DocumentTarget = a.source.map { .file(realPath($0.path) ?? $0.path) } ?? documentTarget(web: a.address)
        if let i = at[target], found[i].facts?.artifact == nil {
            found[i].facts?.artifact = a
            found[i].facts?.places.append(.artifact)
        } else {
            at[target] = found.count
            found.append(DocumentRow(id: foundRowID(a.address), line: DocumentLine(title: a.title, link: a.address, note: a.address), target: target,
                                     facts: DocumentFacts(kind: .html, places: [.artifact], worker: a.worker, tasks: [], modified: a.publishedAt, artifact: a)))
        }
    }

    let pages = Dictionary(found.indices.compactMap { i in found[i].facts?.artifact.map { (artifactKey($0.address), i) } }, uniquingKeysWith: { a, _ in a })
    var taken: Set<Int> = []
    let picked = index.map { section in
        DocumentSection(title: section.title, rows: section.rows.map { row in
            let same = if case .web(let url) = row.target { pages[artifactKey(url.absoluteString)] } else { at[row.target] }
            guard let same else { return row }
            taken.insert(same)
            var row = row
            row.facts = found[same].facts
            row.facts?.fold = nil
            return row
        })
    }
    return TeamDocumentList(picked: picked, found: found.indices.filter { !taken.contains($0) }.map { found[$0] }
        .sorted { ($0.facts!.modified, $1.line.note) > ($1.facts!.modified, $0.line.note) })
}

public func teamDocumentList(index: TeamDocuments?, folder: [FolderDocument], outputs: TeamOutputs) -> TeamDocumentList {
    var roots: [String: String?] = [:]
    func root(_ folder: String) -> String? {
        if let known = roots[folder] { return known }
        let parent = (folder as NSString).deletingLastPathComponent
        let found = access(folder + "/.git", F_OK) == 0 ? folder : parent == folder ? nil : root(parent)
        roots[folder] = found
        return found
    }
    return teamDocumentList(index: index?.sections ?? [], folder: folder, outputs: outputs) { root(($0 as NSString).deletingLastPathComponent) }
}

private func setFolds(_ rows: inout [DocumentRow], projects: [String?]) {
    func isRead(_ f: DocumentFacts) -> Bool { f.kind != .image && f.kind != .text }
    var withReading: Set<[String]> = [], piles: [DocumentFold: [Int]] = [:]
    for i in rows.indices {
        let facts = rows[i].facts!, place = facts.places[0]
        if i < projects.count, let project = projects[i] {
            if !isRead(facts) || facts.worker == nil { rows[i].facts!.fold = DocumentFold(place: place, folder: project, reason: .project) }
        } else if isRead(facts) {
            withReading.formUnion(folders(above: rows[i].line.note).map { [place.rawValue, $0] })
        }
    }
    for i in rows.indices {
        let facts = rows[i].facts!, place = facts.places[0]
        guard facts.fold == nil, !isRead(facts) else { continue }
        let above = folders(above: rows[i].line.note)
        let folder = above.first { !withReading.contains([place.rawValue, $0]) } ?? above.last ?? ""
        piles[DocumentFold(place: place, folder: folder, reason: .bulk), default: []].append(i)
    }
    for (fold, files) in piles where files.count > bulkLimit {
        for i in files { rows[i].facts!.fold = fold }
    }
}

func folders(above path: String) -> [String] {
    path.indices.filter { path[$0] == "/" }.map { String(path[..<$0]) }
}

private func taskIDs(in path: String) -> [String] {
    let words = path.split { (c: Character) in !c.isLetter && !c.isNumber }
    return words.filter { $0.first == "T" && $0.count > 1 && $0.dropFirst().allSatisfy(\.isNumber) }.map { String($0) }
}

private func sortedTasks(_ ids: [String]) -> [String] {
    Set(ids).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
}

extension TeamDocumentList {
    public func filtered(_ query: DocumentQuery) -> TeamDocumentList {
        let words = query.words.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty || query.kind != nil || query.place != nil else { return self }
        func matches(_ r: DocumentRow) -> Bool {
            if let kind = query.kind, r.facts?.kind != kind { return false }
            if let place = query.place, r.facts?.places.contains(place) != true { return false }
            let text = ([r.line.title, r.line.link ?? "", r.line.note, r.facts?.worker ?? ""] + (r.facts?.tasks ?? [])).joined(separator: "\n")
            return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
        return TeamDocumentList(picked: picked.map { DocumentSection(title: $0.title, rows: $0.rows.filter(matches)) }.filter { !$0.rows.isEmpty },
                                found: found.filter(matches))
    }
}
