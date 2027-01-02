import Foundation

/// Every outside read collect makes. `live` runs the real commands; tests swap single fields.
struct CollectDeps {
    var psSnapshot: () -> [PsRow]
    var loadTeams: ([Pane]) throws -> [RawTeam]
    var loadCodexSessions: ([PsRow]) -> [CodexRecord]
    var listPanes: () -> [Pane]?
    var listClients: () -> [TmuxClient]
    var loadClaudeSessions: () -> [ClaudeRecord]
    var capturePane: (String) -> String
    var lastMessages: (String, AgentKind) -> LastMessages
    var envOf: (Int, [String]) -> [String: String]

    static var live: CollectDeps {
        CollectDeps(
            psSnapshot: { TowerCore.psSnapshot() },
            loadTeams: { try TowerCore.loadTeams(panes: $0) },
            loadCodexSessions: { TowerCore.loadCodexSessions(rows: $0) },
            listPanes: { TowerCore.listPanes() },
            listClients: { TowerCore.listClients() },
            loadClaudeSessions: { TowerCore.loadClaudeSessions() },
            capturePane: { TowerCore.capturePane($0) },
            lastMessages: { TowerCore.lastMessages($0, agent: $1) },
            envOf: { TowerCore.envOf(pid: $0, keys: $1) }
        )
    }
}

/// The process-level fields join needs, from either a Claude or a Codex record.
struct Proc {
    var pid: Int
    var cwd: String
    var startedAt: String?
    var status: Status
    var since: String?
    var transcript: String?
    var title: String
    var dialog: OpenDialog? = nil
    var dialogOpen = false
    var backgroundCommand = false
    var promptedAt: String? = nil
    var leftTranscript: String? = nil
}

private func tmuxOf(_ p: Pane) -> TmuxRef {
    TmuxRef(session: p.session, window: p.window, pane: p.pane)
}

/// A Session as join builds it; last_* and permission_prompt are filled by enrich.
private func sessionFields(handle: String, agent: AgentKind, proc: Proc?, tmux: TmuxRef?, title: String,
                           spool: Int = 0, termProgram: String? = nil) -> Session {
    let status = proc?.status ?? .unknown
    var s = Session(
        handle: handle, agent: agent, pid: proc?.pid ?? 0, cwd: proc?.cwd ?? "", startedAt: proc?.startedAt,
        status: status, myTurn: deriveMyTurn(status: status, spool: spool) || proc?.dialog != nil, since: proc?.since,
        permissionPrompt: proc?.dialog == .permission, title: title, tmux: tmux, transcript: proc?.transcript,
        lastUser: "", lastAssistant: "", termProgram: termProgram
    )
    s.dialog = proc?.dialog
    s.dialogOpen = proc?.dialogOpen ?? false
    s.backgroundCommand = proc?.backgroundCommand ?? false
    s.promptedAt = proc?.promptedAt
    s.leftTranscript = proc?.leftTranscript
    return s
}

private let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh"]

/// The pane's processes are read, and each is a shell: a CLI the board has no record of, one that is starting or one
/// it does not know, is still a process there.
private func onlyShell(in pane: Pane, rows: [PsRow]) -> Bool {
    guard var level = rows.first(where: { $0.pid == pane.pid }).map({ [$0] }) else { return false }
    var pids = Set<Int>()
    while !level.isEmpty {
        guard level.allSatisfy(isShell) else { return false }
        pids.formUnion(level.map(\.pid))
        level = rows.filter { pids.contains($0.ppid) && !pids.contains($0.pid) }
    }
    return true
}

private func isShell(_ r: PsRow) -> Bool {
    let command = r.args.prefix { $0 != " " }.split(separator: "/").last ?? ""
    return shells.contains(String(command.trimmingPrefix("-")))
}

