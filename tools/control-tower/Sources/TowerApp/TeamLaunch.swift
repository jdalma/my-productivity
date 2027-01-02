import Foundation
import TowerCore

// Starting a my-team team from the board, in a new Ghostty window: a new team that Claude writes with the user,
// or a stopped one (after a reboot, say) with the workers its last run had, each in a new conversation.
// The board itself writes no file: the terminal it opens does, in front of the user.

let teamsDir = homeDirectory() + "/teams"

/// The config that starts one run of a team again: its workers as that run had them, each with what `base` (the
/// team's config) gives it, else its agent and folder. Every worker starts a new conversation, a `--resume` in its
/// launch args taken out: resuming would write each worker's whole last conversation to the prompt cache again,
/// while my-team's startup notice has a new conversation pick up the last run from the board's open work, the last
/// handoff and its mailbox. A worker whose folder is gone (`folderIsGone`) is left out, and named in `gone`.
/// `roster` names configured workers that come back whatever the run's sessions are: a worker that never took its
/// startup notice leaves no transcript, and one that kept its conversation through `start --continue` has its
/// transcript in an earlier run (`teamRuns` dates a run by when its transcripts began). An orchestrator left out
/// either way stops the whole team.
func resumeConfig(_ base: [String: Any], run: [HistorySession], roster: Set<String> = []) -> ResumeConfig {
    var newest: [String: HistorySession] = [:]
    for h in run {
        guard let name = h.member?.worker else { continue }
        if let seen = newest[name], (parseISO(seen.updatedAt) ?? 0) >= (parseISO(h.updatedAt) ?? 0) { continue }
        newest[name] = h
    }
    let configured = (base["workers"] as? [[String: Any]] ?? []).filter { ($0["name"] as? String).map { newest[$0] != nil || roster.contains($0) } ?? false }
    let named = Set(configured.compactMap { $0["name"] as? String })
    let added = newest.keys.filter { !named.contains($0) }.sorted().map { name -> [String: Any] in
        ["name": name, "agent_type": newest[name]!.agent.rawValue, "cwd": newest[name]!.workspace]
    }
    let all = configured + added
    var config = base
    config["workers"] = all.filter { !folderIsGone($0["cwd"]) }.map { worker in
        guard worker["agent_type"] as? String == "claude", let args = worker["launch_args"] as? [String] else { return worker }
        var w = worker
        w["launch_args"] = withoutResume(args)
        return w
    }
    let gone = all.filter { folderIsGone($0["cwd"]) }
        .map { GoneWorker(name: $0["name"] as? String ?? "", cwd: $0["cwd"] as? String ?? "") }
    return ResumeConfig(config: config, gone: gone, roles: all.contains { $0["role"] is String })
}

/// Claude's args without the ones that carry a conversation over (what my-team's `continuesConversation` counts):
/// `--resume`/`-r` with the id after it (a following flag is not an id), `--resume=<id>`, `--continue`, `-c`.
func withoutResume(_ args: [String]) -> [String] {
    var out: [String] = []
    var i = 0
    while i < args.count {
        let a = args[i]
        if a == "--resume" || a == "-r" {
            i += (i + 1 < args.count && !args[i + 1].hasPrefix("-")) ? 2 : 1
            continue
        }
        if !(a.hasPrefix("--resume=") || a == "--continue" || a == "-c") { out.append(a) }
        i += 1
    }
    return out
}

/// A worker the resume left out: its folder is gone.
struct GoneWorker: Equatable {
    let name: String
    let cwd: String
}

/// The config a resume writes, and the workers it left out.
struct ResumeConfig {
    var config: [String: Any]
    var gone: [GoneWorker] = []
    /// A worker of the run, left out or not, declares a role: my-team then needs an orchestrator among the rest.
    var roles = false

    var workers: [[String: Any]] { config["workers"] as? [[String: Any]] ?? [] }

