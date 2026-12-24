import Foundation
import os
import Testing
@testable import TowerApp
@testable import TowerCore
import TowerTestSupport

private let docs = "/state/docs/example-team"

private func file(_ relative: String, at time: TimeInterval = 0, project: String? = nil) -> FolderDocument {
    FolderDocument(path: "\(docs)/\(relative)", relative: relative, kind: DocumentKind(path: relative)!, title: relative,
                   stamp: FileStamp(modified: Date(timeIntervalSince1970: time), size: 1), project: project)
}

private func index(_ links: [String], content: DocumentIndexContent = .groups([])) -> TeamDocuments {
    let rows = links.enumerated().map { DocumentRow(id: $0, line: DocumentLine(title: "picked \($1)", link: $1), target: .file("\(docs)/\($1)")) }
    return TeamDocuments(folder: docs, indexPath: docs + "/index.md", stamp: nil, content: content, sections: rows.isEmpty ? [] : [DocumentSection(title: "Group", rows: rows)])
}

private let sample = teamDocumentList(index: index(["reports/T1-1.md"]), folder: [
    file("reports/T1-1.md", at: 9), file("reports/T2-1.md", at: 8), file("notes.md", at: 7),
    file("src/README.md", project: "src"), file("src/docs/guide.md", project: "src"),
] + (1...5).map { file("reports/shots/\($0).png") }, outputs: TeamOutputs())

private func words(_ entries: [DocumentEntry]) -> [String] {
    entries.map { e in
        switch e {
        case .head(_, let h): "\(h.open ? "▾" : "▸")\(h.level) \(h.title) | \(h.detail)"
        case .title(let t, _): "# \(t)"
        case .row(let r, _): r.line.title
        case .note(let t): "! \(t)"
        }
    }
}

@Test func theListStartsWithWhatWasPickedAndNamesTheFoldedFolders() {
    #expect(words(documentEntries(sample, DocumentQuery(), byFolder: false, folds: DocumentFolds())) == [
        "▾0 고른 문서 | 1", "# Group", "picked reports/T1-1.md", "▸0 접은 폴더 2곳 | 소스 사본과 그림·글 파일 묶음 7개",
        "▾0 모든 문서 | 2", "reports/T2-1.md", "notes.md",
    ])
}

@Test func aFoldedFolderOpensToItsFiles() {
    var folds = DocumentFolds()
    folds.set("folded", open: true)
    folds.set("fold:folder:src", open: true)
    folds.set("picked", open: false)
    folds.set("group:folder:reports", open: false)
    #expect(words(documentEntries(sample, DocumentQuery(), byFolder: true, folds: folds)) == [
        "▸0 고른 문서 | 1", "▾0 접은 폴더 2곳 | 소스 사본과 그림·글 파일 묶음 7개", "▸1 reports/shots | 그림·글 파일 5개",
        "▾1 src | 소스 사본 2개", "src/README.md", "src/docs/guide.md",
        "▾0 모든 문서 | 2", "▾1 문서 폴더 바로 아래 | 1", "notes.md", "▸1 reports | 1",
    ])
}

@Test func aSearchSaysHowManyMatchInAFoldedFolder() {
    #expect(words(documentEntries(sample, DocumentQuery(words: "guide"), byFolder: false, folds: DocumentFolds())) == [
        "▾0 접은 폴더 1곳 | 소스 사본과 그림·글 파일 묶음 1/7개", "▸1 src | 소스 사본 1/2개",
    ])
    #expect(words(documentEntries(sample, DocumentQuery(words: "T1"), byFolder: false, folds: DocumentFolds()))
        == ["▾0 고른 문서 | 1", "# Group", "picked reports/T1-1.md"])
    #expect(words(documentEntries(sample, DocumentQuery(words: "none"), byFolder: false, folds: DocumentFolds())) == ["! 찾는 조건에 맞는 문서가 없습니다"])
    #expect(documentEntries(TeamDocumentList(), DocumentQuery(), byFolder: false, folds: DocumentFolds()).isEmpty)
}

@Test func everyFileIsAnEntryOrCountedInAFoldedFolder() {
    var folds = DocumentFolds()
    for id in ["folded", "fold:folder:src", "fold:folder:reports/shots"] { folds.set(id, open: true) }
    for byFolder in [false, true] {
        let entries = documentEntries(sample, DocumentQuery(), byFolder: byFolder, folds: folds)
        #expect(entries.filter { if case .row = $0 { true } else { false } }.count == 10)
        #expect(Set(entries.map(\.id)).count == entries.count)
    }
}

@Test func twoGroupsOfOneNameAreTwoHeadings() {
    let rows = (0...1).map { DocumentRow(id: $0, line: DocumentLine(title: "\($0)", link: "\($0).md"), target: .file("/\($0).md")) }
    let list = TeamDocumentList(picked: rows.map { DocumentSection(title: "Group", rows: [$0]) })
    let entries = documentEntries(list, DocumentQuery(), byFolder: false, folds: DocumentFolds())
    #expect(words(entries) == ["▾0 고른 문서 | 2", "# Group", "0", "# Group", "1"])
    #expect(Set(entries.map(\.id)).count == entries.count)
}

