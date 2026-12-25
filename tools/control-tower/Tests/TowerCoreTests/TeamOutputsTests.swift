import Foundation
import os
import Testing
@testable import TowerCore

private let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 7200).rounded())

private func json(_ value: Any) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}

/// Invented transcripts of invented teams, in the shape Claude Code writes.
private final class Team {
    let dir: String
    var projects: String { "\(dir)/projects" }
    var work: String { "\(dir)/work" }
    var docs: String { "\(dir)/state/docs/alpha" }
    var store: String { "\(dir)/store" }
    private var calls = 0

    init() throws {
        dir = realPath(try myTeamBase())!
        for d in [work, docs, "\(dir)/state/sessions/alpha", "\(dir)/tmp"] {
            try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
    }

    func ledger(family: @escaping @Sendable (String, String) -> TaskFamily? = { _, _ in nil }) -> TeamOutputsLedger {
        TeamOutputsLedger(roots: HistoryRoots(claudeProjects: projects, codexHome: "\(dir)/codex"), base: "\(dir)/state/sessions",
                          store: store, tempFolders: ["\(dir)/tmp"], family: family)
    }

    func session(_ name: String) -> String { "\(projects)/-p/\(name).jsonl" }

    func append(_ path: String, _ lines: [String]) throws {
        if !FileManager.default.fileExists(atPath: path) { try write(path, "") }
        let handle = FileHandle(forWritingAtPath: path)!
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
    }

    /// Starts `worker`'s session with the prompt my-team types first.
    func boot(_ worker: String, team: String = "alpha") throws {
        try append(session(worker), [json([
            "type": "user", "entrypoint": "cli", "cwd": work, "timestamp": isoString(start),
            "message": ["role": "user", "content": "You just joined team '\(team)'. First action: read /s/sessions/\(team)/workers/\(worker)/AGENTS.md"],
        ])])
    }

    func call(_ tool: String, _ input: [String: Any], at: TimeInterval) -> (id: String, line: String) {
        calls += 1
        let id = "toolu_\(calls)"
        // Claude Code writes a block's type, id and name first, in this order
        let block = #"{"type":"tool_use","id":"\#(id)","name":"\#(tool)","input":\#(json(input))}"#
        return (id, #"{"parentUuid":null,"cwd":"\#(work)","message":{"role":"assistant","content":[\#(block)]},"type":"assistant","timestamp":"\#(isoString(start + at))"}"#)
    }

    func result(_ id: String, _ text: String = "ok", error: Bool = false, title: String? = nil, at: TimeInterval) -> String {
        var record: [String: Any] = ["type": "user", "timestamp": isoString(start + at), "message": ["role": "user", "content": [
            ["tool_use_id": id, "type": "tool_result", "content": text, "is_error": error] as [String: Any],
        ]]]
        if let title { record["toolUseResult"] = ["title": title] }
        return json(record)
    }

    /// A call and its answer a second later, in `worker`'s session or the file at `path`.
    func run(_ worker: String, _ tool: String, _ input: [String: Any], says text: String = "ok", error: Bool = false,
             title: String? = nil, at: TimeInterval, path: String? = nil) throws {
        let c = call(tool, input, at: at)
        try append(path ?? session(worker), [c.line, result(c.id, text, error: error, title: title, at: at + 1)])
    }

    func file(_ path: String, _ text: String, modified: TimeInterval = 0) throws {
        try write(path, text)
        try FileManager.default.setAttributes([.modificationDate: start + modified], ofItemAtPath: path)
    }

    func text(_ source: ArtifactSource?) -> String? { source.flatMap { try? String(contentsOfFile: $0.path, encoding: .utf8) } }
}

private let page = "https://claude.ai/artifact/R5pmZrQLE9PGxKVyGkoXsx"
private let samePageOldForm = "https://claude.ai/code/artifact/c307bdc1-7fad-4594-87cc-df171f7f3703"

@Test func aDocumentAWorkerWroteIsListedWithItsWriter() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.boot("pm")
    try t.run("dev", "Write", ["file_path": "\(t.work)/plan.md", "content": "# The plan"], at: 10)
    try t.run("pm", "Write", ["file_path": "\(t.work)/plan.md", "content": "# The plan, later"], at: 20)
    try t.run("pm", "Write", ["file_path": "\(t.work)/page.html", "content": "<p>"], at: 30)
    try t.file("\(t.work)/plan.md", "# The plan, later", modified: 20)
    try t.file("\(t.work)/page.html", "<p>", modified: 30)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).documents == [
        OutputDocument(path: "\(t.work)/page.html", kind: .html, title: "page.html", worker: "pm", modified: start + 30),
        OutputDocument(path: "\(t.work)/plan.md", kind: .markdown, title: "The plan, later", worker: "dev", modified: start + 20),
    ])
}

