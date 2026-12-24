import Foundation
import Testing
@testable import TowerCore

private func scratch() throws -> (root: String, folder: String) {
    let made = NSTemporaryDirectory() + "tower-folder-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: made + "/docs/example-team", withIntermediateDirectories: true)
    let root = try #require(realpath(made, nil).map { p in defer { free(p) }; return String(cString: p) })
    return (root, root + "/docs/example-team")
}

private func write(_ path: String, _ text: String = "x", at time: TimeInterval? = nil) throws {
    let fm = FileManager.default
    try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    if let time { try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: path) }
}

private func listed(_ d: FolderDocuments) -> [FolderDocument] {
    if case .listed(let docs) = d { return docs }
    return []
}

@Test func aDocumentIsOfAKindByItsEnding() {
    #expect(DocumentKind(path: "/a/report.md") == .markdown)
    #expect(DocumentKind(path: "/a/REPORT.MD") == .markdown)
    #expect(DocumentKind(path: "/a/mock.html") == .html)
    #expect(DocumentKind(path: "/a/mock.HTM") == .html)
    #expect(DocumentKind(path: "/a/paper.pdf") == .pdf)
    for name in ["shot.png", "a.jpg", "a.JPEG", "a.gif", "a.webp", "x.svg", "flow.excalidraw.svg"] {
        #expect(DocumentKind(path: "/a/\(name)") == .image, "\(name)")
    }
    for name in ["notes.txt", "table.csv", "data.json", "out.log", "x.md.txt"] {
        #expect(DocumentKind(path: "/a/\(name)") == .text, "\(name)")
    }
    for name in ["run.sh", "run.command", "x.xhtml", "x.zip", "main.swift", "md", "README"] {
        #expect(DocumentKind(path: "/a/\(name)") == nil, "\(name)")
    }
}

@Test func theFolderListsItsDocumentsHoweverDeepNewestFirst() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try write("\(folder)/index.md", "# the index", at: 900)
    try write("\(folder)/top.md", "# Top", at: 100)
    try write("\(folder)/reports/a.md", "intro\n\n## Report A\n", at: 300)
    try write("\(folder)/reports/deep/er/b.md", "no heading here", at: 200)
    try write("\(folder)/design/mock.html", "<h1>not read</h1>", at: 400)
    try write("\(folder)/design/paper.pdf", "%PDF", at: 50)
    for name in ["tools/run.sh", "reports/main.swift", "reports/.hidden.md", ".git/x.md"] {
        try write("\(folder)/\(name)", "# never", at: 999)
    }
    let docs = listed(listFolderDocuments(folder))
    #expect(docs.map(\.relative) == ["design/mock.html", "reports/a.md", "reports/deep/er/b.md", "top.md", "design/paper.pdf"])
    #expect(docs.map(\.title) == ["mock.html", "Report A", "b.md", "Top", "paper.pdf"])
    #expect(docs.map(\.kind) == [.html, .markdown, .markdown, .markdown, .pdf])
    #expect(docs.map(\.path) == docs.map { "\(folder)/\($0.relative)" })
    #expect(docs[1].stamp.modified == Date(timeIntervalSince1970: 300))
}

@Test func aSymbolicLinkIsNeitherFollowedNorListed() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fm = FileManager.default
    try write("\(root)/outside/secret.md", "# Secret")
    try write("\(folder)/reports/real.md", "# Real")
    try fm.createSymbolicLink(atPath: "\(folder)/escape.md", withDestinationPath: "\(root)/outside/secret.md")
    try fm.createSymbolicLink(atPath: "\(folder)/away", withDestinationPath: "\(root)/outside")
    try fm.createSymbolicLink(atPath: "\(folder)/inside.md", withDestinationPath: "\(folder)/reports/real.md")
    try fm.createSymbolicLink(atPath: "\(folder)/again", withDestinationPath: "\(folder)/reports")
    #expect(listed(listFolderDocuments(folder)).map(\.relative) == ["reports/real.md"])
    #expect(markdownTitle("\(folder)/escape.md") == nil)
}

@Test func aFolderThatIsNotThereOrHoldsNoDocumentSaysSo() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    #expect(listFolderDocuments(folder + "/nowhere") == .missing)
    try write("\(folder)/a-file", "x")
    #expect(listFolderDocuments(folder + "/a-file") == .missing)
    try write("\(folder)/index.md", "# only the index")
    #expect(listFolderDocuments(folder) == .listed([]))
}