@Test func aLineSaysItsKindPlaceWorkerAndTasks() {
    let d = OutputDocument(path: "/work/repo/docs/T3-plan.md", kind: .markdown, title: "Plan", worker: "gamma", tasks: ["T9"], modified: Date())
    let l = teamDocumentList(index: [], folder: [file("mock.html")], outputs: TeamOutputs(documents: [d])) { _ in "/work/repo" }
    #expect(l.found.map(documentDetails) == [["Markdown", "작업 레포", "gamma", "T3", "T9", "repo/docs/T3-plan.md"], ["HTML", "팀 폴더", "mock.html"]])
    let link = DocumentRow(id: 0, line: DocumentLine(title: "a", link: "https://example.com", note: "a note"), target: .web(URL(string: "https://example.com")!))
    #expect(documentDetails(link) == ["a note"])
}

@MainActor private func until(_ done: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(testPatience)
    while !done() {
        if Date() > end { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

private let emptyBoard = TaskBoardStatus(tasks: [], workers: [], openFindings: [], recent: [], announcements: [])

@MainActor @Test func theListShowsTheFolderBeforeTheTranscriptsAndTheBoardAreRead() async throws {
    let (gate, open) = AsyncStream.makeStream(of: Void.self)
    let asked = OSAllocatedUnfairLock(initialState: [Bool]())
    let model = DocumentListModel(sources: DocumentSources(
        folderPath: { _ in nil }, index: { _, _ in index([]) }, folder: { _, _ in .listed([file("a.md")]) },
        outputs: { _, board in
            if asked.withLock({ $0.append(board != nil); return $0.count }) == 1 { for await _ in gate { break } }
            let made = OutputDocument(path: "/work/repo/b.md", kind: .markdown, title: "b.md", worker: "alpha", modified: .distantPast)
            return TeamOutputs(documents: [made], unreadFamilies: board == nil ? 0 : 2)
        }))
    let following = Task { await model.follow(team: "example-team", storedEditor: "") }
    defer { following.cancel() }
    func shown() async -> [String] {
        await model.arrange(byFolder: false)
        return words(model.entries)
    }
    #expect(await until { model.listed == 1 })
    #expect(await shown() == ["▾0 모든 문서 | 1", "a.md"])
    #expect(model.gaps == ["워커의 대화 기록을 읽는 중입니다. 작업 레포의 문서와 artifact는 다 읽은 뒤에 나옵니다."])

    open.yield()
    #expect(await until { model.outputs != nil && model.listed == 2 })
    #expect(await shown() == ["▾0 모든 문서 | 2", "a.md", "b.md"])
    #expect(model.gaps == ["작업판을 아직 읽지 못했습니다. 작업판에만 적힌 문서가 빠졌을 수 있습니다."])

    model.board = emptyBoard
    #expect(await until { model.outputsHaveBoard }, "the board's arrival is reason enough to look again")
    #expect(model.gaps == ["작업판의 작업 2개를 아직 읽지 못했습니다. 그 작업의 보고서가 빠졌을 수 있습니다."])
    #expect(asked.withLock { $0 }.prefix(2) == [false, true])
}

@MainActor @Test func tasksLeftUnreadAreReadWithoutAPause() async {
    let left = OSAllocatedUnfairLock(initialState: 4)
    let model = DocumentListModel(sources: DocumentSources(
        folderPath: { _ in nil }, index: { _, _ in index([]) }, folder: { _, _ in .listed([]) },
        outputs: { _, board in TeamOutputs(unreadFamilies: board == nil ? 0 : left.withLock { $0 -= 1; return $0 }) }))
    let following = Task { await model.follow(team: "example-team", storedEditor: "") }
    defer { following.cancel() }
    #expect(await until { model.outputs != nil })
    let arrived = ContinuousClock.now
    model.board = emptyBoard
    #expect(await until { model.outputsHaveBoard && model.outputs?.unreadFamilies == 0 })
    #expect(ContinuousClock.now - arrived < DocumentListModel.outputsReadEvery)
}

@MainActor @Test func whatCouldNotBeReadIsSaid() async {
    let model = DocumentListModel(sources: DocumentSources(
        folderPath: { _ in nil }, index: { _, _ in index([], content: .unreadable("목록 파일을 읽지 못했습니다")) }, folder: { _, _ in .missing },
        outputs: { _, _ in TeamOutputs() }))
    model.board = emptyBoard
    let following = Task { await model.follow(team: "example-team", storedEditor: "") }
    defer { following.cancel() }
    #expect(await until { model.folder != nil && model.outputs != nil })
    #expect(model.gaps == ["문서 폴더가 없습니다: \(docs)", "목록 파일을 읽지 못했습니다"])
}

@MainActor @Test func theArrowsGoThroughLinesAndHeads() async {
    let model = DocumentListModel(sources: DocumentSources(folderPath: { _ in nil }, index: { _, _ in index([]) },
                                                           folder: { _, _ in .listed([file("a.md", at: 2), file("b.md", at: 1)]) }, outputs: { _, _ in TeamOutputs() }))
    let following = Task { await model.follow(team: "example-team", storedEditor: "") }
    defer { following.cancel() }
    #expect(await until { model.listed == 1 })
    await model.arrange(byFolder: false)
    let ids = model.entries.map(\.id)
    #expect(ids.count == 3)
    #expect([1, 1, 1, 1, -1].map { model.moveSelection($0) } == [ids[0], ids[1], ids[2], ids[2], ids[1]])
    model.query.words = "b.md"
    await model.arrange(byFolder: false)
    #expect((model.shownQuery, model.selectedID) == (model.query, nil), "a search starts at its first match")
}