@Test func whatIsNotATeamsOwnDocumentIsLeftOut() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.boot("other", team: "beta")
    let left = ["\(t.docs)/reports/r.md", "\(t.dir)/tmp/draft.md", "\(t.projects)/-p/memory/fact.md", "\(t.work)/code.swift"]
    for (i, p) in left.enumerated() {
        try t.run("dev", "Write", ["file_path": p, "content": "x"], at: Double(i))
        try t.file(p, "x")
    }
    try t.run("dev", "Write", ["file_path": "\(t.work)/gone.md", "content": "x"], at: 10)
    try t.run("dev", "Write", ["file_path": "\(t.work)/refused.md", "content": "x"], error: true, at: 11)
    try t.run("dev", "Edit", ["file_path": "\(t.work)/README.md", "old_string": "a", "new_string": "b"], at: 12)
    try t.run("other", "Write", ["file_path": "\(t.work)/theirs.md", "content": "x"], at: 13)
    for name in ["refused", "README", "theirs"] { try t.file("\(t.work)/\(name).md", "x") }
    #expect(await t.ledger().outputs(team: "alpha", board: nil).documents == [])
}

@Test func aDocumentAShellCommandMadeIsListedAndOneItOnlyNamedIsNot() async throws {
    let t = try Team()
    try t.boot("dev")
    let now = Date().timeIntervalSince(start)
    try t.file("\(t.work)/read.md", "x", modified: -9000)
    try FileManager.default.setAttributes([.creationDate: start - 9000], ofItemAtPath: "\(t.work)/read.md")
    try write("\(t.work)/made.md", "# Made")
    try t.run("dev", "Bash", ["command": "cat read.md > made.md"], at: now - 0.5)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).documents.map(\.path) == ["\(t.work)/made.md"])
}

@Test func aSubagentsDocumentIsItsWorkers() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.run("dev", "Write", ["file_path": "\(t.work)/sub.md", "content": "x"], at: 1, path: "\(t.projects)/-p/dev/subagents/agent-1.jsonl")
    try t.file("\(t.work)/sub.md", "x")
    #expect(await t.ledger().outputs(team: "alpha", board: nil).documents.map(\.worker) == ["dev"])
}

@Test func anArtifactIsOneItemHoweverOftenAndByWhicheverToolItIsPublished() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.boot("pm")
    try t.run("dev", "Artifact", ["file_path": "/gone/a.html"], says: "Published /gone/a.html at \(samePageOldForm) (Version 1)", title: "First", at: 10)
    try t.run("pm", "mcp__claude-artifacts__publish_files", ["files": [["as": "index.html", "path": "/gone/a.html"]]],
              says: #"{"title":"Second","url":"\#(page)"}"#, at: 20)
    try t.run("dev", "Artifact", ["action": "read", "url": "https://claude.ai/artifact/2"], says: "Files of https://claude.ai/artifact/2", at: 30)
    try t.run("dev", "Artifact", ["action": "list"], says: "https://claude.ai/artifact/3", at: 31)
    try t.run("dev", "mcp__claude-artifacts__get_artifact", ["slug": "x"], says: #"{"url":"https://claude.ai/artifact/4"}"#, at: 32)
    try t.run("dev", "Artifact", ["file_path": "/gone/b.html"], says: "refused: https://claude.ai/artifact/5", error: true, at: 33)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).artifacts == [
        PublishedArtifact(address: page, title: "Second", worker: "pm", publishedAt: start + 20, source: nil),
    ])
}

