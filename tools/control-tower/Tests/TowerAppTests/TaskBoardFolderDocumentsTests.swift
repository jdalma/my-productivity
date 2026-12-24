import AppKit
import Foundation
import Testing
@testable import TowerCore
@testable import TowerApp

private func scratch() throws -> (root: String, folder: String) {
    let made = FileManager.default.temporaryDirectory.appending(path: "tower-folder-list-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: made + "/docs/example-team/reports", withIntermediateDirectories: true)
    let real = realpath(made, nil)!
    defer { free(real) }
    let root = String(cString: real), folder = root + "/docs/example-team"
    for (name, text) in [("reports/a.md", "# Report A"), ("mock.html", "<p>mock</p>"), ("picked.html", "<p>picked</p>"), ("paper.pdf", "%PDF"),
                         ("notes.txt", "notes")] {
        try text.write(toFile: "\(folder)/\(name)", atomically: true, encoding: .utf8)
    }
    try "# Secret".write(toFile: root + "/outside.md", atomically: true, encoding: .utf8)
    return (root, folder)
}

private func listed(_ folder: String) -> [DocumentRow] {
    guard case .listed(let files) = listFolderDocuments(folder) else { return [] }
    return teamDocumentList(index: nil, folder: files, outputs: TeamOutputs()).found
}

private func row(_ rows: [DocumentRow], _ relative: String) throws -> DocumentRow {
    try #require(rows.first { $0.line.link == relative })
}

private func indexRow(_ link: String, folder: String) -> DocumentRow {
    DocumentRow(id: 0, line: DocumentLine(title: link, link: link), target: documentTarget(link, folder: folder))
}

private func lines(_ path: String) -> [String] {
    ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}

@Test func aFileOfTheFolderIsALineWithItsPathAndAnIdOfItsOwn() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let rows = listed(folder)
    #expect(Set(rows.map { $0.line.link ?? "" }) == ["reports/a.md", "mock.html", "picked.html", "paper.pdf", "notes.txt"])
    let a = try row(rows, "reports/a.md")
    #expect(a.line == DocumentLine(title: "Report A", link: "reports/a.md", note: "reports/a.md"))
    #expect(a.target == .file("\(folder)/reports/a.md"))
    #expect(!a.isPicked)
    #expect(indexRow("reports/a.md", folder: folder).isPicked)
    #expect(rows.allSatisfy { $0.id < 0 })
    #expect(Set(rows.map(\.id)).count == rows.count)
    #expect(listed(folder).map(\.id) == rows.map(\.id))
}

@Test func everyDocumentOfTheFolderOpensInTheViewer() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let rows = listed(folder)
    for name in ["reports/a.md", "mock.html", "picked.html", "paper.pdf", "notes.txt"] {
        let r = try row(rows, name)
        #expect(actionOnOpen(r, folder: folder) == .showPage(DocumentPage(title: r.line.title, path: "\(folder)/\(name)", allowedFolder: folder)), "\(name)")
        #expect(documentFileOpen(r, stored: "com.example.editor") == .window, "\(name)")
        #expect(DocumentRowStyle.of(r, fileOpen: .window).help == "창 안에서 열기: \(folder)/\(name)")
    }
    #expect(fileOpensByRow(rows, stored: systemDefaultEditor).values.allSatisfy { $0 == .window })
}

@MainActor @Test func aClickOnADocumentOfTheFolderLeavesNothingInTheLog() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let log = root + "/actions.log"
    var shown: [DocumentPage] = []
    for r in listed(folder).sorted(by: { ($0.line.link ?? "") < ($1.line.link ?? "") }) {
        #expect(openDocument(r, folder: folder, stored: systemDefaultEditor, dryRun: log) { shown.append($0) } == nil)
    }
    #expect(shown.map(\.path) == ["mock.html", "notes.txt", "paper.pdf", "picked.html", "reports/a.md"].map { "\(folder)/\($0)" })
    #expect(lines(log).isEmpty)
}

