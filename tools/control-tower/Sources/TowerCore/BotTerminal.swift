import Foundation

/// By its bytes, as tmux compares names: the disk may give a Hangul name back taken apart. `.`, `:`, `\` and `#`
/// are replaced as in `AttachTarget.groupName`: tmux would make another name of them, and the user may have named the folder.
/// It ends in `-bot`, so no id gives the name of a session the app shows a bot in: those end in `-ct`.
public func botSessionName(_ id: String) -> String {
    "tower-" + String(id.precomposedStringWithCanonicalMapping.map { ".:\\#".contains($0) ? "_" : $0 }) + "-bot"
}

public struct BotOpening: Equatable, Sendable {
    public var arguments: [String]
    public var conversation: String
    var told: String
}

/// Lookups the design lets the bot run without asking, one command each. `ps` and `git` are not here: `claude` runs their
/// read-only forms unasked by itself, and a rule would let `ps e` print other programs' environment and
/// `git log --output=` write a file. Nor is `gh api`, which can change anything.
private let botLookups = [
    "uptime *", "sysctl *", "vm_stat *", "docker ps *", "docker stats *",
    "gh pr list *", "gh pr view *", "gh pr diff *", "gh pr checks *", "gh issue list *", "gh issue view *",
    "gh run list *", "gh run view *", "gh release list *", "gh repo view *",
]

private let botWriteGuardFlag = "--bot-write-guard"

extension BotStore {
    /// Readies the bot's folder for its terminal: the last conversation goes on, unless it is `fresh` or its transcript is gone.
    /// `guardProgram` is this app's own program, run by `claude` before each write.
    public func opening(_ id: String, fresh: Bool = false, guardProgram: String, projects: String? = nil) throws -> BotOpening {
        let folder = realPath(folder(id)) ?? folder(id), state = state(id)
        try Data(botCommonRules.utf8).write(to: URL(fileURLWithPath: folder + "/CLAUDE.md"), options: .atomic)
        let told = sha256(FileManager.default.contents(atPath: folder + "/bot.md") ?? Data())
        let last = fresh ? nil : state.conversation.flatMap { id in
            findTranscript(projectsDir: projects ?? claudeProjectsDir, cwd: folder, sessionId: id).map { _ in id }
        }
        let conversation = last ?? UUID().uuidString.lowercased()
        // `claude` started this way does not load `CLAUDE.md` by itself
        let say = last == nil || state.told == nil ? "CLAUDE.md의 규칙과 bot.md에 적은 제 요구를 먼저 읽고, 이 폴더에 이미 있는 계획과 보고서도 읽은 뒤 시작하세요."
            : state.told == told ? nil : "bot.md가 바뀌었습니다. 다시 읽고 바뀐 지침을 따르세요."
        // not `user`: an allow rule in the user's own settings would widen what the bot does without asking
        return BotOpening(arguments: ["--permission-mode", "manual", "--setting-sources", "project", "--strict-mcp-config",
                                      "--settings", try botTerminalSettings(folder: folder, guardProgram: guardProgram),
                                      last == nil ? "--session-id" : "--resume", conversation] + (say.map { [$0] } ?? []),
                          conversation: conversation, told: told)
    }

    public func opened(_ opening: BotOpening, of id: String) throws {
        var state = state(id)
        state.toldBefore = state.conversation == opening.conversation ? state.told : nil
        state.conversation = opening.conversation
        state.told = opening.told
        try save(state, for: id)
    }

    public func openingFailed(of id: String) throws {
        var state = state(id)
        state.told = state.toldBefore
        try save(state, for: id)
    }

    /// `/clear` and `/resume` in the terminal go on to another conversation, which is then the last one. It may have read
    /// neither the rules nor `bot.md`.
    public func noteConversation(of session: Session) throws {
        guard let id = bot(of: session), let transcript = session.transcript else { return }
        var state = state(id)
        let conversation = URL(fileURLWithPath: transcript).deletingPathExtension().lastPathComponent
        guard state.conversation != conversation else { return }
        state.conversation = conversation
        state.told = nil
        state.toldBefore = nil
        try save(state, for: id)
    }

    /// The bot whose terminal `session` is; nil for a session the user started in a bot's folder.
    public func bot(of session: Session) -> String? {
        bot(at: session.cwd).flatMap { session.tmux?.session == botSessionName($0) ? $0 : nil }
    }