@Test func theFilePublishedIsTheSourceUntilItChanges() async throws {
    let t = try Team()
    let path = "\(t.work)/a.html"
    try t.boot("dev")
    let now = Date().timeIntervalSince(start)
    try t.file(path, "<title>From the page</title>v1", modified: 5)
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: now + 10)
    let ledger = t.ledger()
    let first = await ledger.outputs(team: "alpha", board: nil).artifacts
    #expect(first.map(\.source) == [ArtifactSource(path: path, matchesPublished: true)])
    #expect(first.map(\.title) == ["From the page"])

    try t.file(path, "v2", modified: now + 50)
    let kept = await ledger.outputs(team: "alpha", board: nil).artifacts.first?.source
    #expect(kept?.matchesPublished == true)
    #expect(t.text(kept) == "<title>From the page</title>v1")
}

@Test func aFileChangedSinceAPublishNotSeenInTimeIsMarked() async throws {
    let t = try Team()
    let path = "\(t.work)/a.html"
    try t.boot("dev")
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: 10)
    try t.file(path, "v2", modified: 50)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).artifacts.map(\.source) == [ArtifactSource(path: path, matchesPublished: false)])
}

@Test func aGoneSourceIsWrittenAgainFromTheTranscriptAsItWasWhenPublished() async throws {
    let t = try Team()
    let path = "\(t.dir)/tmp/a.html"
    try t.boot("dev")
    try t.run("dev", "Write", ["file_path": path, "content": "one two one"], at: 1)
    try t.run("dev", "Edit", ["file_path": path, "old_string": "two", "new_string": "$1 2"], at: 2)
    try t.run("dev", "Edit", ["file_path": path, "old_string": "one", "new_string": "1", "replace_all": true], at: 3)
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: 10)
    try t.run("dev", "Edit", ["file_path": path, "old_string": "1", "new_string": "later"], at: 11)
    let source = await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source
    #expect(t.text(source) == "1 $1 2 1")
    #expect(source?.matchesPublished == true)
}

@Test(arguments: ["$D/a.html", "\"$D\"/a.html", "*.html", "edit"]) func aSourceThatMayHaveChangedOutOfSightIsMarked(_ how: String) async throws {
    let t = try Team()
    let path = "\(t.dir)/tmp/a.html"
    try t.boot("dev")
    try t.run("dev", "Write", ["file_path": path, "content": "one"], at: 1)
    if how == "edit" {
        try t.run("dev", "Edit", ["file_path": path, "old_string": "not there", "new_string": "x"], at: 2)
    } else {
        try t.run("dev", "Bash", ["command": "sed -i '' s/one/two/ \(how)"], at: 2)
    }
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: 10)
    let source = await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source
    #expect(t.text(source) == "one")
    #expect(source?.matchesPublished == false)
}

@Test func aShellCommandOfAnotherWorkerOrOnAnotherPathLeavesASourceCertain() async throws {
    let t = try Team()
    let path = "\(t.dir)/tmp/index.html"
    try t.boot("dev")
    try t.boot("pm")
    try t.run("dev", "Write", ["file_path": path, "content": "one"], at: 1)
    try t.run("pm", "Bash", ["command": "cat index.html"], at: 2)
    try t.run("dev", "Bash", ["command": "cat /usr/index.html"], at: 3)
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: 10)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source?.matchesPublished == true)
}

