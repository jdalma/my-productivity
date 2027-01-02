import Foundation

struct ClaudeRecord: Decodable, Hashable {
    var pid: Int
    var sessionId: String?
    var cwd: String
    var startedAt: String?
    var procStart: String?
    var status: Status
    var since: String?
    var name: String?
    var entrypoint: String?
    var tmux: TmuxRef?
    var transcript: String?
    // the rest is not in the fixtures' JSON form
    var dialog: OpenDialog? = nil
    var dialogOpen = false
    var backgroundCommand = false
    var promptedAt: String? = nil
    /// Set on a background job's own record.
    var jobId: String? = nil
    /// Set on a pane's record once its session moved to the background: the job that goes on with it.
    var parkedJobId: String? = nil
    /// `Session.leftTranscript`.
    var leftTranscript: String? = nil

    enum CodingKeys: String, CodingKey {
        case pid, sessionId, cwd, startedAt, procStart, status, since, name, entrypoint, tmux, transcript
    }
}

/// The raw `~/.claude/sessions/<pid>.json`; times are epoch milliseconds.
struct SessionJson: Decodable {
    var pid: Int
    var sessionId: String?
    var cwd: String
    var startedAt: Double?
    var procStart: String?
    var status: String?
    var statusUpdatedAt: Double?
    var updatedAt: Double?
    var name: String?
    var entrypoint: String?
    var tmux: String?
    var waitingFor: String?
    var promptedAt: Double?
    var jobId: String?
    var parkedJobId: String?
    /// A background process started ahead of need. Its file loses the mark once it takes a conversation.
    var spare: Bool?
}

extension SessionJson {
    enum CodingKeys: String, CodingKey {
        case pid, sessionId, cwd, startedAt, procStart, status, statusUpdatedAt, updatedAt, name, entrypoint, tmux
        case waitingFor, promptedAt, jobId, parkedJobId, spare
    }

    /// pid and cwd are required; any other field of an unexpected type reads as absent.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int.self, forKey: .pid)
        cwd = try c.decode(String.self, forKey: .cwd)
        sessionId = try? c.decodeIfPresent(String.self, forKey: .sessionId)
        startedAt = try? c.decodeIfPresent(Double.self, forKey: .startedAt)
        procStart = try? c.decodeIfPresent(String.self, forKey: .procStart)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        statusUpdatedAt = try? c.decodeIfPresent(Double.self, forKey: .statusUpdatedAt)
        updatedAt = try? c.decodeIfPresent(Double.self, forKey: .updatedAt)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        entrypoint = try? c.decodeIfPresent(String.self, forKey: .entrypoint)
        tmux = try? c.decodeIfPresent(String.self, forKey: .tmux)
        waitingFor = try? c.decodeIfPresent(String.self, forKey: .waitingFor)
        promptedAt = try? c.decodeIfPresent(Double.self, forKey: .promptedAt)
        jobId = try? c.decodeIfPresent(String.self, forKey: .jobId)
        parkedJobId = try? c.decodeIfPresent(String.self, forKey: .parkedJobId)
        spare = try? c.decodeIfPresent(Bool.self, forKey: .spare)
    }
}

