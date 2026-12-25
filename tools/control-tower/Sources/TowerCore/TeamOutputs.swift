import Foundation
import os

/// A document a team's worker made, or the team's board points to, outside the team's documents folder.
public struct OutputDocument: Hashable, Sendable {
    /// With symbolic links resolved.
    public var path: String
    public var kind: DocumentKind
    /// As `FolderDocument.title`.
    public var title: String
    /// Who wrote the file first; for one only the board points to, who put it there. nil when the board does not say.
    public var worker: String?
    /// The tasks whose ticket, report, review or decision it is on the board.
    public var tasks: [String] = []
    public var modified: Date
}

public struct DocumentCredit: Hashable, Sendable {
    public var worker: String?
    public var tasks: [String]

    public init(worker: String?, tasks: [String]) {
        self.worker = worker
        self.tasks = tasks
    }
}

/// The HTML an artifact was published from: the file itself, or the app's copy of it.
public struct ArtifactSource: Hashable, Sendable {
    public var path: String
    /// false when the page may differ from the published one: the file changed after the publish, or a shell command
    /// may have changed it before.
    public var matchesPublished: Bool
}

public struct PublishedArtifact: Hashable, Sendable {
    public var address: String
    public var title: String
    /// Who published it last.
    public var worker: String
    public var publishedAt: Date
    /// nil when neither the file nor what was written to it is known, and for a page an artifact type draws.
    public var source: ArtifactSource?
}

/// Both lists newest first.
public struct TeamOutputs: Hashable, Sendable {
    public var documents: [OutputDocument]
    public var artifacts: [PublishedArtifact]
    /// `worker` and `tasks` of the files in the team's documents folder, which `documents` leaves out, by real path.
    public var folderCredits: [String: DocumentCredit]
    /// Task families whose reports the board has not been asked for yet: ask for the outputs again while above zero.
    public var unreadFamilies: Int

    public init(documents: [OutputDocument] = [], artifacts: [PublishedArtifact] = [], folderCredits: [String: DocumentCredit] = [:],
                unreadFamilies: Int = 0) {
        self.documents = documents
        self.artifacts = artifacts
        self.folderCredits = folderCredits
        self.unreadFamilies = unreadFamilies
    }
}

/// The page of a publish as far as the transcripts tell it.
private struct Page {
    /// The file it was published from.
    var path: String?
    /// When that file was the page; nil when the page was edited after it was read from the file.
    var readAt: Date?
    var text: String?
    /// `text` is the page, and not only what is known of it.
    var exact = false

    /// The file, still as it was when the page was read from it. An older file moved into its place keeps its own
    /// modification time, and only the time it came into the folder tells.
    var unchangedFile: String? {
        guard let path, let readAt, let modified = fileStamp(path)?.modified, modified <= readAt,
              let added = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate,
              added <= readAt else { return nil }
        return try? String(contentsOfFile: path, encoding: .utf8)
    }
}

private struct Publication {
    var address: String
    var title: String?
    var worker: String
    var at: Date
    var page: Page
}

private struct StoredOutputs: Codable, Equatable {
    struct Document: Codable, Equatable {
        var worker: String
        var at: Date
    }

    struct Artifact: Codable, Equatable {
        var address: String
        var title: String
        var worker: String
        var at: Date
        var path: String?
        var readAt: Date?
        /// Whether the app's copy is the page as published; nil without a copy.
        var copyMatches: Bool?
    }

    struct Family: Codable, Equatable {
        struct File: Codable, Equatable {
            var path: String
            var by: String?
            var tasks: [String]
        }

        /// The family's tasks as they were when it was read.
        var stamp: String
        var files: [File]
    }

    var documents: [String: Document] = [:]
    var artifacts: [String: Artifact] = [:]
    var families: [String: Family] = [:]
}

private let familyTime: TimeInterval = 2