    /// What the user is told before the resume starts (T229, R15): nil when no worker was left out. `stops` when
    /// my-team start would refuse what is left: no worker (parser.js `workers must be a non-empty array`), or a
    /// role team whose every orchestrator was left out (parser.js `no 'orchestrator'`; without it the team would come
    /// up as peers when only the orchestrator declared a role); neither names the folder.
    func problem(team: String) -> (stops: Bool, failure: Failure)? {
        guard !gone.isEmpty else { return nil }
        let list = gone.map { "\($0.name) (\($0.cwd))" }.joined(separator: ", ")
        let isOrchestrator = { (w: [String: Any]) in w["role"] as? String == "orchestrator" }
        if workers.isEmpty {
            return (true, Failure(title: "“\(team)” 팀을 이어서 띄우지 못함",
                                  reason: "모든 워커의 작업 폴더가 없습니다: \(list)"))
        }
        if roles && !workers.contains(where: isOrchestrator) {
            return (true, Failure(title: "“\(team)” 팀을 이어서 띄우지 못함",
                                  reason: "orchestrator의 작업 폴더가 없어 역할 팀을 띄울 수 없습니다. 작업 폴더가 없는 워커: \(list)"))
        }
        return (false, Failure(title: "“\(team)” 팀을 워커 \(gone.count)개 없이 띄움",
                               reason: "작업 폴더가 없어 뺀 워커: \(list)"))
    }
}

/// A worker folder my-team would accept the form of (absolute, `~` or `~/…`, `~` being `$HOME` as in my-team's
/// config/parser.js) but that is no longer a directory: a removed worktree. my-team start refuses a config naming
/// one, so the resume leaves that worker out. Any other cwd is kept for my-team to judge and report.
func folderIsGone(_ cwd: Any?, home: String = homeDirectory()) -> Bool {
    guard let cwd = cwd as? String, cwd == "~" || cwd.hasPrefix("~/") || cwd.hasPrefix("/") else { return false }
    let path = cwd == "~" ? home : cwd.hasPrefix("~/") ? home + cwd.dropFirst() : cwd
    var isDir: ObjCBool = false
    return !(FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue)
}

/// The config in `dir` that names `team`: the one 실행 lists for it (`teamConfigs`), so 실행 and the resume of
/// a stopped team start from the same file (T208). The `.resume.json` the board wrote last time is never the base:
/// it carries old session ids.
func teamConfigPath(named team: String, in dir: String) -> String? {
    teamConfigs(in: dir).configs.first { $0.team == team }?.path
}