    // MARK: left out of the other lists

    /// The bot whose folder `path` is, or is in.
    public func bot(at path: String) -> String? {
        [root, realPath(root)].compactMap { $0 }.first { path.hasPrefix($0 + "/") }
            .flatMap { path.dropFirst($0.count + 1).split(separator: "/").first.map(String.init) }
    }

    /// A session in a bot's folder is on the bot's own screen only: opened from another list it would run without the write
    /// guard.
    public func withoutBots(_ board: Board) -> (board: Board, bots: [Session]) {
        var board = board
        let bots = board.loose.filter { bot(at: $0.cwd) != nil }
        board.loose.removeAll { bot(at: $0.cwd) != nil }
        return (board, bots)
    }

    public func withoutBots(_ history: [HistorySession]) -> [HistorySession] { history.filter { bot(at: $0.workspace) == nil } }
}

/// Counted from the later of `leftAt` and its last answer. A question asked in words does not keep it: it is there when
/// the conversation goes on.
public func botTerminalIsIdle(_ session: Session, leftAt: Date, now: Date, after limit: TimeInterval) -> Bool {
    guard session.status == .wait, !session.backgroundCommand, !session.dialogOpen, !session.permissionPrompt,
          let since = parseISO(session.since) else { return false }
    return now.timeIntervalSince(max(leftAt, Date(timeIntervalSince1970: since / 1000))) >= limit
}

