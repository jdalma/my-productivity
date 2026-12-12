import SwiftUI
import TowerCore

// The board's decisions in the task board window (T147): one row each in 사용자 결정 필요 and 지난 결정, a detail
// when one is picked, and the decisions of a task in its detail.

/// `T1 결정 목록 화면`, every task a decision is tied to; `작업 없음` for one asked of no task.
func decisionTasksText(_ d: BoardDecision, tasks: [TaskBoardTask], team: String) -> String {
    guard !d.related.isEmpty else { return "작업 없음" }
    return d.related.map { id in
        tasks.first { $0.id == id }.map { "\(id) \(shownTitle($0.title, team: team))" } ?? id
    }.joined(separator: ", ")
}

/// `D#6, 질문…`: what a decision's tooltip and VoiceOver label begin with, so the user can name it (T219).
func decisionHeadline(_ d: BoardDecision) -> String {
    "\(d.id), \(decisionQuestion(d))"
}

/// The question, or what stands for it when the board kept none (a waiting task without a brief, R4 S1).
func decisionQuestion(_ d: BoardDecision) -> String {
    d.brief.question.nonEmptyText ?? d.taskId.map { "\($0)의 결정 (질문이 기록되지 않음)" } ?? "질문이 기록되지 않은 결정"
}

/// `A — 사용자: 전부 보여 준다`, `철회 — 계획이 바뀜`, or the answer alone without a choice.
func decisionAnswerText(_ d: BoardDecision) -> String {
    let answer = d.answer?.nonEmptyText
    guard let chosen = d.chosen?.nonEmptyText else { return answer ?? "" }
    return chosen + (answer.map { " — \($0)" } ?? "")
}

/// The words sent with an answer: the user's, or what was chosen when they wrote none (my-team takes no empty answer).
func decisionAnswerWords(chosen: String, note: String) -> String {
    note.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyText ?? "control-tower에서 \(withParticle(chosen, "을", "를")) 고름"
}

/// The choice that is no option: the user's words are the answer.
let decisionOtherChoice = "기타"

/// Why the words cannot go: one that starts as pm's delegated answer is pm's to write, and my-team refuses it from the
/// user (R161 L2). nil when they can.
func decisionAnswerProblem(note: String) -> String? {
    note.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[pm 위임]") ? "[pm 위임]으로 시작하는 답은 pm만 씁니다" : nil
}

/// Whether 보내기 is on: a choice made, for 기타 the words that are its answer, and no words my-team refuses.
func decisionAnswerReady(choice: String?, note: String) -> Bool {
    guard let choice, decisionAnswerProblem(note: note) == nil else { return false }
    return choice != decisionOtherChoice || note.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyText != nil
}

extension EnvironmentValues {
    /// Sends the user's answer to a decision of the window's team (T174): the decision, the choice and the words.
    /// nil where the app does not answer.
    @Entry var answerDecision: ((BoardDecision, String, String) async -> DecisionAnswerOutcome)?
}

/// `pm이 기록 · 14:02`: who recorded the answer and when.
func decisionAnsweredLine(_ d: BoardDecision, now: Date) -> String? {
    let when = detailClock(d.answeredAt, now: now)
    guard d.answeredBy != nil || when != nil else { return nil }
    return [d.answeredBy.map { withParticle($0, "이", "가") + " 기록" }, when].compactMap { $0 }.joined(separator: " · ")
}

/// What VoiceOver reads after a decision row's question: its tasks, and its answer or who asked it.
func decisionAccessibilityValue(_ d: BoardDecision, tasks: [TaskBoardTask], team: String, now: Date) -> String {
    let state = d.open ? "답을 기다림" : "답함, \(decisionAnswerText(d))"
    return [state, decisionTasksText(d, tasks: tasks, team: team), askedLine(d.brief, now: now)].compactMap { $0 }.joined(separator: ", ")
}

/// A decision's list row: its id, the question, then its tasks and who asked (an open one) or what was chosen (a past one).
struct DecisionRow: View {
    let decision: BoardDecision
    let tasks: [TaskBoardTask]
    let team: String
    let now: Date
    @Environment(\.boardFontScale) private var scale