private func modified(_ path: String) -> Date {
    (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
}

/// The teams the board has asked to start and not yet seen running. One click starts a team; another click on it
/// does nothing until the board sees it run, its start fails, or `wait` passes after its start returned (my-team waits
/// up to 30 s for its panes, then returns).
struct TeamLaunches {
    static let wait: TimeInterval = 120
    private struct Launch {
        var at: Date
        /// The board's screen picks when the user clicked: another pick since means they moved on.
        var picks: Int
        /// Set once `my-team start` returned, with the config it started from; a new session's folder.
        var config: String?
        /// The board saw it run before its start returned: no 띄우는 중 line, kept for `ran` to open its screen
        /// (a new session's is open by then).
        var seen = false
        /// What a 새 세션… asked for, or the folder of a 지난 세션; nil for a team started from a config.
        var session: NewSession?
    }
    private var started: [String: Launch] = [:]

    /// Being started and not yet seen running.
    func pending(_ team: String) -> Bool { started[team].map { !$0.seen } ?? false }

    /// false while `team` is already being started.
    mutating func begin(_ team: String, at now: Date, picks: Int = 0, session: NewSession? = nil) -> Bool {
        guard started[team] == nil else { return false }
        started[team] = Launch(at: now, picks: picks, session: session)
        return true
    }

    mutating func cancel(_ team: String) { started[team] = nil }

    func holds(_ team: String) -> Bool { started[team] != nil }

    /// The single sessions the board sees run for the first time, asked before `settle` counts them as seen. Their screens
    /// open now, before `my-team solo` returns: claude may ask there whether to trust the folder.
    func sessionsToShow(running: Set<String>, picks: Int) -> [String] {
        started.filter { team, l in l.session != nil && !l.seen && l.picks == picks && running.contains(team) }.keys.sorted()
    }

    /// The teams being started and not yet seen running, by name.
    var teams: [String] { started.filter { !$0.value.seen }.keys.sorted() }

    /// `my-team start` of `team` returned: the board has `wait` from now to see it run. true when the user picked no
    /// other screen since the click, so the team's screen may open; false leaves them where they went (T164 U32).
    mutating func ran(_ team: String, config: String, at now: Date, picks: Int) -> Bool {
        guard var l = started[team] else { return false }
        let stayed = l.picks == picks
        if l.seen {
            started[team] = nil
        } else {
            (l.at, l.config) = (now, config)
            started[team] = l
        }
        return stayed
    }

    /// Drops the teams that run now, and returns the ones whose start returned `wait` ago with no team on the board:
    /// a failure to say, not a line that goes (T164 U31). A start still running is left to its own timeout; one whose
    /// team already runs is kept as seen until it returns, which opens its screen (R158 S1).
    mutating func settle(running: Set<String>, now: Date) -> [(team: String, config: String, session: NewSession?)] {
        var late: [(team: String, config: String, session: NewSession?)] = []
        for team in running where started[team]?.config == nil { started[team]?.seen = true }
        started = started.filter { team, l in
            if running.contains(team) { return l.config == nil }
            if l.seen { return true }
            guard let config = l.config, now.timeIntervalSince(l.at) >= Self.wait else { return true }
            late.append((team, config, l.session))
            return false
        }
        return late.sorted { $0.team < $1.team }
    }
}

extension TeamLaunches {
    /// `my-team start` of `team` ended, with `error` when it failed: whether the team's screen may open, and the
    /// failure to say. A start my-team refused because the team runs already (`teamAlreadyRuns`) ended as one that
    /// ran: the team is up, and the board has `wait` to see it.
    mutating func ended(_ team: String, config: String, error: (any Error)?, at now: Date,
                        picks: Int) -> (opens: Bool, failure: Failure?) {
        if let error, !teamAlreadyRuns(error) {
            cancel(team)
            return (false, teamStartFailure(team: team, config: config, error))
        }
        return (ran(team, config: config, at: now, picks: picks), nil)
    }
}

/// The new-team terminal's command: makes `teams` when the machine has none yet, and starts Claude in it.
func newTeamCommand(teams: String, claude: String) -> [String] {
    ["/bin/sh", "-c", #"mkdir -p "$1" && cd "$1" && exec "$2" "$3""#, "sh", teams, claude, newTeamPrompt]
}

/// What Claude is asked first in a new-team terminal.
let newTeamPrompt = """
    ~/teams 에 my-team 팀을 새로 만들고 띄운다. 먼저 나에게 팀의 목적, 어느 팀(group, 예: shop)의 피처인지, 필요한 워커(이름·역할·작업 폴더·할 일)를 묻는다. \
    답을 들으면 my-team 스킬의 config 형식으로 ~/teams/<team_name>.json 을 쓰고, 팀을 알려 줬으면 그 값을 "group" 에 넣는다. 기존 ~/teams/*.json 을 참고하되 \
    보드가 이어 띄우기용으로 쓴 *.resume.json 은 옛 세션 id가 들어 있으니 참고하지 않고, \
    같은 git 저장소를 고치는 워커가 둘 이상이면 워커마다 `git worktree add <저장소>/.worktrees/<워커> -b <team>/<워커>` 로 \
    worktree를 만들어 그 폴더를 cwd로 쓴다(읽기만 하는 워커는 원래 폴더를 써도 된다). \
    같은 이름의 파일이 있으면 덮어쓰기 전에 묻는다. 내가 확인하면 `my-team start --config <그 파일>` 로 띄운다. \
    띄운 뒤에는 Control Tower 보드의 사이드바에 그 팀이 보이고, 팀 줄을 누르면 앱 안에서 모든 워커의 pane을, 워커 줄을 누르면 그 워커의 터미널을 본다고 알려 준다. \
    다음부터는 보드의 실행 메뉴에서 그 팀을 고르면 앱이 터미널 창 없이 띄운다고도 알려 준다.
    """

/// The config a stopped team starts from. Its workers are the ones its last run had (the manifest keeps workers
/// added or removed mid-run); with no manifest, the config alone. The brief and settings (`extra_prompt`, `deny`,
/// `long_lived`, `env`) of a worker the `~/teams` config names are the config's, even one it leaves out: the user may
/// have changed them since the run. Those of a worker added mid-run are the manifest's, its only record.
func teamBase(_ team: String, teams: String = teamsDir,
              stateBase: String = stateRootBase()) -> [String: Any]? {
    func read(_ path: String) -> [String: Any]? {
        FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    }
    let config = teamConfigPath(named: team, in: teams).flatMap(read)
    guard let manifest = read("\(stateBase)/\(team)/manifest.json") else { return config }
    let configured = Dictionary((config?["workers"] as? [[String: Any]] ?? []).compactMap { w in
        (w["name"] as? String).map { ($0, w) }
    }, uniquingKeysWith: { a, _ in a })
    let keys: Set = ["name", "role", "agent_type", "cwd", "description", "launch_args"]
    let addedKeys = keys.union(["extra_prompt", "deny", "long_lived", "env"])
    var base = config ?? [:]
    base["team_name"] = team
    // the group the last run had, when the config does not name one: a team started from its manifest keeps it
    if base["group"] == nil, let group = manifest["group"] as? String, !group.isEmpty { base["group"] = group }
    base["workers"] = (manifest["workers"] as? [[String: Any]] ?? []).map { ran in
        // null in the manifest is a field the worker does not have, as a role; my-team refuses it in a config
        let ran = ran.filter { !($0.value is NSNull) }
        guard let config = configured[ran["name"] as? String ?? ""] else { return ran.filter { addedKeys.contains($0.key) } }
        return config.merging(ran.filter { keys.contains($0.key) }) { _, last in last }
    }
    return base
}

enum TeamLaunchError: LocalizedError {
    case noConfig(String)

    var errorDescription: String? {
        switch self {
        case .noConfig(let team): "~/teams 에 team_name이 \(team)인 config가 없고, my-team 기록(manifest)도 없습니다."
        }
    }
}

/// A team config in `~/teams` the 실행 menu offers.
struct TeamConfig: Equatable {
    let team: String
    let path: String
    /// The config's workers: what `start --continue` starts. A team with a run in the history shows what its
    /// resume starts instead (`launchWorkerCounts`).
    let workers: Int
    let modified: Date
    /// The other files in `~/teams` that name the team; the newest, `path`, is the one started (T209 R3 S1).
    var others: [String] = []
    /// The config's `group`: the team this feature team belongs to, shown on its menu line.
    var group: String? = nil

    var file: String { (path as NSString).lastPathComponent }
}

/// A `.json` file in `~/teams` that is not offered, and why (T206 §2).
struct UnreadableConfig: Equatable {
    enum Reason: String { case notJSON = "JSON 아님", noTeamName = "team_name 없음", noWorkers = "workers 없음", denied = "읽기 권한 없음" }
    let file: String
    let reason: Reason
}

struct TeamConfigList: Equatable {
    var configs: [TeamConfig] = []
    var unreadable: [UnreadableConfig] = []
}

/// The team configs right in `dir`, one a team: the newest file that names it (`teamConfigPath` reads the same),
/// with the others named. The board's `.resume.json` and any file with `.bak` in its name are left out; any other
/// `.json` file that is not a team config is listed in `unreadable` with its reason.
func teamConfigs(in dir: String) -> TeamConfigList {
    let fm = FileManager.default
    var found: [String: [TeamConfig]] = [:]
    var unreadable: [UnreadableConfig] = []
    for name in ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).sorted()
    where name.hasSuffix(".json") && !name.hasSuffix(".resume.json") && !name.contains(".bak") {
        let path = "\(dir)/\(name)"
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { continue }
        guard let data = fm.contents(atPath: path) else {
            unreadable.append(UnreadableConfig(file: name, reason: .denied)); continue
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            unreadable.append(UnreadableConfig(file: name, reason: .notJSON)); continue
        }
        guard let team = json["team_name"] as? String, !team.isEmpty else {
            unreadable.append(UnreadableConfig(file: name, reason: .noTeamName)); continue
        }
        guard let workers = json["workers"] as? [Any], !workers.isEmpty else {
            unreadable.append(UnreadableConfig(file: name, reason: .noWorkers)); continue
        }
        found[team, default: []].append(TeamConfig(team: team, path: path, workers: workers.count, modified: modified(path),
                                                   group: (json["group"] as? String).flatMap { $0.isEmpty ? nil : $0 }))
    }
    let configs = found.values.map { files -> TeamConfig in
        // newest first; on the same time, the first by name
        let sorted = files.enumerated().sorted { a, b in
            a.element.modified != b.element.modified ? a.element.modified > b.element.modified : a.offset < b.offset
        }.map(\.element)
        var newest = sorted[0]
        newest.others = sorted.dropFirst().map(\.file).sorted()
        return newest
    }
    return TeamConfigList(configs: configs.sorted { $0.team < $1.team }, unreadable: unreadable)
}

/// 실행's `my-team start` of the config at `config`, run by the app with no terminal window: `--continue` keeps a
/// stopped team's mail and work files (a team with none starts new), `--detached` makes no terminal of its own. The
/// app's team screen attaches to it.
func teamStartArgv(config: String, myTeam: String) -> [String] {
    [myTeam, "start", "--continue", "--config", config, "--detached"]
}

/// my-team waits up to 30 s for a team's panes; a start still running after this is stopped and reported.
let teamStartTimeout: TimeInterval = 120
/// my-team, stopped while it makes the panes, closes them before it ends.
let teamStartGrace: TimeInterval = 30

/// A resumed run's config, written where `teamStartArgv` starts it from, its folder made if it is not there yet.
func writeTeamConfig(_ data: Data, to path: String) throws {
    try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    try (data + Data("\n".utf8)).write(to: URL(fileURLWithPath: path))
}

/// The 실행 failure alert: what my-team said (`myTeamSaid`), then the command to try by hand with the
/// team's own config.
func teamStartFailure(team: String, config: String, _ error: any Error) -> Failure {
    teamStartFailure(team: team, config: config, said: myTeamSaid(error))
}

func myTeamSaid(_ error: any Error) -> String {
    guard let e = error as? CommandError else { return error.localizedDescription }
    return e.output.split(separator: "\n").last.map(String.init) ?? "my-team이 \(e.status)로 끝났습니다."
}

/// my-team refused the start because the team runs already: one started elsewhere a moment ago, which the board has
/// not seen yet. Nothing failed for the user, who asked for the team to run.
// ponytail: my-team's own words; an exit code of its own for this if it ever gives one
func teamAlreadyRuns(_ error: any Error) -> Bool {
    (error as? CommandError)?.output.contains("is already running") == true
}

/// `my-team start` returned, and the board did not see the team within `TeamLaunches.wait` (T164 U31).
func teamNeverShowedFailure(team: String, config: String) -> Failure {
    teamStartFailure(team: team, config: config,
                     said: "my-team start는 끝났지만 \(Int(TeamLaunches.wait))초 안에 팀이 보드에 보이지 않았습니다.")
}

private func teamStartFailure(team: String, config: String, said: String) -> Failure {
    // the terminal command attaches where it runs, so it has no --detached
    let command = "my-team start --continue --config " + shellCommandLine([config])
    return Failure(title: "“\(team)” 팀을 띄우지 못함", reason: "\(said)\n터미널에서 \(command) 을 직접 실행해 보세요.")
}

/// `my-team shutdown` of one team, run without a shell.
func shutdownTeamArgv(team: String, myTeam: String) -> [String] { [myTeam, "shutdown", "--team", team] }

/// The 팀 종료 flow: a team is shut down only after the user pressed 팀 종료 in the dialog `ask` opened for it, and
/// once at a time. The dialog closing (`close`, which SwiftUI may do before or after a button's action) is apart from
/// 취소 (`cancel`), so a dialog closed another way does not come back and 팀 종료 still finds its team.
struct TeamShutdowns {
    /// The team whose confirmation dialog is open.
    private(set) var asking: String?
    /// The team the last dialog asked about, until 취소, 팀 종료 or the next dialog.
    private var asked: String?
    /// Teams being shut down: from the confirmation until the board no longer sees them run, or the command failed.
    private(set) var running: Set<String> = []

    /// false while `team` is being shut down already.
    mutating func ask(_ team: String) -> Bool {
        guard !running.contains(team) else { return false }
        asking = team
        asked = team
        return true
    }

    mutating func close() { asking = nil }

    mutating func cancel() {
        asking = nil
        asked = nil
    }

    /// Whether `team`'s dialog was the last one opened and not cancelled; it is now being shut down.
    mutating func confirm(_ team: String) -> Bool {
        guard asked == team else { return false }
        asking = nil
        asked = nil
        running.insert(team)
        return true
    }

    mutating func failed(_ team: String) { running.remove(team) }

    mutating func settle(running live: Set<String>) { running.formIntersection(live) }
}

/// How long `my-team shutdown` may take before the board gives up on it and the team can be shut down again.
let shutdownTimeout: TimeInterval = 30

/// The 팀 종료 dialog's message (T206 §1): what ends at once and what stays.
func shutdownMessage(workers: Int) -> String {
    "워커 \(workers)개와 tmux 세션이 바로 끝나고, 응답 중인 워커는 중간에 멈춥니다. "
        + "작업판·메일·manifest는 남아 있어, ‘실행’으로 다시 띄우면 워커마다 새 대화에서 작업판·마지막 handoff·메일로 이어갑니다. "
        + "오래 쉴 예정이면 종료 전에 PM에서 /my-team-handoff를 실행하세요."
}

/// A team's newest run in the history: the run its newest session belongs to, and when that session last changed.
struct TeamLastRun: Equatable {
    var run: TeamRun
    var updatedAt: String
}

/// Each team's newest run, by team name, from the sessions `teamRuns` gives a run.
func lastRuns(_ history: [HistorySession]) -> [String: TeamLastRun] {
    let byPath = Dictionary(history.map { ($0.transcriptPath, $0) }, uniquingKeysWith: { a, _ in a })
    var last: [String: TeamLastRun] = [:]
    for (path, run) in teamRuns(history) {
        guard let h = byPath[path] else { continue }
        if let seen = last[run.team], (parseISO(seen.updatedAt) ?? 0) >= (parseISO(h.updatedAt) ?? 0) { continue }
        last[run.team] = TeamLastRun(run: run, updatedAt: h.updatedAt)
    }
    return last
}

/// 실행's order: the team run last first, then the teams with no run in the history by name.
func launchOrder(_ configs: [TeamConfig], last: [String: TeamLastRun]) -> [TeamConfig] {
    configs.sorted { a, b in
        switch (last[a.team].flatMap { parseISO($0.updatedAt) }, last[b.team].flatMap { parseISO($0.updatedAt) }) {
        case let (x?, y?) where x != y: x > y
        case (_?, nil): true
        case (nil, _?): false
        default: a.team < b.team
        }
    }
}

/// How 실행 starts a team: a stopped run in the history comes back with that run's workers, each in a new
/// conversation (`Tower.resumeTeam`); a team with none starts from its config with `--continue`.
enum TeamLaunchPlan: Equatable {
    case resume(TeamRun)
    case start
}

func launchPlan(_ config: TeamConfig, last: [String: TeamLastRun]) -> TeamLaunchPlan {
    last[config.team].map { .resume($0.run) } ?? .start
}

/// When a team last ran, as 실행 shows it (T209): `오늘 14:30`, `어제 09:05`, `11-17 22:40` this year, else
/// `2025-12-03`; 24-hour, on the user's calendar and time zone.
func lastRunTime(_ iso: String, now: Date, calendar: Calendar = .current) -> String? {
    guard let ms = parseISO(iso) else { return nil }
    let date = Date(timeIntervalSince1970: ms / 1000)
    func format(_ pattern: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = pattern
        return f.string(from: date)
    }
    if calendar.isDate(date, inSameDayAs: now) { return "오늘 " + format("HH:mm") }
    if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
        return "어제 " + format("HH:mm")
    }
    if calendar.component(.year, from: date) == calendar.component(.year, from: now) { return format("MM-dd HH:mm") }
    return format("yyyy-MM-dd")
}

