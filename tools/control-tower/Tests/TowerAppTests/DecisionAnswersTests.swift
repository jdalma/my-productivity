import AppKit
import SwiftUI
import Testing
import TowerCore
@testable import TowerApp
import TowerTestSupport

private func status() throws -> TaskBoardStatus {
    func decision(_ id: String, tasks: String, at: String) -> String {
        #"{"id":"\#(id)","task_id":null,"tasks":[\#(tasks)],"state":"open","question":"question \#(id)","asked_by":"dev","asked_at":"\#(at)","options":[{"label":"A"},{"label":"B"}]}"#
    }
    let task = #"{"id":"T1","parent_id":null,"title":"north","state":"doing","assignee":"dev","reviewer":"rv","priority":100}"#
    let decisions = [decision("D#1", tasks: #""T1""#, at: "2026-11-16T07:00:00.000Z"), decision("D#2", tasks: "", at: "2026-11-16T07:01:00.000Z")]
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return try d.decode(TaskBoardStatus.self, from: Data(
        #"{"tasks":[\#(task)],"workers":[],"open_findings":[],"recent":[],"announcements":[],"decisions":[\#(decisions.joined(separator: ","))]}"#.utf8))
}

/// my-team as the answers reach it: it says nothing until told what to say.
@MainActor private final class Recorder {
    private(set) var sent: [String] = []
    private(set) var told: [Failure] = []
    private var waiting: CheckedContinuation<DecisionAnswerOutcome, Never>?
    private(set) lazy var answers = DecisionAnswers(
        record: { [unowned self] team, d, chosen, words in
            sent.append("\(team) \(d.id) \(chosen): \(words)")
            return await withCheckedContinuation { waiting = $0 }
        },
        tell: { [unowned self] in told.append($0) })

    func says(_ outcome: DecisionAnswerOutcome) async {
        while waiting == nil { await Task.yield() }
        waiting?.resume(returning: outcome)
        waiting = nil
    }
}

@MainActor @Test func anAnswerThatFailsIsToldAndKeptToSendAgain() async throws {
    let d = try #require(openDecisions(try status()).first), my = Recorder(), answers = my.answers
    answers["example", d].choice = "B"
    answers["example", d].note = "둘 다 본다"
    let first = Task { await answers.send(team: "example", d) }
    while my.sent.isEmpty { await Task.yield() }
    #expect(answers["example", d].sending)
    await answers.send(team: "example", d)
    #expect(my.sent == ["example D#1 B: 둘 다 본다"], "one on its way is not sent twice")
    await my.says(.failed("my-team이 답을 기록하지 않았습니다"))
    await first.value
    #expect(my.told == [Failure(title: "example · D#1 답 보내기를 마치지 못함", reason: "my-team이 답을 기록하지 않았습니다")])
    #expect(answers["example", d] == DecisionDraft(choice: "B", note: "둘 다 본다", failure: "my-team이 답을 기록하지 않았습니다"))

    let again = Task { await answers.send(team: "example", d) }
    while my.sent.count < 2 { await Task.yield() }
    #expect(answers["example", d].failure == nil, "sent again: the old failure is not this one's")
    await my.says(.recorded(warning: nil))
    await again.value
    #expect(answers["example", d] == DecisionDraft() && my.told.count == 1, "recorded: nothing is left to send")
}

@MainActor @Test func anAnswerIsKeptForItsOwnDecisionAlone() throws {
    let open = openDecisions(try status()), answers = Recorder().answers
    answers["example", open[0]].note = "둘 다 본다"
    #expect(answers["example", open[1]] == DecisionDraft())
    #expect(answers["other", open[0]] == DecisionDraft(), "another team's D#1")
    var next = open[0]
    next.brief.askedAt = "2026-11-17T07:00:00.000Z"
    #expect(answers["example", next] == DecisionDraft(), "a later question under the same id")
}

@MainActor @Observable private final class Picked { var id: String? }

private struct ShownBoard: View {
    let picked: Picked
    let state: TaskBoardState
    let answers: DecisionAnswers
    let defaults: UserDefaults

    var body: some View {
        TaskBoardView(team: "example", state: state,
                      model: sidebarModel(board: Board(at: "", teams: [], loose: []), history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me"),
                      selectedTask: picked.id, family: nil,
                      pick: { picked.id = $0 }, select: { _ in }, openInBoard: { _, _ in }, reload: {})
            .environment(\.decisionAnswers, answers)
            .defaultAppStorage(defaults)
    }
}

@MainActor private final class Shown: OffscreenWindow {
    let picked = Picked()

    init(_ answers: DecisionAnswers) throws {
        let suite = "local.control-tower.test-decision-answers"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        var state = TaskBoardState()
        state.apply(.ok(try status()), at: Date())
        super.init(ShownBoard(picked: picked, state: state, answers: answers, defaults: defaults), height: 1000)
    }

    var wordsField: NSTextField? {
        func first(_ v: NSView) -> NSTextField? { (v as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? v.subviews.lazy.compactMap(first).first }
        return window.contentView.flatMap(first)
    }

    func press(_ label: String) async throws {
        func button() -> NSObject? {
            nodes.first { get($0, "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue && says($0, label) }
        }
        #expect(try await until { button() != nil }, "\(label)")
        // answers a BOOL, which `get` would take for an object
        _ = button()?.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    func type(_ text: String) async throws {
        #expect(try await until { wordsField != nil })
        #expect(window.makeFirstResponder(wordsField))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func anAnswerBeingWrittenIsThereAfterAnotherTaskWasShown() async throws {
    let my = Recorder(), shown = try Shown(my.answers)
    defer { shown.close() }
    let d = try #require(openDecisions(try status()).first)
    shown.picked.id = "D#1"
    try await shown.press("기타")
    try await shown.type("둘 다 본다")
    #expect(try await shown.until { shown.shows("고른 것: 기타") })

    shown.picked.id = "T1"
    #expect(try await shown.until { shown.wordsField == nil })
    shown.picked.id = "D#2"
    #expect(try await shown.until { shown.wordsField?.stringValue == "" && !shown.shows("고른 것") }, "another decision's form is empty")

    shown.picked.id = "T1"
    let sending = Task { await my.answers.send(team: "example", d) }
    await my.says(.failed("작업판이 답하지 않았습니다"))
    await sending.value
    shown.picked.id = "D#1"
    #expect(try await shown.until { shown.wordsField?.stringValue == "둘 다 본다" && shown.shows("고른 것: 기타") })
    #expect(try await shown.until { shown.shows("작업판이 답하지 않았습니다") }, "why it did not go is still beside 보내기")
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aTasksOpenDecisionHasAButtonToAnswerIt() async throws {
    let shown = try Shown(Recorder().answers)
    defer { shown.close() }
    shown.picked.id = "T1"
    try await shown.press("답하기")
    #expect(shown.picked.id == "D#1")
}
