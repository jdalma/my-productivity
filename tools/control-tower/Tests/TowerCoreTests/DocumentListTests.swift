import Foundation
import Testing
@testable import TowerCore

private let docs = "/state/docs/example-team"

private func file(_ relative: String, at time: TimeInterval = 0, project: String? = nil) -> FolderDocument {
    FolderDocument(path: "\(docs)/\(relative)", relative: relative, kind: DocumentKind(path: relative)!, title: "Title of \(relative)",
                   stamp: FileStamp(modified: Date(timeIntervalSince1970: time), size: 1), project: project)
}

private func made(_ path: String, by worker: String? = "alpha", tasks: [String] = [], at time: TimeInterval = 0) -> OutputDocument {
    OutputDocument(path: path, kind: DocumentKind(path: path)!, title: "Title of \(path)", worker: worker, tasks: tasks, modified: Date(timeIntervalSince1970: time))
}

private func published(_ name: String, from source: String? = nil, matches: Bool = true, at time: TimeInterval = 0) -> PublishedArtifact {
    PublishedArtifact(address: "https://claude.ai/artifact/\(name)", title: "Page \(name)", worker: "beta", publishedAt: Date(timeIntervalSince1970: time),
                      source: source.map { ArtifactSource(path: $0, matchesPublished: matches) })
}

private func list(_ folder: [FolderDocument] = [], _ outputs: TeamOutputs = TeamOutputs(), index: [String] = []) -> TeamDocumentList {
    let rows = index.enumerated().map { i, link in
        DocumentRow(id: i, line: DocumentLine(title: "Picked \(i)", link: link, note: "why"),
                    target: link.hasPrefix("https:") ? .web(URL(string: link)!) : .file("\(docs)/\(link)"))
    }
    return teamDocumentList(index: rows.isEmpty ? [] : [DocumentSection(title: "Group", rows: rows)], folder: folder, outputs: outputs) {
        $0.hasPrefix("/work/repo/") ? "/work/repo" : nil
    }
}

private func shown(_ l: TeamDocumentList) -> [String] { l.found.filter { $0.facts?.fold == nil }.map(\.line.note) }

@Test func aDocumentIsOneLineWhicheverWaysItIsFound() throws {
    let l = list([file("reports/a.html", at: 30)],
                 TeamOutputs(documents: [made("/work/repo/docs/b.html", at: 20)],
                             artifacts: [published("a", from: "\(docs)/reports/a.html"), published("b", from: "/work/repo/docs/b.html"),
                                         published("kept", from: "/app/pages/kept.html", at: 40), published("gone", at: 10)]))
    #expect(l.found.map(\.line.title) == ["Page kept", "Title of reports/a.html", "Title of /work/repo/docs/b.html", "Page gone"])
    #expect(l.found.map { $0.facts?.places } == [[.artifact], [.folder, .artifact], [.repo, .artifact], [.artifact]])
    #expect(l.found.map { $0.facts?.artifact?.title } == ["Page kept", "Page a", "Page b", "Page gone"])
    let gone = try #require(URL(string: "https://claude.ai/artifact/gone"))
    #expect(l.found.map(\.target) == [.file("/app/pages/kept.html"), .file("\(docs)/reports/a.html"), .file("/work/repo/docs/b.html"), .web(gone)])
    #expect(Set(l.found.map(\.id)).count == 4)
    #expect(l.found.allSatisfy { !$0.isPicked })
}

@Test func aLineKnowsWhoMadeItItsTasksAndWhereItIs() throws {
    let l = list([file("reports/T12-raw/T7-2.md", at: 3), file("notes.md", at: 2), file("reports/plan-T9x.md", at: 1)],
                 TeamOutputs(documents: [made("/work/repo/docs/T3.md", by: "gamma", tasks: ["T20", "T3"], at: 4), made("/else/x.md", by: nil)],
                             folderCredits: ["\(docs)/notes.md": DocumentCredit(worker: "beta", tasks: ["T5"])]))
    #expect(l.found.map(\.line.note) == ["repo/docs/T3.md", "reports/T12-raw/T7-2.md", "notes.md", "reports/plan-T9x.md", "else/x.md"])
    #expect(l.found.map { $0.facts?.tasks } == [["T3", "T20"], ["T7", "T12"], ["T5"], [], []])
    #expect(l.found.map { $0.facts?.worker } == ["gamma", nil, "beta", nil, nil])
    #expect(l.found.map { $0.facts?.modified.timeIntervalSince1970 } == [4, 3, 2, 1, 0])
    #expect(l.found.first?.line.link == "/work/repo/docs/T3.md")
}