/// A 실행 menu line's second line: its group when the config names one, when the team last ran, or that it runs
/// or is being started, then its size.
func launchItemSubtitle(workers: Int, last: TeamLastRun?, running: Bool, launching: Bool, now: Date, group: String? = nil) -> String {
    let when = running ? "실행 중" : launching ? "띄우는 중" : last.flatMap { lastRunTime($0.updatedAt, now: now) } ?? "기록 없음"
    return ((group.map { [$0] } ?? []) + [when, "워커 \(workers)"]).joined(separator: " · ")
}

/// The sessions of one run in the history.
func runSessions(_ run: TeamRun, in history: [HistorySession]) -> [HistorySession] {
    let runs = teamRuns(history)
    return history.filter { runs[$0.transcriptPath] == run }
}

/// The config the resume of `run` starts (`Tower.resumeTeam` writes it): the team's base with each worker of the
/// manifest's roster, else each worker of the run.
func resumeConfig(for run: TeamRun, history: [HistorySession], teams: String = teamsDir,
                  stateBase: String = stateRootBase()) -> ResumeConfig? {
    guard let base = teamBase(run.team, teams: teams, stateBase: stateBase) else { return nil }
    var sessions = runSessions(run, in: history)
    // The manifest is the roster the run stopped with: a worker removed mid-run (remove-worker) stays down, and the
    // run's workers over time (more than my-team's 10, after a few successions) do not all come back.
    let manifest = FileManager.default.contents(atPath: "\(stateBase)/\(run.team)/manifest.json")
        .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
    let roster = (manifest?["workers"] as? [[String: Any]]).map { Set($0.compactMap { $0["name"] as? String }) }
    if let roster {
        sessions = sessions.filter { $0.member.map { roster.contains($0.worker) } ?? false }
    }
    return resumeConfig(base, run: sessions, roster: roster ?? [])
}