@Test func anArtifactWhoseTypeDrawsThePageHasNoSource() async throws {
    let t = try Team()
    let path = "\(t.dir)/tmp/project/Main.html"
    try t.boot("dev")
    try t.run("dev", "Write", ["file_path": path, "content": "part"], at: 1)
    try t.run("dev", "Artifact", ["file_path": path, "url": page], says: "Updated the Artifact at \(page) (Version 2) with \(path) (served at \"project/Main.html\"). " +
              "Its page comes from the Artifact type https://claude.ai/artifact/2 (release 1) and can't be changed here.", title: "Board", at: 2)
    let artifacts = await t.ledger().outputs(team: "alpha", board: nil).artifacts
    #expect(artifacts.map(\.title) == ["Board"])
    #expect(artifacts.map(\.source) == [nil])
}

@Test func anEditOfThePublishedPageIsAppliedToWhatWasPublished() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.run("dev", "mcp__claude-artifacts__publish_version", ["title": "T", "content": "<p>old</p>"], says: #"{"title":"T","url":"\#(page)"}"#, at: 1)
    try t.run("dev", "mcp__claude-artifacts__edit_version", ["slug": "s", "edits": [["old_text": "old", "new_text": "new"]]],
              says: #"{"title":"T2","url":"\#(page)"}"#, at: 2)
    let a = await t.ledger().outputs(team: "alpha", board: nil).artifacts.first
    #expect(a?.title == "T2")
    #expect(t.text(a?.source) == "<p>new</p>")
    #expect(a?.source?.matchesPublished == true)
}

@Test func whatWasCollectedOutlivesItsTranscript() async throws {
    let t = try Team()
    let path = "\(t.dir)/tmp/a.html"
    try t.boot("dev")
    try t.run("dev", "Write", ["file_path": "\(t.work)/plan.md", "content": "# Plan"], at: 1)
    try t.run("dev", "Write", ["file_path": path, "content": "page"], at: 2)
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", title: "T", at: 3)
    try t.file("\(t.work)/plan.md", "# Plan")
    let before = await t.ledger().outputs(team: "alpha", board: nil)
    #expect(before.documents.count == 1 && before.artifacts.count == 1)
    try FileManager.default.removeItem(atPath: t.session("dev"))
    let after = await t.ledger().outputs(team: "alpha", board: nil)
    #expect(after == before)
    #expect(t.text(after.artifacts.first?.source) == "page")
}

@Test func aCallAnsweredAfterTheLastReadingIsCollectedByTheNext() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.file("\(t.work)/plan.md", "x")
    let c = t.call("Write", ["file_path": "\(t.work)/plan.md", "content": "x"], at: 1)
    try t.append(t.session("dev"), [c.line])
    let ledger = t.ledger()
    #expect(await ledger.outputs(team: "alpha", board: nil).documents.isEmpty)
    try t.append(t.session("dev"), [t.result(c.id, at: 2)])
    #expect(await ledger.outputs(team: "alpha", board: nil).documents.count == 1)
}

private func decoded<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return try d.decode(type, from: Data(json(value).utf8))
}