    var body: some View {
        let d = decision
        let taskText = decisionTasksText(d, tasks: tasks, team: team)
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: d.open ? "person.fill.questionmark" : "checkmark.bubble")
                    .foregroundStyle(d.open ? TaskColor.pink : TaskColor.gray).accessibilityHidden(true)
                // where a task line shows its id (T219)
                Text(d.id).scaledFont(.callout, design: .monospaced).foregroundStyle(.secondaryText).lineLimit(1).fixedSize()
                Text(decisionQuestion(d)).scaledFont(.body, weight: d.open ? .semibold : .regular)
                    .lineLimit(2).truncationMode(.tail)
                Spacer(minLength: 8)
                Text(detailClock(d.open ? d.brief.askedAt : d.answeredAt, now: now) ?? "")
                    .scaledFont(.callout).monospacedDigit().foregroundStyle(.secondaryText).fixedSize()
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                tasksLine(d).scaledFont(.callout).foregroundStyle(.secondaryText).lineLimit(1).truncationMode(.tail)
                Text(d.open ? (askedLine(d.brief, now: now).map { "· \($0)" } ?? "") : "· \(decisionAnswerText(d))")
                    .scaledFont(.callout).foregroundStyle(.secondaryText).lineLimit(1).truncationMode(.tail)
            }
            .padding(.leading, 22 * scale)
        }
        .padding(.vertical, 3)
        .help([decisionHeadline(d), taskText, d.open ? nil : decisionAnswerText(d)].compactMap { $0 }.joined(separator: "\n"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(decisionHeadline(d))
        .accessibilityValue(decisionAccessibilityValue(d, tasks: tasks, team: team, now: now))
    }

    /// The tasks with their ids monospaced, as the task rows show ids; `작업 없음` when there is none.
    private func tasksLine(_ d: BoardDecision) -> Text {
        guard !d.related.isEmpty else { return Text("작업 없음") }
        return d.related.enumerated().reduce(Text("")) { line, item in
            let (i, id) = item
            let title = tasks.first { $0.id == id }.map { " " + shownTitle($0.title, team: team) } ?? ""
            return line + Text(i == 0 ? "" : ", ") + Text(id).monospaced() + Text(title)
        }
    }
}

/// A picked decision, read as a document (T155): where it is, its properties, the answer when there is one, and
/// the brief.
struct DecisionDetailView: View {
    let decision: BoardDecision
    let tasks: [TaskBoardTask]
    let team: String
    let now: Date
    let pick: (String?) -> Void
    /// The option picked to answer with, or 기타 (T174).
    @State private var choice: String?
    @Environment(\.answerDecision) private var answer

    var body: some View {
        let d = decision
        let color = d.open ? TaskColor.pink : TaskColor.gray
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                DetailLocation(parts: ["\(team) 작업판", "결정", d.id])
                PropertyGrid {
                    GridRow {
                        PropertyName("상태", symbol: "circle.lefthalf.filled")
                        Label(d.open ? "답을 기다림" : "답함", systemImage: d.open ? "person.fill.questionmark" : "checkmark.bubble")
                            .scaledFont(.callout, weight: .semibold).foregroundStyle(color)
                    }
                    GridRow {
                        PropertyName("물은 사람", symbol: "person")
                        if let by = d.brief.askedBy { PersonTag(name: by) } else { Text("기록 없음").scaledFont(.callout).foregroundStyle(.secondaryText) }
                    }
                    GridRow {
                        PropertyName("물은 때", symbol: "clock")
                        Text(detailClock(d.brief.askedAt, now: now) ?? "기록 없음").scaledFont(.callout).textSelection(.enabled)
                    }
                    GridRow {
                        PropertyName("관련 작업", symbol: "arrow.left.arrow.right")
                        VStack(alignment: .leading, spacing: 4) {
                            if d.related.isEmpty { Text("작업 없음").scaledFont(.callout).foregroundStyle(.secondaryText) }
                            ForEach(d.related, id: \.self) { id in
                                TaskLink(id: id, task: tasks.first { $0.id == id }, team: team, pick: pick)
                            }
                        }
                    }
                }
                Divider()
                if !d.open { DecisionAnswerView(decision: d, now: now) }
                DecisionDetailButton(team: team, decision: d, tasks: tasks)
                let answering = d.open && answer != nil
                DecisionBriefView(brief: d.brief, now: now, showsAsked: false, choice: answering ? $choice : nil)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(color.opacity(TaskPanelStyle.bandOpacity), in: .rect(cornerRadius: 8))
                    .modifier(IncreasedContrastBorder(color: color, radius: 8))
                if answering { DecisionAnswerForm(decision: d, choice: $choice) }
            }
            .padding(.horizontal, 24).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(d.id)
    }
}