/// The worker count each 실행 line shows: what picking it starts (T208 R5 S1). A team with a run in the history
/// resumes that run's workers; one without starts its config's.
func launchWorkerCounts(_ configs: [TeamConfig], history: [HistorySession], teams: String = teamsDir,
                        stateBase: String = stateRootBase()) -> [String: Int] {
    let last = lastRuns(history)
    return Dictionary(uniqueKeysWithValues: configs.map { c in
        let resumed = last[c.team].flatMap { resumeConfig(for: $0.run, history: history, teams: teams, stateBase: stateBase) }
        return (c.team, resumed?.workers.count ?? c.workers)
    })
}

/// A 실행 menu line's tooltip: its file, when it last ran, and what picking it does; the team's other files.
func launchItemTooltip(_ config: TeamConfig, last: TeamLastRun?, running: Bool, home: String, now: Date) -> String {
    var lines = [abbreviate(config.path, home: home)] + (config.group.map { ["그룹 \($0)"] } ?? [])
    if running {
        lines.append("이 팀은 지금 실행 중입니다")
    } else if let last {
        lines += ["마지막 실행 " + relativeTime(last.updatedAt, now: now), "실행: 작업판을 이어 가고, 워커는 새 대화에서 작업판·마지막 handoff로 이어갑니다"]
    } else {
        lines.append("실행: 작업판을 이어 가고, 워커는 새 대화로 시작합니다")
    }
    if !config.others.isEmpty {
        lines.append("같은 팀 config: \(config.others.joined(separator: ", ")) (가장 최근 수정 파일로 띄움)")
    }
    return lines.joined(separator: "\n")
}

/// The 팀 종료 failure alert: my-team's last stderr line, or its exit code, then the command to try by hand.
func shutdownFailure(team: String, _ error: any Error) -> Failure {
    let said: String
    if let e = error as? CommandError {
        said = e.output.split(separator: "\n").last.map(String.init) ?? "my-team이 \(e.status)로 끝났습니다."
    } else {
        said = error.localizedDescription
    }
    return Failure(title: "“\(team)” 팀을 종료하지 못함",
                   reason: "\(said)\n터미널에서 my-team shutdown --team \(team) 을 직접 실행해 보세요.")
}
