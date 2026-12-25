import Foundation

/// A decision asked of the user, as `board-status` lists it in `decisions` (T146 data contract, T147): one of
/// board-ask (`D#1`) or a task's wait (`T5:1`). Every field but the id may be missing; the app shows what there is.
public struct BoardDecision: Decodable, Hashable, Sendable {
    public var id: String
    /// The task it waits on (a wait), or nil (board-ask).
    public var taskId: String?
    /// The tasks it serves; a wait's is its own task.
    public var tasks: [String]
    public var open: Bool
    /// question, context, options, recommendation, impact, refs, asked_by and asked_at, read as a task's waiting brief.
    public var brief: TaskWaiting
    /// The option's label the user chose, `기타`, or `철회` for a decision closed without an answer.
    public var chosen: String?
    public var answer: String?
    public var answeredBy: String?
    public var answeredAt: String?
    /// The last board-decision-edit; nil when never edited or from a my-team without the field.
    public var editedAt: String?

    enum CodingKeys: String, CodingKey { case id, taskId, tasks, state, chosen, answer, answeredBy, answeredAt, editedAt }

    /// Never throws: a decision with a field of the wrong type keeps the rest, so one bad entry does not fail the
    /// whole board's read (R4 L2).
    public init(from decoder: any Decoder) throws {
        let c = try? decoder.container(keyedBy: CodingKeys.self)
        id = (try? c?.decodeIfPresent(String.self, forKey: .id)) ?? "?"
        taskId = try? c?.decodeIfPresent(String.self, forKey: .taskId)
        tasks = (try? c?.decodeIfPresent([String].self, forKey: .tasks)) ?? []
        // only "open" waits: an unknown state is not counted as the user's turn (R4 L3)
        open = (try? c?.decodeIfPresent(String.self, forKey: .state)) == "open"
        brief = (try? TaskWaiting(from: decoder)) ?? TaskWaiting()
        chosen = try? c?.decodeIfPresent(String.self, forKey: .chosen)
        answer = try? c?.decodeIfPresent(String.self, forKey: .answer)
        answeredBy = try? c?.decodeIfPresent(String.self, forKey: .answeredBy)
        answeredAt = try? c?.decodeIfPresent(String.self, forKey: .answeredAt)
        editedAt = try? c?.decodeIfPresent(String.self, forKey: .editedAt)
    }

    /// A waiting task's question, for a board before T146 that lists no decisions.
    public init(waiting t: TaskBoardTask, brief: TaskWaiting) {
        id = "\(t.id):?"
        taskId = t.id
        tasks = [t.id]
        open = true
        self.brief = brief
    }

    /// Every task it is tied to: the one it waits on, then the ones it serves.
    public var related: [String] {
        var seen = Set<String>()
        return ([taskId].compactMap { $0 } + tasks).filter { seen.insert($0).inserted }
    }
}

/// A list pick that names a decision rather than a task: decision ids carry `#` (D#1) or `:` (T5:1), which a task id
/// never does (my-team TASK_ID).
public func isDecisionId(_ id: String) -> Bool { id.contains("#") || id.contains(":") }

/// The board's decisions: its own list, or from its waiting tasks when it is from a my-team before T146, with or
/// without a brief (R4 S1). Decisions without an id are told apart by their place (R4 L3).
public func boardDecisions(_ s: TaskBoardStatus) -> [BoardDecision] {
    guard let listed = s.decisions else {
        return s.tasks.filter { $0.state == "waiting" }.map { BoardDecision(waiting: $0, brief: $0.waiting ?? TaskWaiting()) }
    }
    return listed.enumerated().map { i, d in
        var d = d
        if d.id == "?" { d.id = "?\(i + 1)" }
        return d
    }
}

/// The decisions waiting for the user, in the order asked.
public func openDecisions(_ s: TaskBoardStatus) -> [BoardDecision] {
    boardDecisions(s).filter(\.open).sorted { ($0.brief.askedAt ?? "", $0.id) < ($1.brief.askedAt ?? "", $1.id) }
}

/// The workers the user owes an answer: each one who asked a decision still open, and the assignee of each task
/// stopped for one.
public func workersAwaitingUser(_ s: TaskBoardStatus) -> Set<String> {
    let assignees = Dictionary(s.tasks.map { ($0.id, $0.assignee) }, uniquingKeysWith: { a, _ in a })
    return Set(openDecisions(s).flatMap { d in [d.brief.askedBy, d.taskId.flatMap { assignees[$0] ?? nil }] }.compactMap { $0 })
}

/// The decisions answered or withdrawn, the latest first.
public func pastDecisions(_ s: TaskBoardStatus) -> [BoardDecision] {
    boardDecisions(s).filter { !$0.open }.sorted { ($0.answeredAt ?? "", $0.id) > ($1.answeredAt ?? "", $1.id) }
}

/// The decisions tied to task `id`, open first in the order asked, then the answered, the latest first.
public func decisions(of id: String, in s: TaskBoardStatus) -> [BoardDecision] {
    let mine = { (d: BoardDecision) in d.related.contains(id) }
    return openDecisions(s).filter(mine) + pastDecisions(s).filter(mine)
}

