import Foundation
import Observation
import os
import TowerCore

enum DocumentEntry: Hashable, Identifiable {
    struct Head: Hashable {
        var level: Int
        var title: String
        var detail: String
        var open: Bool
    }

    case head(id: String, Head)
    case title(String, group: Int)
    case row(DocumentRow, level: Int = 0)
    case note(String)

    var id: String {
        switch self {
        case .head(let id, _): id
        case .title(_, let group): "title:\(group)"
        case .row(let row, _): "row:\(row.id)"
        case .note(let text): "note:\(text)"
        }
    }

    var takesKeyboard: Bool {
        switch self {
        case .head, .row: true
        case .title, .note: false
        }
    }
}

struct DocumentFolds: Hashable {
    private var opened: Set<String> = []
    private var closed: Set<String> = []

    func isOpen(_ id: String, normally: Bool) -> Bool { opened.contains(id) || normally && !closed.contains(id) }

    mutating func set(_ id: String, open: Bool) {
        if open { opened.insert(id); closed.remove(id) } else { opened.remove(id); closed.insert(id) }
    }
}

func documentCount(_ shown: Int, of all: Int) -> String {
    shown == all ? all.formatted() : "\(shown.formatted())/\(all.formatted())"
}

func documentEntries(_ all: TeamDocumentList, _ query: DocumentQuery, byFolder: Bool, folds: DocumentFolds) -> [DocumentEntry] {
    let shown = all.filtered(query), searching = query != DocumentQuery()
    func picked(_ l: TeamDocumentList) -> Int { l.picked.map(\.rows.count).reduce(0, +) }
    func split(_ l: TeamDocumentList) -> (own: [DocumentRow], folded: [DocumentRow]) {
        (l.found.filter { $0.facts?.fold == nil }, l.found.filter { $0.facts?.fold != nil })
    }
    let (own, folded) = split(shown), (allOwn, allFolded) = split(all)
    var entries: [DocumentEntry] = []
    func head(_ id: String, _ title: String, _ detail: String, level: Int = 0, normally open: Bool) -> Bool {
        let open = folds.isOpen(id, normally: open)
        entries.append(.head(id: id, .init(level: level, title: title, detail: detail, open: open)))
        return open
    }

    if !shown.picked.isEmpty, head("picked", "고른 문서", documentCount(picked(shown), of: picked(all)), normally: true) {
        for (group, section) in shown.picked.enumerated() {
            if !section.title.isEmpty { entries.append(.title(section.title, group: group)) }
            entries += section.rows.map { .row($0) }
        }
    }
    if !folded.isEmpty {
        let folders = Dictionary(grouping: folded) { $0.facts!.fold! }
        let files = Dictionary(grouping: allFolded) { $0.facts!.fold! }.mapValues(\.count)
        if head("folded", "접은 폴더 \(folders.count.formatted())곳", "소스 사본과 그림·글 파일 묶음 \(documentCount(folded.count, of: allFolded.count))개", normally: searching) {
            for (fold, rows) in folders.sorted(by: { ($0.key.place.label, $0.key.folder) < ($1.key.place.label, $1.key.folder) }) {
                let what = fold.reason == .project ? "소스 사본" : "그림·글 파일"
                if head("fold:\(fold.place):\(fold.folder)", fold.folder.isEmpty ? "문서 폴더 바로 아래" : fold.folder,
                        "\(what) \(documentCount(rows.count, of: files[fold] ?? rows.count))개", level: 1, normally: false) {
                    entries += rows.map { .row($0, level: 1) }
                }
            }
        }
    }
    if !own.isEmpty, head("found", "모든 문서", documentCount(own.count, of: allOwn.count), normally: true) {
        if byFolder {
            for g in groupByFolder(own) {
                let name = g.place == .artifact ? g.place.label : g.name.isEmpty ? "문서 폴더 바로 아래" : g.place == .repo ? "\(g.place.label) \(g.name)" : g.name
                if head("group:\(g.place):\(g.name)", name, g.rows.count.formatted(), level: 1, normally: true) { entries += g.rows.map { .row($0, level: 1) } }
            }
        } else {
            entries += own.map { .row($0) }
        }
    }
    if entries.isEmpty, searching, !(all.picked.isEmpty && all.found.isEmpty) { entries.append(.note("찾는 조건에 맞는 문서가 없습니다")) }
    return entries
}

struct DocumentSources: Sendable {
    var folderPath: @Sendable (_ team: String) -> String? = { documentsFolder(team: $0) }
    var index: @Sendable (_ team: String, _ known: TeamDocuments?) -> TeamDocuments = { readTeamDocuments(team: $0, known: $1) }
    var folder: @Sendable (_ folder: String, _ known: [FolderDocument]) -> FolderDocuments = { listFolderDocuments($0, known: $1) }
    var outputs: @Sendable (_ team: String, _ board: TaskBoardStatus?) async -> TeamOutputs = { await TeamOutputsLedger.shared.outputs(team: $0, board: $1) }
}

@MainActor @Observable final class DocumentListModel {
    struct Arrangement: Hashable {
        var list: Int
        var query: DocumentQuery
        var byFolder: Bool
        var folds: DocumentFolds
    }

    static let folderPauseAtLeast = Duration.seconds(10)
    static let folderPausePerReadingTime = 10
    static let unwatchedFolderReadEvery = Duration.seconds(300)

