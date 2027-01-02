import Foundation

// A bot is a folder, `~/.control-tower/bots/<id>`: its instructions, its plan and script, and what its runs left. The
// bot in the terminal writes only `draft/`; the app moves a draft into place when the user approves it, and keeps the
// hashes of what was approved where the bot has no business, so a file changed any other way is never run.

public struct BotContent: Equatable, Sendable {
    public struct Planned: Sendable {
        /// `plan.json` as written, and as read.
        public internal(set) var text: String
        public internal(set) var plan: BotPlan
        /// There exactly when the plan has a `scriptTimeout`.
        public internal(set) var script: String?
    }

    public internal(set) var instructions: String
    /// nil for a bot that only talks.
    public internal(set) var planned: Planned?

    /// By the files' bytes, as they are hashed and run: `String` takes `;` and U+037E for the same text, and bash does not.
    public static func == (a: BotContent, b: BotContent) -> Bool { a.files == b.files }
    private var files: [Data?] { [instructions, planned?.text, planned?.script].map { $0.map { Data($0.utf8) } } }
}

public struct BotState: Codable, Equatable, Sendable {
    public var name: String
    public var paused = false
    /// The id of the last conversation in the bot's terminal.
    public var conversation: String?
    /// The hash of the `bot.md` that conversation was last told of; nil when it is to read the rules first.
    public var told: String?
    /// What `told` goes back to when `claude` ends in an error: it may not have read what it was told.
    public var toldBefore: String?
    public var seenReport: String?
    /// Scheduled runs that failed in a row; one the user asked for does not count.
    public var failures = 0
    /// The schedule's times up to here are run for or passed over.
    public var handledUntil: Date?

    public init(name: String, paused: Bool = false, conversation: String? = nil, failures: Int = 0, handledUntil: Date? = nil) {
        self.name = name
        self.paused = paused
        self.conversation = conversation
        self.failures = failures
        self.handledUntil = handledUntil
    }
}

public let botFailureLimit = 5

public struct BotRun: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case report, nothing
        /// Within `quietMinutes` of the last report, so `claude` was not asked.
        case quiet
        /// The bot's run before it had not ended.
        case skipped
        /// Claude's usage limit.
        case limited
        case failed
    }

    public var at: Date
    public var outcome: Outcome
    public var seconds: Double
    public var tokens: Int
    /// The report's file name in `reports/`.
    public var report: String?
    public var reason: String?
    /// The user asked for it, not the schedule.
    public var asked: Bool

    public init(at: Date, outcome: Outcome, seconds: Double = 0, tokens: Int = 0, report: String? = nil, reason: String? = nil, asked: Bool = false) {
        self.at = at
        self.outcome = outcome
        self.seconds = seconds
        self.tokens = tokens
        self.report = report
        self.reason = reason
        self.asked = asked
    }
}

/// What the user is told of a run without looking.
public enum BotNotice: Equatable, Sendable {
    /// The report's file name.
    case report(String)
    case failed(String)
    /// The last of `botFailureLimit` failures: the schedule is paused.
    case stopped(String)
}

extension BotState {
    public mutating func take(_ run: BotRun, notify: Bool) -> BotNotice? {
        switch run.outcome {
        case .report:
            if !run.asked { failures = 0 }
            return notify ? run.report.map(BotNotice.report) : nil
        case .nothing, .quiet:
            if !run.asked { failures = 0 }
            return nil
        case .skipped, .limited:
            return nil
        case .failed:
            if run.asked { return nil }
            failures += 1
            if failures == botFailureLimit { paused = true }
            let reason = run.reason ?? ""
            return failures == botFailureLimit ? .stopped(reason) : failures == 1 ? .failed(reason) : nil
        }
    }
}

let botRunsKept = 1000
let botReportsKept = 100

public struct BotStore: Sendable {
    public let root: String
    public let approvals: String

    public init(home: String = homeDirectory()) {
        root = home + "/.control-tower/bots"
        approvals = home + "/Library/Application Support/ControlTower/bots"
    }

    public func folder(_ id: String) -> String { "\(root)/\(id)" }

    /// What no script may write in: it could approve itself, or lead what the app writes in a bot's folder elsewhere by a link.
    public var closed: [String] { [approvals, root] }