@Test func aTitleIsReadAgainOnlyWhenTheFileChanged() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try write("\(folder)/a.md", "# A", at: 100)
    try write("\(folder)/b.md", "# B", at: 200)
    var reads: [String] = []
    func title(_ path: String) -> String? {
        reads.append((path as NSString).lastPathComponent)
        return markdownTitle(path)
    }
    let first = listed(listFolderDocuments(folder, title: title))
    #expect(reads.sorted() == ["a.md", "b.md"])
    reads = []
    #expect(listed(listFolderDocuments(folder, known: first, title: title)) == first)
    #expect(reads.isEmpty)
    try write("\(folder)/a.md", "# A, changed", at: 300)
    let third = listed(listFolderDocuments(folder, known: first, title: title))
    #expect(reads == ["a.md"])
    #expect(third.map(\.title) == ["A, changed", "B"])
}

@Test func aTitleIsTheFirstHeadingOutsideCode() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    func title(_ text: String) throws -> String? {
        try write("\(folder)/t.md", text)
        return markdownTitle("\(folder)/t.md")
    }
    #expect(try title("# T1 — **bold** `code`\n\n## later") == "T1 — bold code")
    #expect(try title("```sh\n# a comment\n```\n\n### Third level ###\n") == "Third level")
    #expect(try title("#not a heading\n\ntext") == nil)
    #expect(try title("") == nil)
    #expect(try title(String(repeating: "x\n", count: titleReadLimit) + "# too far") == nil)
    #expect(markdownTitle("\(folder)/nowhere.md") == nil)
    #expect(markdownTitle(folder) == nil)
}

@Test func aListedFileOpensOnlyWhileItsRealPathIsInTheFolder() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fm = FileManager.default
    try write("\(root)/outside/secret.md", "# Secret")
    try write("\(folder)/reports/a.md", "# A")
    #expect(documentTarget(path: "\(folder)/reports/a.md", folder: folder) == .file("\(folder)/reports/a.md"))
    try fm.removeItem(atPath: "\(folder)/reports/a.md")
    #expect(documentTarget(path: "\(folder)/reports/a.md", folder: folder) == .missing("\(folder)/reports/a.md"))
    try fm.createSymbolicLink(atPath: "\(folder)/reports/a.md", withDestinationPath: "\(root)/outside/secret.md")
    #expect(documentTarget(path: "\(folder)/reports/a.md", folder: folder) == .blocked(.outside))
    try fm.removeItem(atPath: "\(folder)/reports")
    try fm.createSymbolicLink(atPath: "\(folder)/reports", withDestinationPath: "\(root)/outside")
    try write("\(root)/outside/a.md", "# moved")
    #expect(documentTarget(path: "\(folder)/reports/a.md", folder: folder) == .blocked(.outside))
}

@Test func aCopyOfASourceProjectIsMarkedByItsTopmostFolder() throws {
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try write("\(folder)/package.json", "{}")
    for name in ["analysis/cloned/.git/HEAD", "analysis/cloned/docs/a.md", "analysis/cloned/web/package.json", "analysis/cloned/web/b.md",
                 "analysis/notes.md", "spikes/T1/Package.swift", "spikes/T1/c.md", "spikes/T2/node_modules/lib/d.md", "spikes/T2/e.md"] {
        try write("\(folder)/\(name)")
    }
    let projects = Dictionary(uniqueKeysWithValues: listed(listFolderDocuments(folder)).map { ($0.relative, $0.project) })
    #expect(projects == ["package.json": nil, "analysis/cloned/docs/a.md": "analysis/cloned", "analysis/cloned/web/package.json": "analysis/cloned",
                         "analysis/cloned/web/b.md": "analysis/cloned", "analysis/notes.md": nil, "spikes/T1/c.md": "spikes/T1",
                         "spikes/T2/node_modules/lib/d.md": "spikes/T2/node_modules", "spikes/T2/e.md": nil])
}