/// Pure join of raw source outputs into a Board, before enrich.
func join(teams: [TeamSeed], panes: [Pane], claude: [ClaudeRecord], codex: [CodexRecord], rows: [PsRow], at: String) -> Board {
    let paneById = Dictionary(panes.map { ($0.pane, $0) }, uniquingKeysWith: { $1 })
    let paneByPid = Dictionary(panes.map { ($0.pid, $0) }, uniquingKeysWith: { $1 })
    let workerKey = { (session: String, pane: String) in "\(session)\t\(pane)" }
    let listed = Set(panes.map { workerKey($0.session, $0.pane) })
    let workerKeys = Set(teams.flatMap { t in t.workers.map { workerKey(t.sessionName, $0.paneId) } })
    var matched: [String: (agent: AgentKind, proc: Proc, tmux: TmuxRef)] = [:]
    var loose: [Session] = []

    // A second process claiming an already-matched worker pane falls through to loose.
    func claim(_ tmux: TmuxRef?, _ agent: AgentKind, _ proc: Proc) -> Bool {
        guard let tmux else { return false }
        let key = workerKey(tmux.session, tmux.pane)
        guard workerKeys.contains(key), matched[key] == nil else { return false }
        matched[key] = (agent, proc, tmux)
        return true
    }

    // A crashed Claude leaves its sessions/<pid>.json behind; if the pid was
    // reused, the ps start time no longer matches procStart and the file is stale.
    let startOf = Dictionary(rows.map { ($0.pid, $0.lstart) }, uniquingKeysWith: { $1 })
    func stale(_ c: ClaudeRecord) -> Bool {
        guard let procStart = parseISO(c.procStart), let entry = startOf[c.pid], let lstart = parseISO(entry) else { return false }
        return abs(lstart - procStart) > 5000
    }

    // The pane a process runs in, by its ancestors: a shell or launcher between the pane and the agent. A process in
    // `inside` on the way up owns that pane, and this one only runs within it: no pane then (R37 S1).
    func paneAbove(_ pid: Int, inside: Set<Int> = []) -> Pane? {
        for a in ancestors(of: pid, in: rows) {
            if inside.contains(a) { return nil }
            if let p = paneByPid[a] { return p }
        }
        return nil
    }

    let claudes = claude.filter { !stale($0) }
    let claudePids = Set(claudes.map(\.pid))
    for c in foldParked(claudes) {
        // Claude Code records its pane in `tmux`, but not always (T111): without it, the ancestors, as for Codex;
        // a Claude started inside another Claude is that one's child, not the pane's worker
        let pane = c.tmux.map { paneById[$0.pane] } ?? paneAbove(c.pid, inside: claudePids)
        // one started while the app's terminal shows its pane records the app's own session, which `panes` leaves out
        let recorded = c.tmux.flatMap { t in
            (t.session.hasSuffix("-ct") || t.session.hasPrefix("ct-")) && pane != nil && !listed.contains(workerKey(t.session, t.pane)) ? nil : t
        }
        let tmux = recorded ?? pane.map(tmuxOf)
        let title = pane?.title.nonEmpty ?? c.name.nonEmpty ?? ""
        let proc = Proc(pid: c.pid, cwd: c.cwd, startedAt: c.startedAt, status: c.status, since: c.since,
                        transcript: c.transcript, title: title, dialog: c.dialog, dialogOpen: c.dialogOpen,
                        backgroundCommand: c.backgroundCommand, promptedAt: c.promptedAt, leftTranscript: c.leftTranscript)
        if claim(tmux, .claude, proc) { continue }
        loose.append(sessionFields(handle: handleOf(tmux, pid: c.pid), agent: .claude, proc: proc, tmux: tmux, title: title))
    }

    for x in codex {
        let pane = paneAbove(x.pid)
        let tmux = pane.map(tmuxOf)
        let title = pane?.title.nonEmpty ?? x.title.nonEmpty ?? ""
        let proc = Proc(pid: x.pid, cwd: x.cwd, startedAt: x.startedAt, status: x.status, since: x.since,
                        transcript: x.transcript, title: title, promptedAt: x.turnStartedAt)
        if claim(tmux, .codex, proc) { continue }
        loose.append(sessionFields(handle: handleOf(tmux, pid: x.pid), agent: .codex, proc: proc, tmux: tmux, title: title,
                                   termProgram: tmux == nil ? x.termProgram : nil))
    }

    // a team's panes as drawn: its windows in order, each window's panes as its layout reads
    func screenOrder(session: String) -> [String: Int] {
        let windows = Dictionary(panes.filter { $0.session == session }.compactMap { p in
            p.windowIndex.flatMap { i in p.layout.map { (i, $0) } }
        }, uniquingKeysWith: { a, _ in a })
        let order = windows.keys.sorted().flatMap { panesInReadingOrder(layout: windows[$0]!) }
        return Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    }

    return Board(at: at, teams: teams.map { team in
        let placed = screenOrder(session: team.sessionName)
        var t = Team(name: team.name, sessionName: team.sessionName, startedAt: team.startedAt, attached: team.attached,
             workers: team.workers.map { w in
                 let m = matched[workerKey(team.sessionName, w.paneId)]
                 let pane = paneById[w.paneId]
                 var s = sessionFields(
                     handle: w.handle, agent: m?.agent ?? w.agent, proc: m?.proc,
                     tmux: m?.tmux ?? (w.alive ? pane.map(tmuxOf) : nil),
                     title: m?.proc.title ?? pane?.title ?? "", spool: w.spool
                 )
                 if !w.alive { s.myTurn = false }
                 s.cwd = m?.proc.cwd.nonEmpty ?? w.cwd.nonEmpty ?? ""
                 var worker = Worker(session: s, workerName: w.workerName, role: w.role, description: w.description,
                                     paneId: w.paneId, alive: w.alive, spool: w.spool, inbox: w.inbox,
                                     sentPending: w.sentPending, oldestPendingAt: w.oldestPendingAt, stateFile: w.stateFile)
                 worker.screenOrder = w.alive ? placed[w.paneId] : nil
                 if m == nil, w.alive, let pane, onlyShell(in: pane, rows: rows) { worker.shellOnlyReads = 1 }
                 return worker
             })
        t.hasTaskBoard = team.hasTaskBoard
        t.group = team.group
        return t
    }, loose: loose)
}