/// `$HOME` first, the user database otherwise.
public func homeDirectory(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String {
    env["HOME"].nonEmpty ?? NSHomeDirectory()
}

let homeDir = homeDirectory()
let claudeProjectsDir = "\(homeDir)/.claude/projects"

/// JS `cwd.replace(/[^A-Za-z0-9]/g, '-')`, which works on UTF-16 units: an astral char becomes two dashes.
func transcriptDirName(_ cwd: String) -> String {
    String(decoding: cwd.utf16.map { u in
        (0x30...0x39).contains(u) || (0x41...0x5A).contains(u) || (0x61...0x7A).contains(u) ? u : 0x2D
    }, as: UTF16.self)
}

func isAlive(_ pid: Int) -> Bool {
    kill(pid_t(pid), 0) == 0 || errno == EPERM
}

func findTranscript(projectsDir: String, cwd: String, sessionId: String,
                    exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String? {
    let file = "\(sessionId).jsonl"
    let primary = "\(projectsDir)/\(transcriptDirName(cwd))/\(file)"
    if exists(primary) { return primary }
    guard let dirs = try? FileManager.default.contentsOfDirectory(atPath: projectsDir) else { return nil }
    return dirs.map { "\(projectsDir)/\($0)/\(file)" }.first(where: exists)
}

private func iso(_ ms: Double?) -> String? {
    guard let ms, ms.isFinite else { return nil }
    return isoString(ms: Int64(ms))
}

/// `procStart` is UTC in ctime form, e.g. `Thu Oct 29 10:35:09 2026`.
private func procStartISO(_ s: String) -> String? {
    guard let m = s.wholeMatch(of: #/\w{3} (\w{3}) +(\d{1,2}) (\d\d):(\d\d):(\d\d) (\d{4})/#) else { return nil }
    return ctimeISO(month: m.1, day: m.2, hour: m.3, minute: m.4, second: m.5, year: m.6, zone: TimeZone(identifier: "UTC")!)
}

/// `waitingFor`, there while `status` is `waiting`. nil leaves the dialog to its screen: `dialog open` does not say
/// which one it is, and the folder trust dialog may be it.
private func openDialog(_ waitingFor: String?) -> OpenDialog? {
    switch waitingFor {
    case nil, "dialog open": nil
    case "permission prompt", "worker request", "sandbox request": .permission
    default: .question
    }
}

/// One sessions file → record, or nil when its process is gone or is a spare, which has no conversation.
func fromSessionJson(
    _ json: SessionJson,
    isAlive alive: (Int) -> Bool = isAlive,
    transcriptExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
    projectsDir: String = claudeProjectsDir
) -> ClaudeRecord? {
    guard json.spare != true, alive(json.pid) else { return nil }
    return ClaudeRecord(
        pid: json.pid,
        sessionId: json.sessionId,
        cwd: json.cwd,
        startedAt: iso(json.startedAt),
        procStart: json.procStart.flatMap(procStartISO),
        status: json.status == "busy" ? .busy : .wait,
        since: iso(json.statusUpdatedAt ?? json.updatedAt),
        name: json.name,
        entrypoint: json.entrypoint,
        tmux: parseTmuxTarget(json.tmux),
        transcript: json.sessionId.flatMap {
            findTranscript(projectsDir: projectsDir, cwd: json.cwd, sessionId: $0, exists: transcriptExists)
        },
        dialog: openDialog(json.waitingFor),
        dialogOpen: json.status == "waiting",
        backgroundCommand: json.status == "shell",
        promptedAt: iso(json.promptedAt),
        jobId: json.jobId,
        parkedJobId: json.parkedJobId
    )
}

/// A session moved to the background leaves two records: its pane's, which stays as it was at the move, and its job's,
/// where the conversation goes on. They become one, in the pane's place with the job's state and conversation.
func foldParked(_ records: [ClaudeRecord]) -> [ClaudeRecord] {
    let parkedOn = Set(records.compactMap(\.parkedJobId))
    let jobs = Dictionary(records.compactMap { r in r.jobId.map { ($0, r) } },
                          uniquingKeysWith: { a, b in (b.since ?? "") > (a.since ?? "") ? b : a })
    return records.compactMap { r in
        if let id = r.jobId, parkedOn.contains(id) { return nil }
        guard let id = r.parkedJobId else { return r }
        var r = r
        if let job = jobs[id] {
            r.leftTranscript = r.transcript
            (r.sessionId, r.transcript, r.promptedAt) = (job.sessionId, job.transcript, job.promptedAt)
            (r.status, r.since, r.dialog, r.dialogOpen, r.backgroundCommand) = (job.status, job.since, job.dialog, job.dialogOpen, job.backgroundCommand)
        } else {
            // the job is starting, or was removed: what the pane's record says it was doing is over
            (r.dialog, r.dialogOpen, r.backgroundCommand) = (nil, false, false)
            if r.status == .busy { r.status = .unknown }
        }
        return r
    }
}

/// The end of a job in `~/.claude/jobs/<id>/state.json`, which stays once its process is gone.
private struct JobState: Decodable {
    var state: String
    var sessionId: String
    var cwd: String
    var lastTerminalAt: String?
}

/// The record of a job whose process is gone, as at its end; nil while it starts or works. It has its pane's process,
/// so that it goes when the pane's record does.
private func endedJob(_ id: String, of pane: ClaudeRecord, jobsDir: String, projectsDir: String) -> ClaudeRecord? {
    guard let data = FileManager.default.contents(atPath: "\(jobsDir)/\(id)/state.json"),
          let job = try? JSONDecoder().decode(JobState.self, from: data), ["done", "stopped", "failed"].contains(job.state) else { return nil }
    var r = ClaudeRecord(pid: pane.pid, sessionId: job.sessionId, cwd: job.cwd, procStart: pane.procStart, status: .wait,
                         since: job.lastTerminalAt)
    r.transcript = findTranscript(projectsDir: projectsDir, cwd: job.cwd, sessionId: job.sessionId, exists: FileManager.default.fileExists)
    r.jobId = id
    return r
}

func loadClaudeSessions(dir: String = "\(homeDir)/.claude/sessions", projectsDir: String = claudeProjectsDir,
                        jobsDir: String = "\(homeDir)/.claude/jobs") -> [ClaudeRecord] {
    guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
    // name order: it decides loose order and which of two processes claims a worker pane
    let records = files.filter { $0.hasSuffix(".json") }.sorted().compactMap { f -> ClaudeRecord? in
        // unparsable or unexpected shape (e.g. no cwd): skip this file only
        guard let data = FileManager.default.contents(atPath: "\(dir)/\(f)"),
              let json = try? JSONDecoder().decode(SessionJson.self, from: data) else { return nil }
        return fromSessionJson(json, projectsDir: projectsDir)
    }
    let running = Set(records.compactMap(\.jobId))
    return records + records.compactMap { r in
        r.parkedJobId.flatMap { running.contains($0) ? nil : endedJob($0, of: r, jobsDir: jobsDir, projectsDir: projectsDir) }
    }
}