/// What each team made, from its workers' Claude Code transcripts and its task board. Codex workers' are not read.
///
/// Claude Code deletes old transcripts, so what was found once is kept: `items.json` in the team's folder of the store,
/// and a copy of each artifact's page as last published in its `pages/`. Both go when the team's state and its
/// documents folder are both gone.
public actor TeamOutputsLedger {
    public static let shared = TeamOutputsLedger()

    private struct Reading {
        var events: [(worker: String, event: OutputEvent)] = []
        /// A resumed or forked session's file starts with a copy of the original's records.
        var seen: Set<String> = []
        var files: [String: OutputScanner] = [:]
    }

    private let roots: HistoryRoots
    private let base: String
    /// The state root's own folder: a run with another `MY_TEAM_STATE_ROOT_BASE` knows nothing of the teams here.
    private let store: String
    private let tempFolders: [String]
    private let family: @Sendable (_ team: String, _ task: String) -> TaskFamily?
    private let history: HistoryCache
    private var readings: [String: Reading] = [:]

    init(roots: HistoryRoots, base: String, store: String, tempFolders: [String], history: HistoryCache = HistoryCache(),
         family: @escaping @Sendable (_ team: String, _ task: String) -> TaskFamily?) {
        self.roots = roots
        self.base = base
        self.store = store + "/" + base.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "/", with: "%2F")
        self.tempFolders = tempFolders
        self.history = history
        self.family = family
    }

    public init() {
        self.init(roots: HistoryRoots(), base: stateRootBase(), store: homeDirectory() + "/Library/Application Support/ControlTower/outputs/v1",
                  tempFolders: ["/private/tmp", "/private/var/tmp", "/private/var/folders"], history: historyCache) {
            try? readTaskFamily(team: $0, task: $1).get()
        }
    }

    /// Reads what is new in the team's transcripts, and on `board` the families that changed, then lists what is on disk
    /// now. The first call reads every transcript of the team and takes seconds. A family is a run of my-team, so a call
    /// asks for no more of them after `familyTime` and says how many are left.
    public func outputs(team: String, board: TaskBoardStatus?) -> TeamOutputs {
        guard let docs = documentsFolder(team: team, base: base) else { return TeamOutputs() }
        removeGoneTeams()
        read(team)
        let folder = "\(store)/\(team)"
        let before = FileManager.default.contents(atPath: "\(folder)/items.json").flatMap { try? JSONDecoder().decode(StoredOutputs.self, from: $0) }
            ?? StoredOutputs()
        var items = before
        func copy(_ key: String) -> String { "\(folder)/pages/\(key).html" }
        var publications = Dictionary(uniqueKeysWithValues: before.artifacts.map { key, a in
            let text = a.copyMatches == nil ? nil : try? String(contentsOfFile: copy(key), encoding: .utf8)
            let page = Page(path: a.path, readAt: a.readAt, text: text, exact: text != nil && a.copyMatches == true)
            return (key, Publication(address: a.address, title: a.title, worker: a.worker, at: a.at, page: page))
        })
        replay(readings[team]?.events ?? [], documents: &items.documents, publications: &publications)
        let artifacts = publications.map { key, p in
            let (artifact, stored) = settle(p, stored: before.artifacts[key], copy: copy(key))
            items.artifacts[key] = stored
            return artifact
        }
        let unread = board.map { readFamilies(team, $0, &items.families) } ?? 0
        if items != before {
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try? JSONEncoder().encode(items).write(to: URL(fileURLWithPath: "\(folder)/items.json"), options: .atomic)
        }
        let pointed = (board.map(boardFiles) ?? []) + items.families.sorted { $0.key < $1.key }.flatMap(\.value.files)
        let written = items.documents.sorted { $0.value.at < $1.value.at }.map { StoredOutputs.Family.File(path: $0.key, by: $0.value.worker, tasks: []) }
        let (documents, folderCredits) = documents(written + pointed, folder: docs)
        return TeamOutputs(documents: documents, artifacts: artifacts.sorted { ($0.publishedAt, $1.address) > ($1.publishedAt, $0.address) },
                           folderCredits: folderCredits, unreadFamilies: unread)
    }

    private func read(_ team: String) {
        let workers = Dictionary(history.facts(transcriptFiles(roots), parse: parseTranscript).compactMap { f in
            f.agent == .claude ? f.firstPrompt.flatMap(myTeamBootstrap).flatMap { $0.team == team ? (f.path, $0.worker) : nil } : nil
        }, uniquingKeysWith: { a, _ in a })
        guard !workers.isEmpty else { return }
        var reading = readings[team] ?? Reading()
        for file in usageFiles(roots.claudeProjects) {
            guard let worker = workers[file.session] else { continue }
            let events = reading.files[file.path, default: OutputScanner()].read(file.path, size: file.size)
            let new = events.filter { !reading.seen.contains($0.id) }
            reading.seen.formUnion(new.map(\.id))
            reading.events += new.map { (worker, $0) }
        }
        readings[team] = reading
    }

    private func removeGoneTeams() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: base) else { return }
        for team in (try? fm.contentsOfDirectory(atPath: store)) ?? [] {
            guard let docs = documentsFolder(team: team, base: base), !fm.fileExists(atPath: docs), !fm.fileExists(atPath: "\(base)/\(team)") else { continue }
            try? fm.removeItem(atPath: "\(store)/\(team)")
        }
    }

    private func readFamilies(_ team: String, _ board: TaskBoardStatus, _ families: inout [String: StoredOutputs.Family]) -> Int {
        let tasks = Dictionary(board.tasks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func root(_ t: TaskBoardTask) -> String {
            var t = t, passed: Set<String> = []
            while passed.insert(t.id).inserted, let parent = t.parentId.flatMap({ tasks[$0] }) { t = parent }
            return t.id
        }
        let changed = Dictionary(grouping: board.tasks, by: root).filter { $0.value.contains { $0.history?.landings != 0 } }
            .map { id, members in (id: id, stamp: members.map { "\($0.id) \($0.updatedAt ?? "")" }.sorted().joined(separator: ",")) }
            .filter { families[$0.id]?.stamp != $0.stamp }
        let family = family
        let answers = OSAllocatedUnfairLock<[String: TaskFamily]>(initialState: [:])
        let atOnce = 4, deadline = Date().addingTimeInterval(familyTime)
        DispatchQueue.concurrentPerform(iterations: min(atOnce, changed.count)) { lane in
            for i in stride(from: lane, to: changed.count, by: atOnce) where i < atOnce || Date() < deadline {
                guard let f = family(team, changed[i].id) else { continue }
                answers.withLock { $0[changed[i].id] = f }
            }
        }
        let read = answers.withLock { $0 }
        for (id, stamp) in changed {
            guard let f = read[id] else { continue }
            let landed = Dictionary(f.landings.map { ($0.id, $0.taskId) }, uniquingKeysWith: { a, _ in a })
            let files = f.landings.flatMap { l in [l.reportPath, l.reviewReportPath].map { ($0, l.createdBy, l.taskId) } }
                + f.verdicts.map { ($0.reportPath, $0.createdBy, landed[$0.landingId]) }
            families[id] = StoredOutputs.Family(stamp: stamp, files: files.compactMap { path, by, task in
                path.map { .init(path: $0, by: by, tasks: task.map { [$0] } ?? []) }
            })
        }
        return changed.count - read.count
    }

    private func documents(_ found: [StoredOutputs.Family.File], folder docs: String) -> (outside: [OutputDocument], inside: [String: DocumentCredit]) {
        let excluded = (tempFolders + [roots.claudeProjects]).map { realPath($0) ?? $0 }, docs = realPath(docs) ?? docs
        var credits: [String: DocumentCredit] = [:]
        for f in found {
            guard DocumentKind(path: f.path) != nil, let real = realPath(f.path) else { continue }
            let known = credits[real]
            credits[real] = DocumentCredit(worker: known?.worker ?? f.by, tasks: Set((known?.tasks ?? []) + f.tasks).sorted())
        }
        let outside = credits.compactMap { real, credit -> OutputDocument? in
            guard let kind = DocumentKind(path: real), !isInside(real, docs), !excluded.contains(where: { isInside(real, $0) }),
                  isRegularFile(real), let stamp = fileStamp(real) else { return nil }
            let title = (kind == .markdown ? markdownTitle(real) : nil) ?? (real as NSString).lastPathComponent
            return OutputDocument(path: real, kind: kind, title: title, worker: credit.worker, tasks: credit.tasks, modified: stamp.modified)
        }.sorted { ($0.modified, $1.path) > ($1.modified, $0.path) }
        return (outside, credits.filter { isInside($0.key, docs) })
    }
}