/// - The hook allows a write in `draft/` and refuses any other; `onFailure` refuses it too when the hook itself cannot run.
///   An allow rule for `draft/` does not do: in a folder with a Hangul name, which the disk and `claude` spell
///   differently, `claude` 2.1.358 asked all the same.
/// - The hook does not see what a shell command writes: `uptime > bot.md` is for the deny rules to stop.
/// - Memory is off: `claude` would keep it outside `draft/`.
private func botTerminalSettings(folder: String, guardProgram: String) throws -> String {
    let appsOwn = ["bot.md", "plan.json", "CLAUDE.md", "state.json", "runs.jsonl", "scripts/**", "reports/**", ".claude/**"]
    let settings: [String: Any] = [
        "autoMemoryEnabled": false,
        // a rule's path starts with `//` when it is from the root
        "permissions": ["allow": botLookups.map { "Bash(\($0))" }, "deny": appsOwn.map { "Edit(/\(folder)/\($0))" }],
        "hooks": ["PreToolUse": [[
            "matcher": "Write|Edit|MultiEdit|NotebookEdit",
            "hooks": [["type": "command", "command": guardProgram, "args": [botWriteGuardFlag, folder + "/draft"], "onFailure": "block"]],
        ]]],
    ]
    return String(decoding: try JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
}

// MARK: the write guard

public func botWriteGuardFolder(_ arguments: [String]) -> String? {
    arguments.count == 3 && arguments[1] == botWriteGuardFlag ? arguments[2] : nil
}

public let botWriteAllowed = #"{"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "allow"}}"#

/// Why the tool call `claude` is about to make may not write; nil when what it writes is inside `draft`. A
/// `draft` with a link in its path takes no write.
public func botWriteRefusal(_ call: Data, draft: String) -> String? {
    let refusal = "draft/ 안에만 쓸 수 있습니다"
    guard let input = ((try? JSONSerialization.jsonObject(with: call)) as? [String: Any])?["tool_input"] as? [String: Any],
          let path = (input["file_path"] ?? input["notebook_path"]) as? String, path.hasPrefix("/")
    else { return "\(refusal). 쓸 파일의 절대 경로를 읽지 못했습니다." }
    // `..` after a link leads elsewhere than its text says
    guard !path.split(separator: "/").contains(".."), realPath(draft) == draft, let real = realPathToWrite(path), real != draft, isInside(real, draft) else {
        return "\(refusal): \(path)"
    }
    return nil
}

/// nil for a link to nothing: the write would make what it names.
private func realPathToWrite(_ path: String) -> String? {
    var there = URL(fileURLWithPath: path), missing: [String] = []
    while true {
        if let real = realPath(there.path) { return ([real] + missing.reversed()).joined(separator: "/") }
        var info = stat()
        guard lstat(there.path, &info) != 0, there.path != "/" else { return nil }
        missing.append(there.lastPathComponent)
        there.deleteLastPathComponent()
    }
}

let botWhenLabel = "실행할 때:"

/// `CLAUDE.md` of every bot's folder. It teaches the format too: the bot has no other place to learn it from.
let botCommonRules = """
@bot.md

# 모든 bot이 지키는 규칙

너는 control-tower 앱의 bot이다. 사용자가 되풀이해서 알고 싶은 것을 이야기로 정하고, 정기 실행의 계획과 스크립트로 만든다. 사용자가 앱의 카드에서 승인하면 앱이 정한 때마다 스크립트를 실행하고, 그 출력으로 다른 `claude`가 보고서를 쓴다.

- 모호한 점은 한 번에 하나씩 묻는다.
- `bot.md`에 `\(botWhenLabel)` 줄이 있으면 사용자가 이미 정한 것이다. 언제 실행할지 묻지 않고 계획의 `when`에 그대로 쓴다. `매일`은 일곱 요일을 모두 적는다. 사용자가 이야기하다가 바꾸자고 하면 `when`과 `draft/bot.md`의 그 줄을 함께 고친다.
- 계획을 쓰기 전에, 읽을 자료가 실제로 있고 쓸 명령이 이 Mac에서 되는지 확인한다.
- 파일은 `draft/` 안에만 쓴다. 계획은 `draft/plan.json`, 스크립트는 `draft/collect.sh`, 고칠 목표와 지침은 `draft/bot.md`다. 다른 파일은 앱이 쓴다.
- 파일은 Write와 Edit 도구로 쓴다. 셸 명령으로 쓰면 그때마다 사용자에게 묻게 된다.
- 초안을 다 쓰면 사용자에게 옆의 카드에서 시험 실행하고 승인하라고 말한다. 승인은 사용자만 한다.
- 초안을 쓴 뒤 5초쯤 지나 `draft/error.txt`가 있으면 읽고 고친다. 초안이 맞으면 앱이 그 파일을 지운다.
- 정기 실행은 계획의 `when`으로만 만든다. `cron`, `launchd`, 스스로 예약하는 도구를 쓰지 않는다.
- 스크립트에 비밀번호와 토큰을 적지 않는다.
- 지난 보고서는 `reports/`, 실행 기록은 `runs.jsonl`에 있다. 보고서의 파일 이름은 UTC 시각이다.

## draft/plan.json

```json
{
  "when": [{"days": ["mon", "tue", "wed", "thu", "fri"], "time": "09:00"}, {"everyMinutes": 60}],
  "script": 60,
  "readFolders": [],
  "writeFolders": [],
  "docker": false,
  "report": "보고서에 담을 것",
  "notify": true,
  "quietMinutes": 0
}
```

- `when`(필수): 실행할 때의 목록. 요일과 시각, 또는 몇 분마다(1~1440).
- `report`(필수): 보고서에 담을 것.
- `script`: `collect.sh`의 제한 시간(초, 1~3600). 스크립트가 없으면 이 칸을 뺀다.
- `readFolders`: 보고서를 쓰는 `claude`가 읽을 폴더. `writeFolders`: 스크립트가 쓸 폴더. 실제 절대 경로만 적는다. 꼭 필요할 때만 적는다.
- `docker`: 스크립트가 Docker를 쓰면 `true`.
- `notify`: 보고서가 나오면 알릴지. `quietMinutes`: 보고서와 다음 보고서 사이의 최소 시간(분).

## draft/collect.sh

- 앱이 macOS의 bash 3.2로 실행한다. 파일을 쓸 수 있는 곳은 실행마다 새로 만드는 현재 폴더와 `writeFolders`뿐이고, 자기가 띄운 것 말고는 다른 프로세스를 끝내지 못한다. `draft/`는 읽지 못한다.
- 임시 파일은 `mktemp ./x.XXXXXX`처럼 경로를 주어 만든다.
- 출력이 보고서의 자료다. 알릴 것이 없으면 아무것도 출력하지 않고 종료 코드 0으로 끝낸다. 그러면 보고서를 만들지 않는다. "문제가 있을 때만 알리기"는 이렇게 만든다.
- 실패하면 stderr에 이유를 쓰고 0이 아닌 종료 코드로 끝낸다.

"""