private let docsFixture = URL(fileURLWithPath: #filePath)
    .appending(path: "../../../scripts/test-instance/docs-fixture.py").standardized.path

private func fixtureFolder(_ mode: String? = nil) throws -> (t: String, folder: String) {
    let made = FileManager.default.temporaryDirectory.appending(path: "tower-folder-fixture-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: made + "/my-team/sessions", withIntermediateDirectories: true)
    let t = try #require(realpath(made, nil).map { p in defer { free(p) }; return String(cString: p) })
    let r = try runCommand(["python3", docsFixture, t], timeout: 120, env: mode.map { ["CT_TEST_DOCS": $0] } ?? [:],
                           unset: mode == nil ? ["CT_TEST_DOCS"] : [])
    #expect(r.status == 0, "\(r.stderr)")
    return (t, t + "/my-team/docs/example-team")
}

@Test func theFixturesFolderListsItsDocumentsAndNothingElse() throws {
    let (t, folder) = try fixtureFolder()
    defer { try? FileManager.default.removeItem(atPath: t) }
    let docs = listed(listFolderDocuments(folder))
    #expect(docs.count == 58)
    #expect(DocumentKind.allCases.map { k in "\(k.rawValue) \(docs.filter { $0.kind == k }.count)" }
        == ["markdown 42", "html 2", "pdf 1", "image 9", "text 3", "excalidraw 1"])
    let found = teamDocumentList(index: [], folder: docs, outputs: TeamOutputs()) { _ in nil }.found
    #expect(groupByFolder(found.filter { $0.facts?.fold == nil }).map { "\($0.name) \($0.rows.count)" }
        == [" 1", "design 7", "reports 34", "review 3", "tickets 5"])
    #expect(Set(found.compactMap { $0.facts?.fold }) == [DocumentFold(place: .folder, folder: "research/example-source", reason: .project),
                                                         DocumentFold(place: .folder, folder: "reports/example-shots", reason: .bulk)])
    #expect(docs.prefix(3).map(\.relative) == ["reports/example-data.json", "reports/example-output.txt", "reports/example-report-10.md"])
    #expect(docs.first { $0.relative == "tickets/example-ticket-without-a-heading.md" }?.title == "example-ticket-without-a-heading.md")
    #expect(docs.first { $0.relative == "reports/example-report-10.md" }?.title == "Example report 10")
    for name in ["index.md", "escape.md", "reports/.example-hidden.md", "tools/example.command"] {
        #expect(!docs.contains { $0.relative == name }, "\(name)")
    }
    #expect(FileManager.default.fileExists(atPath: "\(folder)/reports/.example-hidden.md"))
    #expect(docs.allSatisfy { $0.title.lowercased().contains("example") })
}

@Test func theFixturesFolderIsEmptyWithoutAnIndexOrWithAnEmptyOne() throws {
    for mode in ["none", "empty"] {
        let (t, folder) = try fixtureFolder(mode)
        defer { try? FileManager.default.removeItem(atPath: t) }
        #expect(listFolderDocuments(folder) == .listed([]), "\(mode)")
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["TOWER_DOCS_TEAM"] != nil))
func theRealFolderOfATeamLists() throws {
    let team = try #require(ProcessInfo.processInfo.environment["TOWER_DOCS_TEAM"])
    let folder = try #require(documentsFolder(team: team, base: stateRootBase()))
    let clock = ContinuousClock()
    var first: [FolderDocument] = []
    let cold = clock.measure { first = listed(listFolderDocuments(folder)) }
    var second: [FolderDocument] = []
    var reads = 0
    let warm = clock.measure { second = listed(listFolderDocuments(folder, known: first) { reads += 1; return markdownTitle($0) }) }
    #expect(!first.isEmpty)
    #expect(second.map(\.relative) == first.map(\.relative))
    let kinds = DocumentKind.allCases.map { k in "\(k.rawValue) \(first.filter { $0.kind == k }.count)" }.joined(separator: ", ")
    print("real folder \(folder): \(first.count) documents (\(kinds)); first read \(cold), next read \(warm) with \(reads) titles read again")
    var list = TeamDocumentList()
    let merge = clock.measure { list = teamDocumentList(index: nil, folder: first, outputs: TeamOutputs()) }
    #expect(list.found.count == first.count)
    var matches = 0
    let search = clock.measure { matches = list.filtered(DocumentQuery(words: "report 1")).found.count }
    let folds = Set(list.found.compactMap { $0.facts?.fold })
    print("lines of their own \(list.found.filter { $0.facts?.fold == nil }.count), folded folders \(folds.count); merge \(merge), search \(search) with \(matches) matches")
}

@Test func anExcalidrawDrawingIsADocumentByItsEnding() throws {
    // T218 (D#17): `.excalidraw` only; Excalidraw's Markdown and SVG exports keep their own kinds
    #expect(DocumentKind(path: "/a/flow.excalidraw") == .excalidraw)
    #expect(DocumentKind(path: "/a/FLOW.Excalidraw") == .excalidraw)
    #expect(DocumentKind(path: "/a/flow.excalidraw.md") == .markdown)
    #expect(DocumentKind(path: "/a/flow.excalidrawlib") == nil)
    let (root, folder) = try scratch()
    defer { try? FileManager.default.removeItem(atPath: root) }
    try write("\(folder)/design/flow.excalidraw", #"{"type":"excalidraw","elements":[]}"#, at: 200)
    try write("\(folder)/notes.md", "# Notes", at: 100)
    let docs = listed(listFolderDocuments(folder))
    #expect(docs.map(\.relative) == ["design/flow.excalidraw", "notes.md"])
    #expect(docs.map(\.title) == ["flow.excalidraw", "Notes"])  // a drawing's title is its file's name
    #expect(docs.map(\.kind) == [.excalidraw, .markdown])
}