/// The files the board's tickets and decisions name by an absolute path, with a line number after it or not.
private func boardFiles(_ board: TaskBoardStatus) -> [StoredOutputs.Family.File] {
    let refs = board.tasks.map { ([$0.ticketPath].compactMap { $0 }, $0.createdBy, [$0.id]) }
        + board.tasks.compactMap { t in t.waiting.map { ($0.refs, $0.askedBy, [t.id]) } }
        + (board.decisions ?? []).map { ($0.brief.refs, $0.brief.askedBy, $0.tasks) }
    return refs.flatMap { paths, by, tasks in
        paths.compactMap { ref in
            let path = (ref.replacing(#/[:#][^\/]*$/#, with: "") as NSString).expandingTildeInPath
            return path.hasPrefix("/") ? .init(path: path, by: by, tasks: tasks) : nil
        }
    }
}

/// Goes through the calls in time order, whichever session made them: one may publish what another wrote.
private func replay(_ events: [(worker: String, event: OutputEvent)], documents: inout [String: StoredOutputs.Document],
                    publications: inout [String: Publication]) {
    var files: [String: (text: String, exact: Bool, worker: String)] = [:]
    var pages: [String: Page] = [:]
    // the transcripts that led to a stored page may be gone: a later publish goes on from it
    var stored = publications
    for (worker, e) in events.sorted(by: { $0.event.at < $1.event.at }) {
        switch e.action {
        case .wrote(let path, let text):
            if documents[path].map({ e.at < $0.at }) ?? true { documents[path] = .init(worker: worker, at: e.at) }
            if let text { files[path] = (text, true, worker) }
        case .edited(let path, let edits):
            guard var file = files[path] else { continue }
            for edit in edits {
                guard !edit.old.isEmpty, let first = file.text.range(of: edit.old) else {
                    file.exact = false
                    continue
                }
                file.text = edit.all ? file.text.replacingOccurrences(of: edit.old, with: edit.new)
                    : file.text.replacingCharacters(in: first, with: edit.new)
            }
            files[path] = file
        case .shellNamed(let names):
            for (path, file) in files where names.contains(path)
                || file.worker == worker && (names.contains("*") || names.contains((path as NSString).lastPathComponent)) {
                files[path]!.exact = false
            }
        case .published(let address, let title, let published):
            let key = artifactKey(address)
            if let kept = stored[key], e.at > kept.at {
                if kept.page.exact || pages[key] == nil { pages[key] = kept.page }
                stored[key] = nil
            }
            var page = pages[key] ?? Page()
            switch published {
            case .file(let path): page = Page(path: path, readAt: e.at, text: files[path]?.text, exact: files[path]?.exact ?? false)
            case .text(let text): page = Page(text: text, exact: true)
            case .edits(let edits):
                if let text = page.unchangedFile { (page.text, page.exact) = (text, true) }
                page.readAt = nil
                for edit in edits {
                    guard let r = page.text?.range(of: edit.old) else {
                        page.exact = false
                        continue
                    }
                    page.text!.replaceSubrange(r, with: edit.new)
                }
            case .untouched: break
            }
            pages[key] = page
            if publications[key].map({ $0.at <= e.at }) ?? true {
                publications[key] = Publication(address: address, title: title, worker: worker, at: e.at, page: page)
            }
        }
    }
}

/// The artifact with the best page there is for it, and what to keep of it. The page is copied while it can be read as
/// it was published: the file may change or go, and the transcript goes.
private func settle(_ p: Publication, stored: StoredOutputs.Artifact?, copy: String) -> (PublishedArtifact, StoredOutputs.Artifact) {
    let fm = FileManager.default
    var copyMatches = stored?.at == p.at && fm.fileExists(atPath: copy) ? stored?.copyMatches : nil
    func keep(_ text: String, matches: Bool) {
        try? fm.createDirectory(atPath: (copy as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        if (try? text.write(toFile: copy, atomically: true, encoding: .utf8)) != nil { copyMatches = matches }
    }
    let file = p.page.unchangedFile
    if copyMatches != true {
        if let text = file ?? (p.page.exact ? p.page.text : nil) {
            keep(text, matches: true)
        } else if copyMatches == nil, let text = p.page.text {
            keep(text, matches: false)
        }
    }
    let source: ArtifactSource? = if file != nil {
        ArtifactSource(path: p.page.path!, matchesPublished: true)
    } else if copyMatches == true {
        ArtifactSource(path: copy, matchesPublished: true)
    } else if let path = p.page.path, isRegularFile(path) {
        ArtifactSource(path: path, matchesPublished: false)
    } else if copyMatches == false {
        ArtifactSource(path: copy, matchesPublished: false)
    } else {
        nil
    }
    let title = p.title ?? source.flatMap { htmlTitle($0.path) } ?? stored?.title
        ?? p.page.path.map { ($0 as NSString).lastPathComponent } ?? p.address
    return (PublishedArtifact(address: p.address, title: title, worker: p.worker, publishedAt: p.at, source: source),
            StoredOutputs.Artifact(address: p.address, title: title, worker: p.worker, at: p.at, path: p.page.path, readAt: p.page.readAt, copyMatches: copyMatches))
}

private func htmlTitle(_ path: String) -> String? {
    guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? handle.close() }
    guard let data = try? handle.read(upToCount: titleReadLimit) else { return nil }
    return String(decoding: data, as: UTF8.self).firstMatch(of: #/(?i)<title[^>]*>([^<]*)<\/title>/#).map { oneLine(String($0.1)) }?.nonEmpty
}