/// Fills last_* (transcript tail), permission_prompt (pane capture, unless the agent said what its dialog asks) and
/// term_program (outside tmux).
func enrich(_ board: Board, deps: CollectDeps) -> Board {
    /// `cli` false: the pane's screen is what a CLI that ended left there.
    func one(_ s: Session, spool: Int, alive: Bool, cli: Bool) -> Session {
        var out = s
        if let t = s.transcript {
            let m = deps.lastMessages(t, s.agent)
            out.lastUser = m.lastUser
            out.lastAssistant = m.lastAssistant
            out.cache = m.cache
        }
        if s.tmux == nil, s.termProgram == nil, s.pid != 0 {
            out.termProgram = deps.envOf(s.pid, ["TERM_PROGRAM"])["TERM_PROGRAM"]
        }
        guard let tmux = s.tmux, s.dialog == nil, cli else { return out }
        var p = applyPermissionPrompt(out, captured: deps.capturePane(tmux.pane))
        p.myTurn = alive && (deriveMyTurn(status: p.status, spool: spool) || p.permissionPrompt)
        return p
    }
    var b = board
    for t in b.teams.indices {
        for w in b.teams[t].workers.indices {
            let worker = b.teams[t].workers[w]
            b.teams[t].workers[w].session = one(worker.session, spool: worker.spool, alive: worker.alive,
                                                  cli: worker.shellOnlyReads == 0)
        }
    }
    b.loose = b.loose.map { one($0, spool: 0, alive: true, cli: true) }
    return b
}

/// A board plus why it may be missing teams. The error stays outside Board so
/// `--once` keeps its JSON shape.
public struct Snapshot: Sendable {
    public var board: Board
    /// Why the board's teams are not all read this time, one line per failure: tmux or my-team's state folder (the
    /// previous board kept whole), a team's manifest (that team left out), a worker's mailbox (its last counts kept).
    public var myTeamError: String?
    /// `board` is the one of an earlier read, kept whole: this read tells nothing of the sessions.
    public var isPrevious = false
}

/// What one read alone does not tell of a worker: how many in a row found only a shell in its pane, and when its turn
/// began.
private func carryOver(_ board: Board, from previous: Board?) -> Board {
    var b = board
    for t in b.teams.indices {
        let before = previous?.teams.first { $0.name == b.teams[t].name }
        for w in b.teams[t].workers.indices {
            let worker = b.teams[t].workers[w]
            let last = before?.workers.first { $0.workerName == worker.workerName && $0.paneId == worker.paneId }
            b.teams[t].workers[w].turnBegan = turnBegan(worker.session, after: last)
            if worker.shellOnlyReads > 0 {
                b.teams[t].workers[w].shellOnlyReads = min((last?.shellOnlyReads ?? 0) + 1, Worker.readsToMissTheProcess)
            }
        }
    }
    return b
}