/// The decisions read in this run of the app, to tell a new one from one seen before (T147, T148).
public struct SeenDecisions: Sendable {
    /// The teams read at least once; a team's first read only fills what was seen (R4a L2).
    private var teams: Set<String> = []
    /// Decisions of board-ask, by team and id.
    private var ids: Set<String> = []
    /// Waits by team, task and question: when each was asked, in ms since 1970.
    private var waits: [String: [Double]] = [:]

    /// How far apart two askings of one wait can be stamped: my-team before T148 stamped the brief and the log with two
    /// clock reads, and a board's id for a wait changes with the version (`T1:?` to `T1:1`, R4 L4, R4a L1).
    public static let sameWait: Double = 2_000

    public init() {}

    /// The open decisions of `team`'s read that were not seen before; every decision read is seen from now on. A
    /// team's first read tells nothing, whether it is read at launch or first read later (R4a L2); a team read
    /// before and started again tells what was asked meanwhile (R4 L1).
    public mutating func news(_ s: TaskBoardStatus, team: String) -> [BoardDecision] {
        let first = teams.insert(team).inserted
        return boardDecisions(s).filter { d in insert(d, team: team) && !first && d.open }
    }

    /// Adds `d`; true when it was not seen before.
    private mutating func insert(_ d: BoardDecision, team: String) -> Bool {
        guard let task = d.taskId else { return ids.insert("\(team)\u{0}\(d.id)").inserted }
        let key = "\(team)\u{0}\(task)\u{0}\(d.brief.question)"
        let at = parseISO(d.brief.askedAt) ?? 0
        if waits[key, default: []].contains(where: { abs($0 - at) <= Self.sameWait }) { return false }
        waits[key, default: []].append(at)
        return true
    }
}

// The user's own answer (T174): my-team's board-answer as `user` (T173), which my-team refuses from a worker's process.

/// `board-answer` of `decision` as the user: a board-ask by its `D#N`, a wait by its question's id (`T5:2`), so that an
/// answer sent late is not recorded on the task's next question. A wait listed without a number goes by its task's id.
public func decisionAnswerArgv(team: String, decision: BoardDecision, chosen: String, answer: String,
                               myTeam: String = myTeamBin) -> [String] {
    let id = decision.id.contains(/:\d+$/) ? decision.id : decision.taskId ?? decision.id
    let input = ["team_name": team, "by": "user", "id": id, "chosen": chosen, "answer": answer]
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let json = asciiJSON(String(decoding: (try? encoder.encode(input)) ?? Data(), as: UTF8.self))
    return [myTeam, "api", "board-answer", "--input", json, "--json"]
}

public enum DecisionAnswerOutcome: Equatable, Sendable {
    /// Recorded; `warning` when a notice did not reach a pane, which my-team still counts a success.
    case recorded(warning: String?)
    case failed(String)
}

/// What board-answer's answer says; a my-team that knows no `user`, or takes no question number, is said so.
func decisionAnswerOutcome(_ r: CommandResult?) -> DecisionAnswerOutcome {
    struct Answer: Decodable { var ok: Bool; var code: String?; var message: String?; var warning: String? }
    guard let r else { return .failed("my-team을 실행하지 못했습니다") }
    guard let a = try? JSONDecoder().decode(Answer.self, from: Data(r.stdout.utf8)) else {
        // stopped by its timeout, maybe while it told the panes: the record may be there (R161 L1)
        if r.status == SIGTERM {
            return .failed("my-team이 \(Int(decisionAnswerTimeout))초 안에 끝나지 않았습니다. 답이 기록됐을 수 있으니 작업판을 다시 읽어 확인하세요.")
        }
        let said = (r.stdout + r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed("my-team이 \(r.status)로 끝났습니다" + (said.isEmpty ? "" : ": \(said)"))
    }
    if a.ok { return .recorded(warning: a.warning) }
    // board-answer gives this code only when the decision is closed or its task no longer waits
    if a.code == "invalid-transition" {
        return .failed("이미 답이 기록됐거나 철회한 결정입니다. 이번에 보낸 답은 기록되지 않았습니다.")
    }
    // a my-team that takes no question number looks for a task named `T5:2`
    if a.message?.contains("'user' is not in team") == true || a.message?.contains(/^no task .+:\d+$/) == true {
        return .failed("설치된 my-team이 앱에서 보낸 답을 받지 않습니다. my-team을 새로 설치하거나, 답을 pm에게 알려 주세요.")
    }
    if let said = a.message, said.hasPrefix("chosen must be one of") {
        return .failed("고른 선택지가 작업판의 선택지와 다릅니다. 결정이 그사이 고쳐졌을 수 있습니다. 작업판을 다시 읽고(⌘R) 선택지를 다시 골라 보내세요. (my-team: \(said))")
    }
    return .failed(a.message ?? a.code ?? "my-team이 답을 기록하지 않았습니다")
}

/// Records the user's answer to `decision` on `team`'s board, without the variables of a worker's pane.
public func answerDecision(team: String, decision: BoardDecision, chosen: String, answer: String) -> DecisionAnswerOutcome {
    let argv = decisionAnswerArgv(team: team, decision: decision, chosen: chosen, answer: answer)
    return decisionAnswerOutcome(try? liveTaskBoardRunner(argv, decisionAnswerTimeout, Set(taskBoardUnset)))
}

/// board-answer records, then types a notice into each pane it tells, which a busy pane can take seconds over.
let decisionAnswerTimeout: TimeInterval = 30
