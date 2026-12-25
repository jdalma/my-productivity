import Foundation

// Read-only: reads my-team's state files the way `my-team status --all --json`
// does (tools/my-team/src/commands/status.js). Nothing here writes, absorbs or consumes.

/// `MY_TEAM_STATE_ROOT_BASE` (trimmed, `~` and `~/` expanded) or `~/.my-team/sessions`, home being `$HOME`.
public func stateRootBase(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    let home = homeDirectory(env)
    let path = env["MY_TEAM_STATE_ROOT_BASE"]?.trimmed.nonEmpty.map { o in
        o == "~" ? home : o.hasPrefix("~/") ? home + o.dropFirst() : o
    } ?? "\(home)/.my-team/sessions"
    return URL(fileURLWithPath: path).standardizedFileURL.path
}

/// The fields of `<team>/manifest.json` a status needs.
struct Manifest: Decodable {
    var teamName: String
    var stateRoot: String
    var sessionName: String
    var startedAt: String?
    /// The team's group (config `group`, my-team writes it): the team several feature teams belong to.
    var group: String?
    /// Present when the team keeps a task board (`my-team start` writes it, T63); its value is not needed.
    var board: Present?
    var workers: [ManifestWorker]
}

/// A key whose presence is what counts: any value decodes, so a new shape never drops the team.
struct Present: Decodable {
    init(from decoder: any Decoder) {}
}

struct ManifestWorker: Decodable {
    var name: String
    var paneId: String
    var cwd: String?
    var agentType: String?
    var role: String?
    var description: String?
}

/// One team as `my-team status --all --json` reports it.
struct RawTeam {
    var teamName: String
    var session: String
    var startedAt: String?
    var teamAlive: Bool
    var group: String? = nil
    var hasTaskBoard = false
    var workers: [RawWorker]
    /// Why its manifest did not read; the team is then only a name for the board's error.
    var unreadable: String? = nil
}

struct RawWorker {
    var name: String
    var paneId: String
    var cwd: String?
    var agentType: String?
    var role: String?
    var description: String?
    var alive: Bool
    var state: String?
    var reason: String?
    var stateUpdatedAt: String? = nil
    var stateByHook = false
    var stateTurnError = false
    var stateWrittenAt: String? = nil
    var spool: Int
    var unread: Int
    var sentPending: Int
    var oldestPendingAt: String?
    /// Why its mailbox did not read; `unread` and `sentPending` are then 0 and mean nothing.
    var mailboxError: String? = nil
}

/// The my-team-owned part of a Team; collect adds the process-level Session fields.
struct TeamSeed: Decodable, Hashable {
    var name: String
    var sessionName: String
    var startedAt: String?
    var attached: Bool
    /// Not in the fixtures' JSON form: the manifest gives it, `toTeam` copies it.
    var hasTaskBoard = false
    /// Not in the fixtures' JSON form either: the manifest's `group`.
    var group: String? = nil
    var workers: [WorkerSeed]

    enum CodingKeys: String, CodingKey { case name, sessionName, startedAt, attached, workers }
}

struct WorkerSeed: Decodable, Hashable {
    var handle: String
    var workerName: String
    var role: String?
    var description: String
    var paneId: String
    var alive: Bool
    var agent: AgentKind
    var cwd: String?
    var spool: Int
    var inbox: Int
    var sentPending: Int
    var oldestPendingAt: String?
    var stateFile: StateFile?
}

struct MyTeamError: Error, CustomStringConvertible {
    var description: String
}