@Test func filesTheBoardPointsToAreListed() async throws {
    let t = try Team()
    for name in ["ticket", "report", "review", "verdict", "ref", "lined"] { try t.file("\(t.work)/\(name).md", "x") }
    try t.file("\(t.docs)/inside.md", "x")
    func board(updated: String) throws -> TaskBoardStatus {
        try decoded(TaskBoardStatus.self, [
            "tasks": [["id": "T1", "title": "t", "state": "done", "priority": 1, "ticket_path": "\(t.work)/ticket.md", "created_by": "pm",
                       "updated_at": updated, "history": ["landings": 1]] as [String: Any]],
            "workers": [], "open_findings": [], "recent": [], "announcements": [],
            "decisions": [["id": "D#1", "state": "open", "question": "q", "asked_by": "dev", "tasks": ["T1", "T4"],
                           "refs": ["\(t.work)/ref.md", "\(t.work)/lined.md:12", "\(t.docs)/inside.md", "words", "\(t.work)"]] as [String: Any]],
        ] as [String: Any])
    }
    let family = try decoded(TaskFamily.self, [
        "root": ["id": "T1", "title": "t", "state": "done", "priority": 1] as [String: Any], "tasks": [], "findings": [], "notes": [],
        "landings": [["id": "L1", "task_id": "T1", "commit": "c", "created_by": "dev", "report_path": "\(t.work)/report.md",
                      "review_report_path": "\(t.work)/review.md"]],
        "verdicts": [["id": "V1", "landing_id": "L1", "verdict": "approve", "created_by": "rev", "report_path": "\(t.work)/verdict.md"]],
    ] as [String: Any])
    let asked = OSAllocatedUnfairLock(initialState: 0)
    let ledger = t.ledger { _, _ in asked.withLock { $0 += 1 }; return family }
    let found = await ledger.outputs(team: "alpha", board: try board(updated: "1")).documents
    #expect(Dictionary(uniqueKeysWithValues: found.map { (($0.path as NSString).lastPathComponent, $0.worker) }) == [
        "ticket.md": "pm", "report.md": "dev", "review.md": "dev", "verdict.md": "rev", "ref.md": "dev", "lined.md": "dev",
    ])
    #expect(Dictionary(uniqueKeysWithValues: found.map { (($0.path as NSString).lastPathComponent, $0.tasks) }) == [
        "ticket.md": ["T1"], "report.md": ["T1"], "review.md": ["T1"], "verdict.md": ["T1"], "ref.md": ["T1", "T4"], "lined.md": ["T1", "T4"],
    ])
    #expect(await ledger.outputs(team: "alpha", board: try board(updated: "1")).documents == found)
    #expect(asked.withLock { $0 } == 1)
    _ = await ledger.outputs(team: "alpha", board: try board(updated: "2"))
    #expect(asked.withLock { $0 } == 2)

    let silent = await t.ledger().outputs(team: "alpha", board: try board(updated: "3"))
    #expect(silent.unreadFamilies == 1)
    #expect(silent.documents == found)
}

@Test func aFileInTheDocumentsFolderKeepsWhoMadeItAndItsTasks() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.file("\(t.docs)/report.md", "x")
    try t.file("\(t.docs)/ticket.md", "x")
    try t.run("dev", "Write", ["file_path": "\(t.docs)/report.md", "content": "x"], at: 10)
    let board = try decoded(TaskBoardStatus.self, [
        "tasks": ["ticket", "report"].enumerated().map { i, name in
            ["id": "T\(i + 1)", "title": "t", "state": "doing", "priority": 1, "ticket_path": "\(t.docs)/\(name).md", "created_by": "pm"] as [String: Any]
        },
        "workers": [], "open_findings": [], "recent": [], "announcements": [],
    ] as [String: Any])
    let outputs = await t.ledger().outputs(team: "alpha", board: board)
    #expect(outputs.documents.isEmpty)
    #expect(outputs.folderCredits == ["\(t.docs)/report.md": DocumentCredit(worker: "dev", tasks: ["T2"]),
                                      "\(t.docs)/ticket.md": DocumentCredit(worker: "pm", tasks: ["T1"])])
}

@Test func aTeamWithNeitherStateNorDocumentsLosesItsCopies() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.run("dev", "mcp__claude-artifacts__publish_version", ["title": "T", "content": "p"], says: #"{"url":"\#(page)"}"#, at: 1)
    let source = try #require(await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source)
    _ = await t.ledger().outputs(team: "beta", board: nil)
    #expect(t.text(source) == "p")
    try FileManager.default.removeItem(atPath: "\(t.dir)/state/sessions/alpha")
    try FileManager.default.removeItem(atPath: t.docs)
    _ = await t.ledger().outputs(team: "beta", board: nil)
    #expect(!FileManager.default.fileExists(atPath: source.path))
}

