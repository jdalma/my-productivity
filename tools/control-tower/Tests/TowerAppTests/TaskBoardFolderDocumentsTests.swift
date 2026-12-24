import AppKit
import Foundation
import Testing
import TowerCore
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
    return folderRows(files)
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
    #expect(a.isFromFolder)
    #expect(!indexRow("reports/a.md", folder: folder).isFromFolder)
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
        #expect(actionOnOpen(r, folder: folder) == .showPage("\(folder)/\(name)"), "\(name)")
        #expect(documentFileOpen(r, stored: "com.example.editor") == .window, "\(name)")
        #expect(DocumentRowStyle.of(r, fileOpen: .window).help == "창 안에서 열기: \(folder)/\(name)")
    }
    #expect(fileOpensByRow(rows, stored: systemDefaultEditor).values.allSatisfy { $0 == .window })
}

@MainActor @Test func aClickOnADocumentOfTheFolderLeavesNothingInTheLog() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let log = root + "/actions.log"
    var shown: [String] = []
    for r in listed(folder).sorted(by: { ($0.line.link ?? "") < ($1.line.link ?? "") }) {
        #expect(openDocument(r, folder: folder, stored: systemDefaultEditor, dryRun: log) { shown.append($0) } == nil)
    }
    #expect(shown == ["mock.html", "notes.txt", "paper.pdf", "picked.html", "reports/a.md"].map { "\(folder)/\($0)" })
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

@Test func theFoldersLinesAreBlocksByTimeOrByFolder() {
    func made(_ relative: String) -> DocumentRow {
        DocumentRow(id: folderRowID(relative), line: DocumentLine(title: relative, link: relative, note: relative),
                    target: .file("/docs/\(relative)"), origin: .folder(modified: Date(timeIntervalSince1970: 0)))
    }
    let rows = ["reports/3.md", "top.md", "review/1.md", "reports/deep/2.md", "reports/1.md"].map(made)
    #expect(documentBlocks([], byFolder: false).isEmpty)
    #expect(documentBlocks([], byFolder: true).isEmpty)

    let byTime = documentBlocks(rows, byFolder: false, limit: 2)
    #expect(byTime == [DocumentBlock(key: .byTime, count: 5, shown: Array(rows.prefix(2)), more: 3, folded: false)])
    #expect(documentBlocks(rows, byFolder: false, expanded: [.byTime], limit: 2).first?.shown == rows)
    #expect(documentBlocks(rows, byFolder: false, folded: [.byTime], limit: 2).first?.shown.count == 2)

    let byFolder = documentBlocks(rows, byFolder: true, limit: 2)
    #expect(byFolder.map(\.folderName) == ["", "reports", "review"])
    #expect(byFolder.map(\.count) == [1, 3, 1])
    #expect(byFolder[1].shown.map { $0.line.link } == ["reports/3.md", "reports/deep/2.md"])
    #expect(byFolder.map(\.more) == [0, 1, 0])
    let folded = documentBlocks(rows, byFolder: true, folded: [.folder("reports")], expanded: [.folder("reports")], limit: 2)
    #expect(folded[1] == DocumentBlock(key: .folder("reports"), count: 3, shown: [], more: 0, folded: true))
    #expect(documentBlocks(rows, byFolder: true, expanded: [.folder("reports")], limit: 2)[1].shown.count == 3)
    #expect(documentBlocks(rows, byFolder: true).allSatisfy { $0.more == 0 })
}

@Test func aLineOfTheFolderSaysWhenItChangedAndThatItIsPicked() {
    let date = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 7, minute: 5))!
    let fromFolder = DocumentRow(id: -1, line: DocumentLine(title: "A", link: "reports/a.md", note: "reports/a.md"),
                                 target: .file("/docs/reports/a.md"), origin: .folder(modified: date))
    let fromIndex = DocumentRow(id: 0, line: DocumentLine(title: "A", link: "reports/a.md"), target: .file("/docs/reports/a.md"))
    #expect(lineMarks(fromFolder, state: nil, picked: [], shownPagePath: nil) == ["03/09 07:05"])
    #expect(lineMarks(fromFolder, state: nil, picked: ["/docs/reports/a.md"], shownPagePath: nil) == ["03/09 07:05", "고른 문서"])
    #expect(lineMarks(fromFolder, state: nil, picked: [], shownPagePath: "/docs/reports/a.md") == ["03/09 07:05", "보는 중"])
    #expect(lineMarks(fromFolder, state: "열 수 없음", picked: [], shownPagePath: "/docs/reports/a.md") == ["03/09 07:05", "열 수 없음"])
    #expect(lineMarks(fromIndex, state: nil, picked: ["/docs/reports/a.md"], shownPagePath: nil).isEmpty)
    #expect(lineMarks(fromIndex, state: "파일 없음", picked: [], shownPagePath: nil) == ["파일 없음"])
    #expect(lineMarks(fromIndex, state: nil, picked: [], shownPagePath: "/docs/reports/a.md") == ["보는 중"])
    #expect(documentCount(12, of: 12) == "12")
    #expect(documentCount(3, of: 12) == "3/12")
    #expect(documentCount(0, of: 12) == "0/12")
}