@Test func aPickedDocumentIsNotListedAgain() throws {
    let l = list([file("reports/a.md"), file("b.md")], TeamOutputs(artifacts: [published("a"), published("b")]),
                 index: ["reports/a.md", "https://claude.ai/artifact/a", "https://example.com", "none.md"])
    #expect(l.picked.map(\.title) == ["Group"])
    let picked = try #require(l.picked.first?.rows)
    #expect(picked.map(\.line.title) == ["Picked 0", "Picked 1", "Picked 2", "Picked 3"])
    #expect(picked.map(\.line.note) == ["why", "why", "why", "why"])
    #expect(picked.map { $0.facts?.places } == [[.folder], [.artifact], nil, nil])
    #expect(picked.allSatisfy { $0.isPicked })
    #expect(Set(l.found.map(\.line.title)) == ["Title of b.md", "Page b"])
}

@Test func copiesOfSourcesAndPilesOfPicturesFoldIntoTheirFolder() throws {
    let source = "analysis/example-src"
    let files = ["reports/T1-1.md", "reports/one.png", "reports/T1-shots/deep/README.md"].map { file($0) }
        + ["README.md", "docs/guide.md", "web/logo.png", "package.json"].map { file("\(source)/\($0)", project: source) }
        + (1...5).map { file("reports/T1-shots/\($0).png") } + (1...4).map { file("review/\($0).png") }
        + (1...3).flatMap { [file("raw/a/\($0).json"), file("raw/b/\($0).log")] }
    let l = list(files, TeamOutputs(documents: (1...5).map { made("/work/repo/shots/\($0).png") } + [made("/work/repo/README.md")],
                                    folderCredits: ["\(docs)/\(source)/docs/guide.md": DocumentCredit(worker: "alpha", tasks: []),
                                                    "\(docs)/\(source)/web/logo.png": DocumentCredit(worker: "alpha", tasks: [])]))
    #expect(Set(shown(l)) == ["reports/T1-1.md", "reports/one.png", "reports/T1-shots/deep/README.md", "\(source)/docs/guide.md",
                              "review/1.png", "review/2.png", "review/3.png", "review/4.png", "repo/README.md"])
    let folds = Dictionary(grouping: l.found.compactMap { $0.facts?.fold }, by: \.self).mapValues(\.count)
    #expect(folds == [DocumentFold(place: .folder, folder: source, reason: .project): 3,
                      DocumentFold(place: .folder, folder: "reports/T1-shots", reason: .bulk): 5,
                      DocumentFold(place: .folder, folder: "raw", reason: .bulk): 6,
                      DocumentFold(place: .repo, folder: "repo/shots", reason: .bulk): 5])
    #expect(l.found.count == files.count + 6, "a folded document is still in the list")
}

@Test func aQueryLooksInTheTitleThePathTheWorkerAndTheTasks() {
    let l = list([file("reports/T12-1.md"), file("design/mock.html")],
                 TeamOutputs(documents: [made("/work/repo/docs/guide.md", by: "gamma", tasks: ["T12"])], artifacts: [published("a")]),
                 index: ["https://example.com"])
    func found(_ words: String = "", kind: DocumentKind? = nil, place: DocumentPlace? = nil) -> Set<String> {
        let f = l.filtered(DocumentQuery(words: words, kind: kind, place: place))
        return Set((f.picked.flatMap(\.rows) + f.found).map(\.line.title))
    }
    let (report, mock, guide, page) = ("Title of reports/T12-1.md", "Title of design/mock.html", "Title of /work/repo/docs/guide.md", "Page a")
    #expect(found() == [report, mock, guide, page, "Picked 0"])
    #expect(found("t12") == [report, guide])
    #expect(found("GAMMA") == [guide])
    #expect(found("t12 reports") == [report])
    #expect(found("/work/repo") == [guide])
    #expect(found("beta") == [page])
    #expect(found("example.com") == ["Picked 0"])
    #expect(found(kind: .html) == [mock, page])
    #expect(found(place: .repo) == [guide])
    #expect(found(place: .artifact) == [page])
    #expect(found("mock", kind: .html, place: .folder) == [mock])
    #expect(found("nothing").isEmpty)
    #expect(l.filtered(DocumentQuery(words: "t12")).picked.isEmpty, "a group with no line left goes")
}

@Test func theFoundLinesGroupByTheirFolderOrRepository() {
    let l = list(["reports/3.md", "top.md", "review/1.md", "reports/deep/2.md", "Design/x.md"].enumerated().map { file($1, at: 10 - Double($0)) },
                 TeamOutputs(documents: [made("/work/repo/docs/a.md"), made("/work/repo/b.md")], artifacts: [published("a"), published("b")]))
    #expect(groupByFolder(l.found).map { "\($0.place) \($0.name) \($0.rows.map(\.line.note))" } == [
        #"folder  ["top.md"]"#, #"folder Design ["Design/x.md"]"#, #"folder reports ["reports/3.md", "reports/deep/2.md"]"#,
        #"folder review ["review/1.md"]"#, #"repo repo ["repo/b.md", "repo/docs/a.md"]"#,
        #"artifact  ["https://claude.ai/artifact/a", "https://claude.ai/artifact/b"]"#,
    ])
    #expect(groupByFolder([]).isEmpty)
}