@Test func anotherStateRootKeepsTheTeamsCopies() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.run("dev", "mcp__claude-artifacts__publish_version", ["title": "T", "content": "p"], says: #"{"url":"\#(page)"}"#, at: 1)
    let source = try #require(await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source)
    // the same app store, MY_TEAM_STATE_ROOT_BASE set to another folder for one call; alpha's state and documents still stand
    try FileManager.default.createDirectory(atPath: "\(t.dir)/other/sessions/beta", withIntermediateDirectories: true)
    let other = TeamOutputsLedger(roots: HistoryRoots(claudeProjects: t.projects, codexHome: "\(t.dir)/codex"), base: "\(t.dir)/other/sessions",
                                  store: t.store, tempFolders: ["\(t.dir)/tmp"], family: { _, _ in nil })
    _ = await other.outputs(team: "beta", board: nil)
    #expect(t.text(source) == "p")
}

@Test func aShellCommandThatEndedInAnErrorMayHaveChangedTheSource() async throws {
    let t = try Team()
    let path = "\(t.dir)/tmp/a.html"
    try t.boot("dev")
    try t.run("dev", "Write", ["file_path": path, "content": "one"], at: 1)
    try t.run("dev", "Bash", ["command": "sed -i '' s/one/two/ \(path); grep -c one \(path)"], says: "Exit code 1\n0", error: true, at: 2)
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: 10)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source?.matchesPublished == false)
}

@Test func aDocumentACommandThatEndedInAnErrorMadeIsListed() async throws {
    let t = try Team()
    try t.boot("dev")
    let now = Date().timeIntervalSince(start)
    try write("\(t.work)/made.md", "# Made")
    try t.run("dev", "Bash", ["command": "echo '# Made' > made.md; grep -c zzz made.md"], says: "Exit code 1\n0", error: true, at: now - 0.5)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).documents.count == 1)
}

@Test func anotherWorkersCommandAfterACdMayHaveChangedTheSource() async throws {
    let t = try Team()
    let path = "\(t.dir)/tmp/a.html"
    try t.boot("dev")
    try t.boot("pm")
    try t.run("dev", "Write", ["file_path": path, "content": "one"], at: 1)
    try t.file(path, "two", modified: 20)
    try t.run("pm", "Bash", ["command": "cd \(t.dir)/tmp && sed -i '' s/one/two/ a.html"], at: 2)
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: 10)
    let source = await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source
    #expect(source?.matchesPublished == false)
}

@Test func anOlderFileMovedOverTheSourceIsMarked() async throws {
    let t = try Team()
    let path = "\(t.work)/a.html"
    try t.boot("dev")
    try t.run("dev", "Artifact", ["file_path": path], says: "Published \(path) at \(page)", at: 10)
    try t.file("\(t.work)/old.html", "another page", modified: -500)
    try FileManager.default.moveItem(atPath: "\(t.work)/old.html", toPath: path)
    #expect(await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source?.matchesPublished == false)
}

@Test func aPublishWithoutAPageKeepsTheCopyAfterTheTranscriptIsGone() async throws {
    let t = try Team()
    try t.boot("dev")
    try t.run("dev", "mcp__claude-artifacts__publish_version", ["title": "T", "content": "p"], says: #"{"url":"\#(page)"}"#, at: 1)
    _ = await t.ledger().outputs(team: "alpha", board: nil)
    try FileManager.default.removeItem(atPath: t.session("dev"))
    try t.boot("pm")
    try t.run("pm", "mcp__claude-artifacts__publish_files", ["files": [["as": "app.css", "path": "/gone/app.css"]]], says: #"{"title":"T","url":"\#(page)"}"#, at: 20)
    let source = await t.ledger().outputs(team: "alpha", board: nil).artifacts.first?.source
    #expect(t.text(source) == "p")
}