/// The session's own times do not say it: `since` moves with each dialog of a turn, a prompt typed while it works joins
/// the turn, and the end of a background command starts a turn without a prompt.
private func turnBegan(_ s: Session, after last: Worker?) -> Double? {
    func inTurn(_ s: Session) -> Bool { s.status == .busy || s.dialog != nil }
    if let last, last.pid == s.pid {
        let prompted = s.promptedAt != nil && s.promptedAt != last.promptedAt
        let sameTurn = inTurn(last.session) ? !prompted || s.since == last.since : !prompted && !inTurn(s)
        if sameTurn { return last.turnBegan }
    }
    return [s.promptedAt, inTurn(s) ? s.since : nil].compactMap(parseISO).max()
}

/// One full collection pass. A read the teams rest on that fails keeps `previous` whole until a read succeeds: a
/// team gone for one read would close its terminal (T157). With no previous board, unreadable my-team state degrades
/// to no teams instead of failing the board.
func snapshot(deps: CollectDeps, previous: Board? = nil, now: Date = Date()) -> Snapshot {
    let paneRead = deps.listPanes()
    let tmuxFailed = "tmux가 pane 목록에 답하지 않음" + (previous == nil ? "" : " · 직전 목록을 보입니다")
    if paneRead == nil, let previous { return Snapshot(board: previous, myTeamError: tmuxFailed, isPrevious: true) }
    let rows = deps.psSnapshot()
    let panes = paneRead ?? []
    var errors = paneRead == nil ? [tmuxFailed] : []
    let read: [RawTeam]
    do {
        read = try deps.loadTeams(panes)
    } catch {
        warn("\(error)")
        if let previous { return Snapshot(board: previous, myTeamError: "\(error) · 직전 목록을 보입니다", isPrevious: true) }
        errors.append("\(error)")
        read = []
    }
    errors += read.compactMap { t in t.unreadable.map { "\(t.teamName) 팀을 보이지 못함: \($0)" } }
    let rawTeams = read.filter { $0.unreadable == nil && $0.teamAlive }.map { t in
        var t = t
        let before = previous?.teams.first { $0.name == t.teamName }
        for i in t.workers.indices {
            guard let failed = t.workers[i].mailboxError else { continue }
            errors.append("\(t.teamName)/\(t.workers[i].name) mailbox: \(failed)")
            if let w = before?.workers.first(where: { $0.workerName == t.workers[i].name }) {
                (t.workers[i].unread, t.workers[i].sentPending, t.workers[i].oldestPendingAt) = (w.inbox, w.sentPending, w.oldestPendingAt)
            }
        }
        return t
    }
    let codex = deps.loadCodexSessions(rows)
    let clients = deps.listClients()
    let teams = rawTeams.map { toTeam($0, clients: clients) }
    let board = carryOver(join(teams: teams, panes: panes, claude: deps.loadClaudeSessions(), codex: codex, rows: rows,
                               at: isoString(now)), from: previous)
    return Snapshot(board: enrich(markTerminals(board, rows: rows, clients: clients), deps: deps),
                    myTeamError: errors.isEmpty ? nil : errors.joined(separator: "\n"))
}

/// Fills `inTerminal` of loose sessions from reads collect already made.
func markTerminals(_ board: Board, rows: [PsRow], clients: [TmuxClient]) -> Board {
    let withTTY = Set(rows.filter(\.hasTTY).map(\.pid))
    let attached = Set(clients.map(\.session))
    var b = board
    for i in b.loose.indices {
        b.loose[i].inTerminal = b.loose[i].tmux.map { attached.contains($0.session) } ?? withTTY.contains(b.loose[i].pid)
    }
    return b
}

/// One snapshot of every my-team worker and local Claude / Codex session.
/// ponytail: sources run one after another, as blocking reads off the caller's
/// executor; run them concurrently if a pass gets slow.
public func collect() async -> Board {
    snapshot(deps: .live).board
}

/// `collect()` plus the read failures, for a UI that has no stderr to show; a failed read keeps `previous`.
public func collectSnapshot(previous: Board? = nil) async -> Snapshot {
    snapshot(deps: .live, previous: previous)
}