    public func ids() -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: .skipsHiddenFiles)) ?? []
        return urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }.map(\.lastPathComponent).sorted()
    }

    /// The instructions need no approval: `request` and `when` are the user's own. `when` starts no run: the bot drafts its
    /// plan by it.
    public func create(name: String, request: String, when: BotTrigger? = nil, at now: Date = Date()) throws -> String {
        let name = try botName(name)
        guard !request.trimmed.isEmpty else { throw BotProblem("무엇을 할지 적어야 합니다.") }
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let base = botID(name)
        var id = base, n = 1
        while true {
            do {
                try FileManager.default.createDirectory(atPath: folder(id), withIntermediateDirectories: false)
                break
            } catch CocoaError.fileWriteFileExists {
                n += 1
                id = "\(base)-\(n)"
            }
        }
        try FileManager.default.createDirectory(atPath: "\(folder(id))/draft", withIntermediateDirectories: true)
        try save(BotState(name: name, handledUntil: now), for: id)
        let chosen = when.map { "\n\n\(botWhenLabel) \($0.words)\n" } ?? ""
        try install(BotContent(instructions: request + chosen), for: id, at: now)
        return id
    }

    // MARK: state

    /// A state that cannot be read is a paused one: nothing runs that the user may have stopped.
    public func state(_ id: String) -> BotState {
        FileManager.default.contents(atPath: "\(folder(id))/state.json").flatMap { try? decoder.decode(BotState.self, from: $0) }
            ?? BotState(name: id, paused: true)
    }

    public func save(_ state: BotState, for id: String) throws {
        try encoder.encode(state).write(to: URL(fileURLWithPath: "\(folder(id))/state.json"), options: .atomic)
    }

    public func rename(_ id: String, to name: String) throws {
        let name = try botName(name)
        var state = state(id)
        state.name = name
        try save(state, for: id)
    }

    /// The approval goes first: a folder taken back from the trash, or never brought there, runs nothing until it is
    /// approved again.
    public func delete(_ id: String, trash: (URL) throws -> Void) throws {
        let approval = approvalPath(id)
        if FileManager.default.fileExists(atPath: approval) { try FileManager.default.removeItem(atPath: approval) }
        try trash(URL(fileURLWithPath: folder(id)))
    }

    // MARK: approval

    private struct Approval: Codable {
        var instructions: String
        var plan: String?
        var script: String?
        var at: Date
    }

    private func approvalPath(_ id: String) -> String { "\(approvals)/\(id).json" }

    /// What was approved, read once and checked against its hashes; nil when the bot needs an approval. A run works from
    /// this value, not from the files, which can change while it runs.
    public func approved(_ id: String) -> BotContent? {
        let dir = folder(id), read = FileManager.default.contents(atPath:)
        guard let record = read(approvalPath(id)).flatMap({ try? decoder.decode(Approval.self, from: $0) }),
              let instructions = read("\(dir)/bot.md") else { return nil }
        let plan = read("\(dir)/plan.json"), script = read("\(dir)/scripts/collect.sh")
        guard sha256(instructions) == record.instructions, plan.map(sha256) == record.plan, script.map(sha256) == record.script
        else { return nil }
        return try? content(instructions, plan, script)
    }

    /// What an approval would put in place: each file's draft, or the one there now.
    public func proposal(_ id: String) throws(BotProblem) -> BotContent {
        let dir = folder(id), read = FileManager.default.contents(atPath:)
        guard let instructions = read("\(dir)/draft/bot.md") ?? read("\(dir)/bot.md") else { throw BotProblem("bot.md가 없습니다.") }
        let plan = read("\(dir)/draft/plan.json") ?? read("\(dir)/plan.json")
        let draft = read("\(dir)/draft/collect.sh")
        let plansScript = try plan.map { data throws(BotProblem) in try botPlan(data).scriptTimeout != nil } ?? false
        let proposed = try content(instructions, plan, draft ?? (plansScript ? read("\(dir)/scripts/collect.sh") : nil))
        if let plan = proposed.planned?.plan {
            _ = try botFolders(plan.readFolders)
            _ = try botFolders(plan.writeFolders, closed: closed)
        }
        return proposed
    }

    private func content(_ instructions: Data, _ plan: Data?, _ script: Data?) throws(BotProblem) -> BotContent {
        func text(_ data: Data, _ name: String) throws(BotProblem) -> String {
            // the same bytes back, or the user would approve something other than what is hashed and run
            guard let text = String(data: data, encoding: .utf8), Data(text.utf8) == data else { throw BotProblem("\(name)이 UTF-8 글이 아닙니다.") }
            return text
        }
        let words = try text(instructions, "bot.md")
        guard !words.trimmed.isEmpty else { throw BotProblem("bot.md가 비어 있습니다.") }
        guard let plan else {
            guard script == nil else { throw BotProblem("collect.sh가 있는데 plan.json이 없습니다.") }
            return BotContent(instructions: words)
        }
        let read = try botPlan(plan)
        let lines = try script.map { data throws(BotProblem) in try text(data, "collect.sh") }
        switch (read.scriptTimeout, lines) {
        case (nil, .some): throw BotProblem("collect.sh가 있는데 plan.json의 script가 비어 있습니다. script에 제한 시간(초)을 적어야 합니다.")
        case (.some, nil): throw BotProblem("plan.json에 script가 있는데 collect.sh가 없습니다.")
        case (.some, .some(let lines)) where lines.trimmed.isEmpty: throw BotProblem("collect.sh가 비어 있습니다.")
        case (.some, .some(let lines)) where lines.hasPrefix("#!") && lines.prefixMatch(of: /#![^\n]*\b(?:bash|sh)\b/) == nil:
            throw BotProblem("collect.sh는 항상 bash로 실행됩니다. 첫 줄이 다른 프로그램을 적고 있습니다.")
        default: break
        }
        return BotContent(instructions: words, planned: .init(text: try text(plan, "plan.json"), plan: read, script: lines))
    }

    /// Puts `shown`, what the user saw and approved, in place, whatever the draft holds by now, and starts the schedule
    /// from `now`. A pause the user made stays; one that failures made ends.
    public func approve(_ shown: BotContent, for id: String, at now: Date = Date()) throws {
        try install(shown, for: id, at: now)
        for (name, text) in [("bot.md", shown.instructions), ("plan.json", shown.planned?.text), ("collect.sh", shown.planned?.script)] {
            let draft = "\(folder(id))/draft/\(name)"
            // a draft that is another by now waits for an approval of its own
            if let text, FileManager.default.contents(atPath: draft) == Data(text.utf8) { try FileManager.default.removeItem(atPath: draft) }
        }
        var state = state(id)
        if state.failures >= botFailureLimit { state.paused = false }
        state.failures = 0
        state.handledUntil = now
        try save(state, for: id)
    }

    /// The files, then their hashes: stopped in between, the bot needs an approval again.
    private func install(_ content: BotContent, for id: String, at now: Date) throws {
        let dir = folder(id)
        func put(_ text: String?, _ path: String) throws {
            let url = URL(fileURLWithPath: "\(dir)/\(path)")
            if let text {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url, options: .atomic)
            } else if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        try put(content.instructions, "bot.md")
        try put(content.planned?.text, "plan.json")
        try put(content.planned?.script, "scripts/collect.sh")
        let hash = { (text: String) in sha256(Data(text.utf8)) }
        let record = Approval(instructions: hash(content.instructions), plan: content.planned.map { hash($0.text) },
                              script: content.planned?.script.map(hash), at: now)
        try FileManager.default.createDirectory(atPath: approvals, withIntermediateDirectories: true)
        try encoder.encode(record).write(to: URL(fileURLWithPath: approvalPath(id)), options: .atomic)
    }

    // MARK: what runs left

    /// Oldest first.
    public func runs(_ id: String) -> [BotRun] {
        runLines(id).compactMap { try? decoder.decode(BotRun.self, from: Data($0.utf8)) }
    }

    private func runLines(_ id: String) -> [Substring] {
        ((try? String(contentsOfFile: "\(folder(id))/runs.jsonl", encoding: .utf8)) ?? "").split(separator: "\n")
    }

    public func add(_ run: BotRun, to id: String) throws {
        let line = String(decoding: try encoder.encode(run), as: UTF8.self)
        var lines = runLines(id) + [line[...]]
        let dropped = lines.count - botRunsKept
        if dropped > 0 {
            // `quietMinutes` counts from the last report, however many runs came since
            let last = lines.lastIndex { (try? decoder.decode(BotRun.self, from: Data($0.utf8)))?.outcome == .report }
            lines = (last.map { $0 < dropped ? [lines[$0]] : [] } ?? []) + lines.dropFirst(dropped)
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: "\(folder(id))/runs.jsonl"), options: .atomic)
    }

    /// The reports' file names, newest first.
    public func reports(_ id: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: "\(folder(id))/reports")) ?? [])
            .filter { $0.wholeMatch(of: /\d{4}-\d{2}-\d{2}-\d{6}\.md/) != nil }.sorted(by: >)
    }

    public func hasNewReport(_ id: String) -> Bool { reports(id).first.map { $0 > state(id).seenReport ?? "" } ?? false }

    public func sawReports(_ id: String) throws {
        guard hasNewReport(id) else { return }
        var state = state(id)
        state.seenReport = reports(id).first
        try save(state, for: id)
    }

    public func report(_ name: String, of id: String) -> String? {
        try? String(contentsOfFile: "\(folder(id))/reports/\(name)", encoding: .utf8)
    }

    public func addReport(_ text: String, to id: String, at now: Date) throws -> String {
        let dir = "\(folder(id))/reports"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        // by local time a report written after a flight west would be older than those before it
        format.timeZone = .gmt
        format.dateFormat = "yyyy-MM-dd-HHmmss"
        var at = now
        while FileManager.default.fileExists(atPath: "\(dir)/\(format.string(from: at)).md") { at += 1 }
        let name = format.string(from: at) + ".md"
        try Data(text.utf8).write(to: URL(fileURLWithPath: "\(dir)/\(name)"), options: .atomic)
        for old in reports(id).dropFirst(botReportsKept) { try FileManager.default.removeItem(atPath: "\(dir)/\(old)") }
        return name
    }
}

private var encoder: JSONEncoder {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return e
}

private var decoder: JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
}

private func botName(_ typed: String) throws(BotProblem) -> String {
    guard !typed.trimmed.isEmpty else { throw BotProblem("이름을 적어야 합니다.") }
    return typed.trimmed
}

/// `name` as one path component: letters, digits and `-`.
func botID(_ name: String) -> String {
    let kept = name.precomposedStringWithCanonicalMapping.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
    let id = String(String(kept).split(separator: " ").joined(separator: "-").prefix(40))
    return id.isEmpty ? "bot" : id
}