@Test func aFileOfTheFolderReplacedSinceItWasListedDoesNotOpen() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fm = FileManager.default
    let rows = listed(folder)
    let a = try row(rows, "reports/a.md"), paper = try row(rows, "paper.pdf")

    try fm.removeItem(atPath: "\(folder)/reports/a.md")
    #expect(actionOnOpen(a, folder: folder) == DocumentAction.none)
    try fm.createSymbolicLink(atPath: "\(folder)/reports/a.md", withDestinationPath: "\(root)/outside.md")
    #expect(actionOnOpen(a, folder: folder) == DocumentAction.none)

    try "x".write(toFile: "\(folder)/run.command", atomically: true, encoding: .utf8)
    try fm.removeItem(atPath: "\(folder)/paper.pdf")
    try fm.createSymbolicLink(atPath: "\(folder)/paper.pdf", withDestinationPath: "\(folder)/run.command")
    #expect(actionOnOpen(paper, folder: folder) == DocumentAction.none, "what the name leads to now is no document")
}

@Test func aDocumentOfARepositoryOpensOnlyWhileItIsStillInItsFolder() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let work = root + "/work/repo/docs", fm = FileManager.default
    try fm.createDirectory(atPath: work, withIntermediateDirectories: true)
    try "# Made".write(toFile: work + "/made.md", atomically: true, encoding: .utf8)
    let made = OutputDocument(path: work + "/made.md", kind: .markdown, title: "Made", worker: "alpha", modified: Date())
    let r = try #require(teamDocumentList(index: nil, folder: [], outputs: TeamOutputs(documents: [made])).found.first)
    #expect(actionOnOpen(r, folder: folder) == .showPage(DocumentPage(title: "Made", path: work + "/made.md", allowedFolder: work)))
    try fm.removeItem(atPath: work + "/made.md")
    try fm.createSymbolicLink(atPath: work + "/made.md", withDestinationPath: root + "/outside.md")
    #expect(actionOnOpen(r, folder: folder) == DocumentAction.none)
}

@Test func anArtifactOpensInTheViewerWithOrWithoutItsPage() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let kept = root + "/kept.html", address = "https://claude.ai/artifact/example"
    try "<p>kept".write(toFile: kept, atomically: true, encoding: .utf8)
    func opened(_ source: ArtifactSource?, address: String = address) throws -> (row: DocumentRow, page: DocumentPage) {
        let a = PublishedArtifact(address: address, title: "Example page", worker: "beta", publishedAt: Date(), source: source)
        let r = try #require(teamDocumentList(index: nil, folder: [], outputs: TeamOutputs(artifacts: [a])).found.first)
        guard case .showPage(let page) = actionOnOpen(r, folder: folder) else { throw CancellationError() }
        return (r, page)
    }
    let web = try #require(URL(string: address))
    let same = try opened(ArtifactSource(path: kept, matchesPublished: true))
    #expect(same.page == DocumentPage(title: "Example page", path: kept, allowedFolder: root, webAddress: web))
    #expect(documentMarks(same.row, state: nil, shown: nil).isEmpty)
    #expect(documentMarks(same.row, state: nil, shown: same.page) == ["보는 중"])
    #expect(documentMenuItems(same.row) == [.copyPath(kept), .reveal(kept), .copyLink(address)])

    let changed = try opened(ArtifactSource(path: kept, matchesPublished: false))
    #expect(changed.page.mayDifferFromPublished)
    #expect(documentMarks(changed.row, state: nil, shown: nil) == ["게시한 내용과 다를 수 있음"])

    let gone = try opened(nil)
    #expect(gone.page == DocumentPage(title: "Example page", path: nil, allowedFolder: "", webAddress: web))
    #expect(documentMarks(gone.row, state: nil, shown: gone.page) == ["원본 없음", "보는 중"])
    #expect(documentMenuItems(gone.row) == [.copyLink(address)])
    guard case .unreadable(let why) = readForViewer(gone.page) else { Issue.record("a page was read"); return }
    #expect(why.contains("원본이 남아 있지 않습니다"))
    #expect(openElsewhere(gone.page, stored: "", dryRun: root + "/log") { _ in } == nil)
    #expect(lines(root + "/log").isEmpty)

    #expect(try opened(nil, address: "x-example://run").page.webAddress == nil, "no button for an address that is not of the web")
}