/// Every team under `base`, dead ones included. No base dir means no team was ever started.
/// Throws only when `base` exists but cannot be listed.
func loadTeams(base: String = stateRootBase(), panes: [Pane]) throws -> [RawTeam] {
    let fm = FileManager.default
    let names: [String]
    do {
        names = try fm.contentsOfDirectory(atPath: base)
    } catch CocoaError.fileReadNoSuchFile {
        return []
    } catch {
        throw MyTeamError(description: "cannot read my-team state dir \(base): \(error.localizedDescription)")
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return names
        .filter { !$0.hasSuffix(".bak") && $0 != ".omc" }
        .filter { (try? fm.attributesOfItem(atPath: "\(base)/\($0)"))?[.type] as? FileAttributeType == .typeDirectory }
        .sorted()
        .compactMap { name in
            guard let data = fm.contents(atPath: "\(base)/\(name)/manifest.json") else { return nil }
            do {
                return teamStatus(try decoder.decode(Manifest.self, from: data), panes: panes)
            } catch {
                warn("skip \(name): \(error)")
                return RawTeam(teamName: name, session: "", startedAt: nil, teamAlive: false, workers: [],
                               unreadable: "manifest.json: \(error)")
            }
        }
}

/// Liveness by (session, @worker_name, pane id): pane ids are server-global and get reused,
/// so a dead team's manifest can point at another team's live pane. The team is alive while one of its workers is,
/// as in my-team's team-liveness.js: a split-pane team's session is someone else's and outlives the team.
func teamStatus(_ m: Manifest, panes: [Pane]) -> RawTeam {
    let session = String(m.sessionName.prefix { $0 != ":" })
    let inSession = panes.filter { $0.session == session }
    let root = m.stateRoot.trimmed
    var team = RawTeam(
        teamName: m.teamName,
        session: m.sessionName,
        startedAt: m.startedAt,
        teamAlive: false,
        group: m.group?.trimmed.nonEmpty,
        hasTaskBoard: m.board != nil,
        workers: m.workers.map { w in
            var r = RawWorker(
                name: w.name, paneId: w.paneId, cwd: w.cwd, agentType: w.agentType, role: w.role,
                description: w.description,
                alive: inSession.contains { $0.workerName?.trimmed == w.name && $0.pane == w.paneId },
                spool: spoolCount("\(root)/incoming-spool/\(w.name)"), unread: 0, sentPending: 0
            )
            // a worker LLM writes its own status.json; a non-string value drops that field only
            let status = "\(root)/workers/\(w.name)/status.json"
            if let data = FileManager.default.contents(atPath: status),
               let s = (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) as? [String: Any] {
                r.state = s["state"] as? String
                r.reason = s["reason"] as? String
                r.stateUpdatedAt = s["updated_at"] as? String
                r.stateByHook = s["by"] as? String == "hook"
                r.stateTurnError = r.stateByHook && s["turn_error"] as? Bool == true
                if parseISO(r.stateUpdatedAt) == nil {
                    let written = (try? FileManager.default.attributesOfItem(atPath: status))?[.modificationDate] as? Date
                    r.stateWrittenAt = written.map(isoString)
                }
            }
            let mailbox = "\(root)/mailbox/\(w.name).json"
            if let data = FileManager.default.contents(atPath: mailbox) {
                do {
                    (r.unread, r.sentPending, r.oldestPendingAt) = try mailCounts(data, path: mailbox)
                } catch {
                    warn("\(m.teamName)/\(w.name) mailbox: \(error)")
                    r.mailboxError = "\(error)"
                }
            }
            return r
        }
    )
    team.teamAlive = team.workers.contains(where: \.alive)
    return team
}

private func spoolCount(_ dir: String) -> Int {
    ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".json") }.count
}

/// Inbox entries, pending questions and the earliest `sent_at` of a mailbox file.
/// Throws like my-team's readMailboxFile: bad JSON, or a schema other than 3.
func mailCounts(_ data: Data, path: String) throws -> (unread: Int, sentPending: Int, oldestPendingAt: String?) {
    let parsed: Any
    do {
        parsed = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
    } catch {
        throw MyTeamError(description: "Mailbox at \(path) is not valid JSON: \(error.localizedDescription)")
    }
    guard parsed is [Any] || parsed is [String: Any] else { return (0, 0, nil) }
    let mb = parsed as? [String: Any] ?? [:]
    guard mb["schema_version"] as? Int == 3 else {
        let v = mb["schema_version"].flatMap { $0 is NSNull ? nil : "\($0)" } ?? "missing"
        throw MyTeamError(description:
            "Mailbox at \(path) has schema_version=\(v), expected 3. " +
            "Shutdown the team (my-team shutdown) and restart to begin with a fresh schema; " +
            "automatic migration is not supported.")
    }
    let entries = { (v: Any?) -> [Any] in (v as? [String: Any]).map { Array($0.values) } ?? (v as? [Any]) ?? [] }
    let pending = entries(mb["sent_pending"])
    let sentAt = pending.compactMap { (($0 as? [String: Any])?["sent_at"] as? String).nonEmpty }
    return (entries(mb["inbox"]).count, pending.count, sentAt.sorted().first)
}

func toTeam(_ t: RawTeam, clients: [TmuxClient]) -> TeamSeed {
    let sessionName = t.session.replacing(#/:\d+$/#, with: "")
    return TeamSeed(
        name: t.teamName,
        sessionName: sessionName,
        startedAt: t.startedAt,
        attached: clients.contains { $0.session == sessionName },
        hasTaskBoard: t.hasTaskBoard,
        group: t.group,
        workers: t.workers.map { w in
            var stateFile = w.state.nonEmpty != nil || w.reason.nonEmpty != nil
                ? StateFile(state: w.state, reason: w.reason, updatedAt: w.stateUpdatedAt) : nil
            stateFile?.byHook = w.stateByHook
            stateFile?.turnError = w.stateTurnError
            stateFile?.writtenAt = w.stateWrittenAt
            return WorkerSeed(
                handle: "pane:\(sessionName):\(w.paneId)",
                workerName: w.name,
                role: w.role,
                description: w.description ?? "",
                paneId: w.paneId,
                alive: w.alive,
                // ponytail: the model only knows claude|codex; gemini/cursor etc. become claude.
                // collect overwrites agent from the matched process anyway.
                agent: w.agentType == "codex" ? .codex : .claude,
                cwd: w.cwd,
                spool: w.spool,
                inbox: w.unread,
                sentPending: w.sentPending,
                oldestPendingAt: w.oldestPendingAt,
                stateFile: stateFile
            )
        }
    )
}
