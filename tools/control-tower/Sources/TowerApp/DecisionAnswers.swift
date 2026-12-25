import Observation
import TowerCore

/// The user's answer to an open decision, before my-team has recorded it.
struct DecisionDraft: Equatable {
    /// The option picked, or 기타.
    var choice: String?
    var note = ""
    var sending = false
    var failure: String?
}

/// The answers of every task board window. They live here and not in a view, so one being written or sent goes on
/// while its decision is off the screen; the app keeps none past its end.
@MainActor @Observable
final class DecisionAnswers {
    /// With the time asked: a team started afresh, or a board that numbers no waits, uses an id again.
    private struct Key: Hashable {
        var team: String
        var id: String
        var askedAt: String?
    }

    private var drafts: [Key: DecisionDraft] = [:]
    private let record: (_ team: String, BoardDecision, _ chosen: String, _ answer: String) async -> DecisionAnswerOutcome
    private let tell: (Failure) -> Void

    /// `tell` shows a failure wherever the user is by then.
    init(record: @escaping (_ team: String, BoardDecision, _ chosen: String, _ answer: String) async -> DecisionAnswerOutcome,
         tell: @escaping (Failure) -> Void) {
        self.record = record
        self.tell = tell
    }

    subscript(team: String, d: BoardDecision) -> DecisionDraft {
        get { drafts[Key(team: team, id: d.id, askedAt: d.brief.askedAt)] ?? DecisionDraft() }
        set { drafts[Key(team: team, id: d.id, askedAt: d.brief.askedAt)] = newValue }
    }

    func send(team: String, _ d: BoardDecision) async {
        let draft = self[team, d]
        guard !draft.sending, let choice = draft.choice else { return }
        self[team, d].sending = true
        self[team, d].failure = nil
        switch await record(team, d, choice, decisionAnswerWords(chosen: choice, note: draft.note)) {
        case .recorded:
            self[team, d] = DecisionDraft()
        case .failed(let why):
            self[team, d].sending = false
            self[team, d].failure = why
            tell(Failure(title: "\(team) · \(d.id) 답 보내기를 마치지 못함", reason: why))
        }
    }
}