/// Under an open decision's brief (T174): 기타, the words, and 보내기, which asks once what goes before it sends.
struct DecisionAnswerForm: View {
    let decision: BoardDecision
    @Binding var choice: String?
    @State private var note = ""
    @State private var asking = false
    @State private var sending = false
    @State private var failure: String?
    @Environment(\.answerDecision) private var answer

    var body: some View {
        let other = choice == decisionOtherChoice
        VStack(alignment: .leading, spacing: 8) {
            Text("답하기").scaledFont(.callout, weight: .semibold).foregroundStyle(.secondaryText).accessibilityAddTraits(.isHeader)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(choice.map { "고른 것: \($0)" } ?? "위의 선택지에서 고르거나, 기타를 누르고 답을 씁니다")
                    .scaledFont(.callout).foregroundStyle(choice == nil ? TaskColor.secondaryText : Color.primary)
                Spacer(minLength: 8)
                Button(decisionOtherChoice, systemImage: other ? "checkmark.circle.fill" : "circle") { choice = decisionOtherChoice }
                    .buttonStyle(.bordered)
                    .help("선택지가 아닌 답을 직접 씁니다")
            }
            TextField(other ? "답을 씁니다" : "덧붙일 글 (쓰지 않아도 됩니다)", text: $note, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
            if let problem = decisionAnswerProblem(note: note) {
                Label(problem, systemImage: "exclamationmark.triangle").scaledFont(.callout).foregroundStyle(TaskColor.orange)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button("보내기", systemImage: "paperplane") { asking = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(!decisionAnswerReady(choice: choice, note: note) || sending)
                if sending { ProgressView().controlSize(.small) }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.triangle.fill").scaledFont(.callout).foregroundStyle(TaskColor.orange)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DiffColors.border, lineWidth: 1))
        .confirmationDialog("\(decision.id)에 답을 보냅니다", isPresented: $asking) {
            Button("보내기") { send() }
        } message: {
            Text("선택: \(choice ?? "")\n답: \(decisionAnswerWords(chosen: choice ?? "", note: note))")
        }
    }

    private func send() {
        guard let answer, let choice else { return }
        let words = decisionAnswerWords(chosen: choice, note: note)
        sending = true
        failure = nil
        Task {
            // recorded: the board shows the decision answered, and this form goes with the open decision
            if case .failed(let why) = await answer(decision, choice, words) { failure = why }
            sending = false
        }
    }
}

/// What the user chose, in their words, and who recorded it when.
struct DecisionAnswerView: View {
    let decision: BoardDecision
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("사용자 결정").scaledFont(.callout, weight: .semibold).foregroundStyle(.secondaryText).accessibilityAddTraits(.isHeader)
            Text(decisionAnswerText(decision)).scaledFont(.body, weight: .semibold).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let line = decisionAnsweredLine(decision, now: now) {
                Text(line).scaledFont(.callout).foregroundStyle(.secondaryText)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TaskColor.green, lineWidth: 2))
        .accessibilityElement(children: .combine)
    }
}

/// The decisions of a task that wait for the user, in its detail: each whole on a pink ground, as the user decides
/// from it (T155). The answered ones are tags among the task's properties.
struct TaskDecisionsView: View {
    let decisions: [BoardDecision]
    let now: Date
    let team: String
    let tasks: [TaskBoardTask]

    var body: some View {
        ForEach(decisions.filter(\.open), id: \.id) { d in
            VStack(alignment: .leading, spacing: 8) {
                DecisionBriefView(brief: d.brief, now: now)
                DecisionDetailButton(team: team, decision: d, tasks: tasks)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(TaskColor.pink.opacity(TaskPanelStyle.bandOpacity), in: .rect(cornerRadius: 8))
            .modifier(IncreasedContrastBorder(color: TaskColor.pink, radius: 8))
        }
    }
}