    var query = DocumentQuery(words: documentsFilterAtStart)
    var folds = DocumentFolds()
    var selectedID: String?
    private(set) var entries: [DocumentEntry] = []
    private(set) var shownQuery = DocumentQuery()
    private(set) var fileOpens: [Int: DocumentFileOpen] = [:]
    private(set) var index: TeamDocuments?
    private(set) var folder: FolderDocuments?
    private(set) var outputs: TeamOutputs?
    private(set) var outputsHaveBoard = false
    private(set) var listed = 0
    @ObservationIgnored var board: TaskBoardStatus?
    @ObservationIgnored private var list = TeamDocumentList()
    @ObservationIgnored private var merges = 0
    @ObservationIgnored private var team = ""
    @ObservationIgnored private let sources: DocumentSources
    @ObservationIgnored private let outputsReadEvery: Duration

    init(sources: DocumentSources = DocumentSources(), outputsReadEvery: Duration = .seconds(30)) {
        (self.sources, self.outputsReadEvery) = (sources, outputsReadEvery)
    }

    func follow(team: String, storedEditor: String) async {
        if team != self.team {
            self.team = team
            (index, folder, outputs, outputsHaveBoard, list, entries, selectedID) = (nil, nil, nil, false, TeamDocumentList(), [], nil)
        }
        async let files: Void = followFolder(storedEditor)
        async let made: Void = followOutputs()
        _ = await (files, made)
    }

    private func followFolder(_ storedEditor: String) async {
        let changed = OSAllocatedUnfairLock(initialState: false)
        var watch: FileWatch?
        defer { watch?.stop() }
        while !Task.isCancelled {
            if watch == nil { watch = sources.folderPath(team).flatMap { FileWatch(root: $0) { _ in changed.withLock { $0 = true } } } }
            changed.withLock { $0 = false }
            let started = ContinuousClock.now
            let (sources, team, known) = (sources, team, (index, folder))
            let (index, folder, opens) = await Task.detached {
                let index = sources.index(team, known.0)
                let files: [FolderDocument] = if case .listed(let files)? = known.1 { files } else { [] }
                return (index, sources.folder(index.folder, files), fileOpensByRow(index.rows, stored: storedEditor))
            }.value
            guard !Task.isCancelled else { return }
            (self.index, self.folder, fileOpens) = (index, folder, opens)
            await merge()
            let read = ContinuousClock.now
            while !Task.isCancelled, ContinuousClock.now - read < max(Self.folderPauseAtLeast, (read - started) * Self.folderPausePerReadingTime)
                || watch != nil && !changed.withLock({ $0 }) && ContinuousClock.now - read < Self.unwatchedFolderReadEvery {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func followOutputs() async {
        while !Task.isCancelled {
            let board = board, unread = outputsHaveBoard ? outputs?.unreadFamilies : nil
            let read = await sources.outputs(team, board)
            guard !Task.isCancelled else { return }
            (outputs, outputsHaveBoard) = (read, board != nil)
            await merge()
            let isGettingOn = read.unreadFamilies > 0 && read.unreadFamilies < unread ?? .max
            let next = ContinuousClock.now + (isGettingOn ? .zero : outputsReadEvery)
            while ContinuousClock.now < next, !Task.isCancelled, outputsHaveBoard || self.board == nil { try? await Task.sleep(for: .seconds(1)) }
        }
    }

    private func merge() async {
        merges += 1
        let (merge, index, folder, outputs, before) = (merges, index, folder, outputs ?? TeamOutputs(), list)
        let new = await Task.detached { () -> TeamDocumentList? in
            let files: [FolderDocument] = if case .listed(let files)? = folder { files } else { [] }
            let new = teamDocumentList(index: index, folder: files, outputs: outputs)
            return new == before ? nil : new
        }.value
        guard merge == merges, let new else { return }
        list = new
        listed += 1
    }

    func arrange(byFolder: Bool) async {
        let (list, query, folds) = (list, query, folds)
        let new = await Task.detached { documentEntries(list, query, byFolder: byFolder, folds: folds) }.value
        guard !Task.isCancelled else { return }
        if new != entries { entries = new }
        if query != shownQuery { (shownQuery, selectedID) = (query, nil) }
    }

    func arrangement(byFolder: Bool) -> Arrangement { Arrangement(list: listed, query: query, byFolder: byFolder, folds: folds) }

    var gaps: [String] {
        var gaps: [String] = []
        if folder == .missing { gaps.append("문서 폴더가 없습니다: \(index?.folder ?? "")") }
        if case .unreadable(let why)? = index?.content { gaps.append(why) }
        if let outputs {
            if !outputsHaveBoard {
                gaps.append("작업판을 아직 읽지 못했습니다. 작업판에만 적힌 문서가 빠졌을 수 있습니다.")
            } else if outputs.unreadFamilies > 0 {
                gaps.append("작업판의 작업 \(outputs.unreadFamilies)개를 아직 읽지 못했습니다. 그 작업의 보고서가 빠졌을 수 있습니다.")
            }
        } else {
            gaps.append("워커의 대화 기록을 읽는 중입니다. 작업 레포의 문서와 artifact는 다 읽은 뒤에 나옵니다.")
        }
        return gaps
    }

    func moveSelection(_ by: Int) -> String? {
        let ids = entries.filter(\.takesKeyboard).map(\.id)
        guard !ids.isEmpty else { return nil }
        let at = ids.firstIndex { $0 == selectedID } ?? (by > 0 ? -1 : ids.count)
        selectedID = ids[min(max(at + by, 0), ids.count - 1)]
        return selectedID
    }
}
