import Foundation
import Testing
@testable import TowerCore
import TowerTestSupport

private final class Home {
    let path: String
    let store: BotStore
    let id: String
    var folder: String { store.folder(id) }
    var projects: String { path + "/projects" }

    init(_ request: String = "매일 아침 PR 정리해 줘") throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "bot-terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        path = try #require(realPath(made.path))
        store = BotStore(home: path)
        id = try store.create(name: "아침 보고", request: request, at: Date(timeIntervalSince1970: 1_798_600_000))
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func open(fresh: Bool = false) throws -> BotOpening {
        try store.opening(id, fresh: fresh, guardProgram: "/App/TowerApp", projects: projects)
    }

    func keepTranscript(_ conversation: String) throws {
        try FileManager.default.createDirectory(atPath: projects + "/any", withIntermediateDirectories: true)
        try Data("{}\n".utf8).write(to: URL(fileURLWithPath: "\(projects)/any/\(conversation).jsonl"))
    }

    func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: "\(folder)/\(name)")) }
}

private func value(_ flag: String, in arguments: [String]) -> String? {
    arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
}

private func settings(_ opening: BotOpening) throws -> [String: Any] {
    let text = try #require(value("--settings", in: opening.arguments))
    return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

// MARK: how it is started

@Test func aNewConversationStartsFromTheRequest() throws {
    let home = try Home()
    let opening = try home.open()
    #expect(value("--session-id", in: opening.arguments) == opening.conversation)
    #expect(UUID(uuidString: opening.conversation) != nil)
    #expect(!opening.arguments.contains("--resume"))
    let said = try #require(opening.arguments.last)
    #expect(said.contains("bot.md") && said.contains("CLAUDE.md"), "the first message sends the bot to the request and the common rules")
}

@Test func theLastConversationGoesOnWithNothingSaid() throws {
    let home = try Home()
    let first = try home.open()
    try home.store.opened(first, of: home.id)
    try home.keepTranscript(first.conversation)
    let again = try home.open()
    #expect(again.conversation == first.conversation)
    #expect(Array(again.arguments.suffix(2)) == ["--resume", first.conversation])
}

@Test func aConversationWhoseTranscriptIsGoneIsNotResumed() throws {
    let home = try Home()
    let first = try home.open()
    try home.store.opened(first, of: home.id)
    let next = try home.open()
    #expect(next.conversation != first.conversation)
    #expect(value("--session-id", in: next.arguments) == next.conversation)
    #expect(!next.arguments.contains("--resume"))
}

@Test func theUserCanLeaveAConversationThatDoesNotOpen() throws {
    let home = try Home()
    let first = try home.open()
    try home.store.opened(first, of: home.id)
    try home.keepTranscript(first.conversation)
    #expect(try !home.open(fresh: true).arguments.contains("--resume"))
}

@Test func instructionsChangedSinceTheConversationAreToBeReadAgainOnce() throws {
    let home = try Home()
    let first = try home.open()
    try home.store.opened(first, of: home.id)
    try home.keepTranscript(first.conversation)
    try home.write("draft/bot.md", "PR만 정리한다")
    try home.store.approve(home.store.proposal(home.id), for: home.id)
    let told = try home.open()
    #expect(told.arguments.dropLast().last == first.conversation)
    #expect(told.arguments.last?.contains("bot.md") == true)
    try home.store.opened(told, of: home.id)
    #expect(try home.open().arguments.last == first.conversation, "said once")
}

@Test func anApprovalThatLeavesTheInstructionsSaysNothing() throws {
    let home = try Home()
    let first = try home.open()
    try home.store.opened(first, of: home.id)
    try home.keepTranscript(first.conversation)
    try home.write("draft/plan.json", #"{"when": [{"everyMinutes": 5}], "report": "x"}"#)
    try home.store.approve(home.store.proposal(home.id), for: home.id)
    #expect(try home.open().arguments.last == first.conversation)
}

@Test func newOrResumedTheBotAsksAndIsHeldToItsDraft() throws {
    let home = try Home()
    let new = try home.open()
    try home.store.opened(new, of: home.id)
    try home.keepTranscript(new.conversation)
    for opening in [new, try home.open()] {
        #expect(value("--permission-mode", in: opening.arguments) == "manual")
        #expect(value("--setting-sources", in: opening.arguments) == "project", "the user's own rules would run more without asking")
        #expect(opening.arguments.contains("--strict-mcp-config"))
        #expect(!opening.arguments.contains { $0.contains("skip-permissions") || $0.contains("bypass") })
        let hooks = try #require(settings(opening)["hooks"] as? [String: [[String: Any]]])
        let writes = try #require(hooks["PreToolUse"]?.first)
        for tool in ["Write", "Edit", "MultiEdit", "NotebookEdit"] {
            #expect(try tool.wholeMatch(of: Regex(writes["matcher"] as? String ?? "")) != nil, "\(tool)")
        }
        let hook = try #require((writes["hooks"] as? [[String: Any]])?.first)
        #expect(hook["command"] as? String == "/App/TowerApp")
        #expect(botWriteGuardFolder(["TowerApp"] + (hook["args"] as? [String] ?? [])) == home.folder + "/draft")
        #expect(hook["onFailure"] as? String == "block", "a guard that does not run lets nothing through")
    }
}

@Test func onlyLookupsAndDraftsGoUnasked() throws {
    let home = try Home()
    let permissions = try #require(settings(home.open())["permissions"] as? [String: [String]])
    let allowed = try #require(permissions["allow"])
    #expect(allowed.contains("Bash(uptime *)") && allowed.contains("Bash(gh pr list *)"))
    #expect(allowed.allSatisfy { $0.hasPrefix("Bash(") }, "a write is the hook's to allow, by the folder it is given")
    #expect(!allowed.contains { $0.hasPrefix("Bash(git") || $0.hasPrefix("Bash(gh *") || $0.hasPrefix("Bash(gh api") })
    let denied = try #require(permissions["deny"])
    for name in ["bot.md", "plan.json", "CLAUDE.md", "state.json", "runs.jsonl", "scripts/**", "reports/**", ".claude/**"] {
        #expect(denied.contains("Edit(/\(home.folder)/\(name))"), "a redirect in a shell command is not the hook's to see: \(name)")
    }
}

@Test func theCommonRulesAreWrittenAgainAtEachOpening() throws {
    let home = try Home()
    _ = try home.open()
    let path = home.folder + "/CLAUDE.md"
    let rules = try String(contentsOfFile: path, encoding: .utf8)
    #expect(rules.hasPrefix("@bot.md\n"))
    for rule in ["한 번에 하나씩", "draft/", "cron", "비밀번호", "mktemp ./x.XXXXXX", "draft/error.txt"] { #expect(rules.contains(rule), "\(rule)") }
    try home.write("CLAUDE.md", "다른 글")
    _ = try home.open()
    #expect(try String(contentsOfFile: path, encoding: .utf8) == rules)
}

@Test func thePlanInTheCommonRulesIsOneTheAppReads() throws {
    let example = try #require(botCommonRules.firstMatch(of: /```json\n(.+?)```/.dotMatchesNewlines())?.1)
    #expect(throws: Never.self) { try botPlan(Data(example.utf8)) }
}

// MARK: the write guard

private func call(_ path: String?, tool: String = "Write", key: String = "file_path") throws -> Data {
    try JSONSerialization.data(withJSONObject: ["tool_name": tool, "cwd": "/", "tool_input": path.map { [key: $0] } ?? [:]])
}

@Test func aWriteInTheDraftFolderGoesThrough() throws {
    let home = try Home()
    let draft = home.folder + "/draft"
    for path in ["\(draft)/plan.json", "\(draft)/new/deep/file.txt"] {
        #expect(botWriteRefusal(try call(path), draft: draft) == nil, "\(path)")
    }
    #expect(botWriteRefusal(try call("\(draft)/n.ipynb", tool: "NotebookEdit", key: "notebook_path"), draft: draft) == nil)
}

@Test func aWriteAnywhereElseIsRefused() throws {
    let home = try Home()
    let draft = home.folder + "/draft"
    try FileManager.default.createSymbolicLink(atPath: draft + "/out", withDestinationPath: home.path)
    try FileManager.default.createSymbolicLink(atPath: draft + "/nowhere", withDestinationPath: home.path + "/missing")
    for path in ["\(home.folder)/bot.md", "\(home.folder)/draft2/x", draft, "/etc/x", "\(draft)/../bot.md", "\(draft)/new/../../bot.md",
                 "\(draft)/out/x", "\(draft)/nowhere", "draft/plan.json", ""] {
        #expect(botWriteRefusal(try call(path), draft: draft) != nil, "\(path)")
    }
}

@Test func aDraftFolderThatIsALinkIsNoPlaceToWrite() throws {
    let home = try Home()
    let draft = home.folder + "/draft", elsewhere = home.path + "/elsewhere"
    try FileManager.default.moveItem(atPath: draft, toPath: elsewhere)
    try FileManager.default.createSymbolicLink(atPath: draft, withDestinationPath: elsewhere)
    for path in ["\(draft)/plan.json", "\(elsewhere)/plan.json"] {
        #expect(botWriteRefusal(try call(path), draft: draft) != nil, "\(path)")
    }
}

@Test func aCallThatCannotBeReadIsRefused() throws {
    let home = try Home()
    let draft = home.folder + "/draft"
    #expect(botWriteRefusal(Data("not json".utf8), draft: draft) != nil)
    #expect(botWriteRefusal(try call(nil), draft: draft) != nil)
    #expect(botWriteRefusal(try call("\(draft)/x"), draft: home.path + "/gone") != nil)
}

@Test func aWriteInTheDraftNeedsNoAsking() throws {
    let answer = try JSONSerialization.jsonObject(with: Data(botWriteAllowed.utf8)) as? [String: [String: String]]
    #expect(answer == ["hookSpecificOutput": ["hookEventName": "PreToolUse", "permissionDecision": "allow"]])
}

@Test func anOrdinaryLaunchIsNotTheGuard() {
    #expect(botWriteGuardFolder(["/App/TowerApp"]) == nil)
    #expect(botWriteGuardFolder(["/App/TowerApp", "-NSDocumentRevisionsDebugMode", "YES"]) == nil)
}

// MARK: left out of the other lists

private func session(_ cwd: String, tmux: String = "s", transcript: String? = nil) -> Session {
    let ref = TmuxRef(session: tmux, window: "@1", pane: "%1")
    return Session(handle: handleOf(ref, pid: 9), agent: .claude, pid: 9, cwd: cwd, startedAt: nil, status: .wait, myTurn: true, since: nil,
                   permissionPrompt: false, title: "", tmux: ref, transcript: transcript, lastUser: "", lastAssistant: "", termProgram: nil)
}

@Test func aBotsSessionsAreInNoOtherList() throws {
    let home = try Home()
    let bots = home.path + "/.control-tower/bots"
    let mine = session("/w/app"), near = session(bots + "-old/x"), bot = session(home.folder), below = session(home.folder + "/draft")
    let split = home.store.withoutBots(Board(at: "", teams: [], loose: [mine, bot, near, below]))
    #expect(split.board.loose == [mine, near])
    #expect(split.bots == [bot, below])
    #expect(home.store.bot(at: home.folder + "/draft") == home.id)
    #expect(home.store.bot(at: bots) == nil)
    func ended(_ workspace: String) -> HistorySession {
        HistorySession(id: workspace, agent: .claude, title: "", workspace: workspace, branch: nil, createdAt: nil, updatedAt: "",
                       lastPrompt: nil, transcriptPath: "", live: false, resumeCommand: [])
    }
    #expect(home.store.withoutBots([ended("/w/app"), ended(home.folder), ended(home.folder + "/draft")]).map(\.workspace) == ["/w/app"])
}

@Test func aConversationTheUserWentOnToIsTheLastOne() throws {
    let home = try Home()
    try home.store.opened(try home.open(), of: home.id)
    let next = UUID().uuidString.lowercased()
    try home.store.noteConversation(of: session(home.folder, tmux: "elsewhere", transcript: "/p/\(next).jsonl"))
    #expect(home.store.state(home.id).conversation != next, "a session the app did not start is not the bot's")
    try home.store.noteConversation(of: session(home.folder, tmux: botSessionName(home.id), transcript: "/p/\(next).jsonl"))
    #expect(home.store.state(home.id).conversation == next)
}

@Test func aConversationTheUserWentOnToIsToldToReadTheRulesWhenOpenedAgain() throws {
    let home = try Home()
    let first = try home.open()
    try home.store.opened(first, of: home.id)
    let next = UUID().uuidString.lowercased()
    try home.store.noteConversation(of: session(home.folder, tmux: botSessionName(home.id), transcript: "/p/\(next).jsonl"))
    try home.keepTranscript(next)
    let again = try home.open()
    #expect(again.conversation == next)
    #expect(again.arguments.last == first.arguments.last, "`/clear` leaves nothing of what it was told")
    try home.store.opened(again, of: home.id)
    #expect(try home.open().arguments.last == next, "told once")
}

// MARK: ended when it is not used

@Test func aTerminalEndsHalfAnHourAfterItsScreenWasLeftAndItsLastWords() {
    let start = Date(timeIntervalSince1970: 1_798_600_000)
    func isIdle(left: Double = 0, since: Double? = 0, at minutes: Double, _ change: (inout Session) -> Void = { _ in }) -> Bool {
        var s = session("/b")
        s.since = since.map { isoString(ms: Int64((start.timeIntervalSince1970 + $0 * 60) * 1000)) }
        change(&s)
        return botTerminalIsIdle(s, leftAt: start.addingTimeInterval(left * 60), now: start.addingTimeInterval(minutes * 60), after: 30 * 60)
    }
    #expect(!isIdle(at: 29.9))
    #expect(isIdle(at: 30), "a question asked in words does not keep it: it is the last thing said when it is opened again")
    #expect(!isIdle(left: 10, at: 39.9) && isIdle(left: 10, at: 40), "counted from when its screen was left")
    #expect(!isIdle(since: 10, at: 39.9) && isIdle(since: 10, at: 40), "and from its last answer")
    #expect(!isIdle(at: 90) { $0.status = .busy })
    #expect(!isIdle(at: 90) { $0.backgroundCommand = true })
    #expect(!isIdle(at: 90) { $0.permissionPrompt = true })
    #expect(!isIdle(at: 90) { $0.dialogOpen = true })
    #expect(!isIdle(at: 90) { $0.status = .unknown })
    #expect(!isIdle(since: nil, at: 90), "what does not say when it last spoke stays")
}

@Test(arguments: ["permission prompt", "input needed", "dialog open", nil])
func aSessionSaysThatADialogIsOpenWhicheverItIs(waitingFor: String?) throws {
    var fields: [String: Any] = ["pid": 1, "cwd": "/b", "status": "waiting"]
    fields["waitingFor"] = waitingFor
    func record(_ fields: [String: Any]) throws -> ClaudeRecord {
        let json = try JSONDecoder().decode(SessionJson.self, from: JSONSerialization.data(withJSONObject: fields))
        return try #require(fromSessionJson(json, isAlive: { _ in true }, projectsDir: "/none"))
    }
    #expect(try record(fields).dialogOpen)
    #expect(try !record(["pid": 1, "cwd": "/b", "status": "idle"]).dialogOpen)
}

@Test func noBotsSessionHasTheNameOfTheOneTheAppShowsAnotherBotIn() {
    for id in ["foo", "foo-ct", "foo-bot", "foo-bot-ct", "a b"] {
        let shown = AttachTarget(session: botSessionName(id), window: "@1", pane: nil, othersAttached: false).groupName
        #expect(!["foo", "foo-ct", "foo-bot", "foo-bot-ct", "a b"].map(botSessionName).contains(shown), "\(id)")
    }
}
