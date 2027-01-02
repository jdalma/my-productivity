import AppKit
import SwiftUI
import TowerCore

struct BotRunChoice {
    enum Kind { case talk, minutes, daily }

    var kind = Kind.talk
    var minutes = "60"
    var time = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()

    func trigger() throws(BotProblem) -> BotTrigger? {
        switch kind {
        case .talk: return nil
        case .minutes: return try .every(typed: minutes)
        case .daily:
            let at = Calendar.current.dateComponents([.hour, .minute], from: time)
            return .at(days: Set(BotDay.allCases), hour: at.hour!, minute: at.minute!)
        }
    }
}

struct NewBotSheet: View {
    let make: (_ name: String, _ request: String, _ when: BotTrigger?) throws -> Void
    @State private var name = ""
    @State private var request = ""
    @State private var run = BotRunChoice()
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("새 bot").scaledFont(.headline, weight: .semibold)
            Form {
                TextField("이름", text: $name, prompt: Text("아침 보고"))
                TextField("무엇을 해 주면 됩니까?", text: $request, prompt: Text("매일 아침 어제 머지된 PR이랑 남은 일 정리해 줘"), axis: .vertical)
                    .lineLimit(3...8)
                Picker("실행", selection: $run.kind) {
                    Text("bot과 정하기").tag(BotRunChoice.Kind.talk)
                    Text("몇 분마다").tag(BotRunChoice.Kind.minutes)
                    Text("매일").tag(BotRunChoice.Kind.daily)
                }
                .onChange(of: run.kind) { problem = nil }
                switch run.kind {
                case .talk: EmptyView()
                case .minutes: TextField("간격(분)", text: $run.minutes).frame(maxWidth: 160)
                case .daily: DatePicker("시각", selection: $run.time, displayedComponents: .hourAndMinute)
                }
            }
            if let problem { Text(problem).scaledFont(.callout).foregroundStyle(TaskColor.orange) }
            Text("줄은 ⌥Return으로 바꿉니다. bot이 이 요구로 대화를 시작합니다. 승인하기 전에는 아무것도 정기 실행하지 않습니다.")
                .scaledFont(.caption1).foregroundStyle(.secondaryText).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("만들기") {
                    commitComposing()
                    do {
                        try make(name, request, run.trigger())
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

struct RenameBotSheet: View {
    @State var name: String
    let rename: (String) throws -> Void
    @State private var problem: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("이름 바꾸기").scaledFont(.headline, weight: .semibold)
            TextField("이름", text: $name)
            if let problem { Text(problem).scaledFont(.callout).foregroundStyle(TaskColor.orange) }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("바꾸기") {
                    commitComposing()
                    do {
                        try rename(name)
                        dismiss()
                    } catch { problem = error.localizedDescription }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

struct BotScreen: View {
    let bot: BotLine
    let bots: Bots
    let terminals: BotTerminals
    let repick: Int
    let keyboard: Int
    let act: (BotAction) -> Void
    @State private var reports = BotReports()
    @State private var page: BotPage?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            HSplitView {
                terminal.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity).layoutPriority(1)
                ScrollView { side.padding(.leading, 12) }
                    .frame(minWidth: 340, maxWidth: 720, maxHeight: .infinity)
            }
        }
        .padding(16)
        .environment(\.openURL, OpenURLAction { url in
            // a report may hold a link its material wrote
            if ["http", "https"].contains(url.scheme?.lowercased()) { openInWebBrowser(url) }
            return .handled
        })
        .onChange(of: bots.requestedPage, initial: true) { _, request in
            guard let request, request.id == bot.id else { return }
            page = request.page
            bots.requestedPage = nil
        }
        .task {
            terminals.enter(bot.id)
            defer { terminals.leave(bot.id) }
            bots.sawReports(bot.id)
            bots.look()
            reports.read(bot.id, from: bots.store)
            await terminals.open(bot.id)
            while (try? await Task.sleep(for: .seconds(1))) != nil {
                // a report that comes while the user is in another app is still new
                if NSApp.isActive { bots.sawReports(bot.id) }
                bots.look()
                reports.read(bot.id, from: bots.store)
                await terminals.check(bot.id)
            }
        }
    }

    private var card: BotCard? { bots.cards[bot.id] }

    private var header: some View {
        HStack(spacing: 8) {
            Text(bot.name).scaledFont(.title2, weight: .bold).lineLimit(1)
            Text(schedule).scaledFont(.callout).foregroundStyle(.secondaryText).lineLimit(1)
            Spacer(minLength: 8)
            if bots.running == bot.id { ProgressView().controlSize(.small).accessibilityLabel("실행 중") }
            Button("지금 실행", systemImage: "play") { bots.runNow(bot.id) }
                .disabled(card?.approved?.planned == nil || bots.running == bot.id || bots.waiting.contains(bot.id))
                .help("승인된 계획을 지금 한 번 실행합니다. 알림 간격과 상관없이 보고서를 냅니다")
            if bot.paused {
                Button(BotAction.resume.title, systemImage: "playpause") { act(.resume) }.help("지금부터 정한 때마다 다시 실행합니다")
            } else {
                Button(BotAction.pause.title, systemImage: "pause") { act(.pause) }.disabled(!bot.hasPlan)
                    .help("정기 실행을 멈춥니다. 도는 실행은 바로 끝내고 결과를 버립니다")
            }
            Menu("더 보기", systemImage: "ellipsis") {
                Button(BotAction.rename.title) { act(.rename) }
                Button(BotAction.delete.title, role: .destructive) { act(.delete) }
            }
            .labelStyle(.iconOnly).menuIndicator(.hidden).fixedSize()
        }
    }

    private var schedule: String {
        guard let plan = card?.approved?.planned?.plan else { return "정기 실행 없음" }
        if bot.paused { return "정기 실행 멈춤" }
        return plan.next(after: Date()).map { "다음 실행 \(botTime($0))" } ?? ""
    }

    @ViewBuilder private var terminal: some View {
        switch terminals.states[bot.id] {
        case .running(let target): TerminalArea(target: target, repick: repick, keyboard: keyboard)
        case .failed(let reason): stopped("bot의 터미널이 열리지 않았거나 오류로 끝났습니다", reason)
        case .ended: stopped("대화가 끝났습니다", nil)
        case .opening, nil: ProgressView("터미널을 여는 중…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func stopped(_ title: String, _ reason: String?) -> some View {
        VStack(spacing: 12) {
            Text(title).scaledFont(.headline, weight: .semibold)
            if let reason {
                let text = Text(reason).scaledFont(.callout, design: .monospaced).foregroundStyle(.secondaryText).textSelection(.enabled)
                ViewThatFits(in: .vertical) {
                    text
                    ScrollView { text }.defaultScrollAnchor(.bottom)
                }
            }
            HStack {
                Button("이어서 열기") { Task { await terminals.open(bot.id) } }
                Button("새 대화로 열기") { Task { await terminals.open(bot.id, fresh: true) } }
            }
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var side: some View {
        if let page {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Button("목록", systemImage: "chevron.backward") { self.page = nil }
                    switch page {
                    case .report(let name):
                        if let run = reports.rows.first(where: { $0.run.report == name })?.run { Text(botTime(run.at)).foregroundStyle(.secondaryText) }
                    case .failure: Text("실행이 실패한 이유").foregroundStyle(.secondaryText)
                    case .trial: Text("시험 실행의 보고서. 저장하지 않습니다").foregroundStyle(.secondaryText)
                    }
                }
                .scaledFont(.callout)
                switch page {
                case .report(let name):
                    MarkdownView(blocks: markdownBlocks(bots.store.report(name, of: bot.id) ?? "이 보고서는 지워졌습니다. 최근 100개만 남깁니다."))
                case .trial(let attempt):
                    if case .report(let text) = attempt.result { MarkdownView(blocks: markdownBlocks(text)) }
                case .failure(let reason):
                    Text(reason).scaledFont(.callout, design: .monospaced).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 16) {
                if let card {
                    BotPlanCard(card: card, trial: bots.trials[bot.id], isTrialWaiting: bots.running != bot.id,
                                tryOut: { bots.tryOut($0, of: bot.id) }, approve: { try bots.approve($0, for: bot.id) },
                                open: { page = .trial($0) })
                }
                Divider()
                reportList
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var reportList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("보고서").scaledFont(.headline, weight: .semibold)
            if reports.rows.isEmpty { Text("아직 없습니다").foregroundStyle(.secondaryText) }
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(Array(reports.rows.enumerated()), id: \.offset) { _, row in
                    if let name = row.run.report {
                        opens(.report(name: name)) { line(row, reports.titles[name] ?? "보고서", opens: true) }
                    } else if row.run.outcome == .failed, let reason = row.run.reason {
                        opens(.failure(reason: reason)) { line(row, botRunWords(row), opens: true).foregroundStyle(TaskColor.orange) }
                    } else {
                        line(row, botRunWords(row), opens: false).foregroundStyle(.secondaryText).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func opens(_ page: BotPage, @ViewBuilder label: () -> some View) -> some View {
        Button { self.page = page } label: { label().contentShape(.rect) }.buttonStyle(.plain)
    }

    private func line(_ row: BotRunRow, _ text: String, opens: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(botTime(row.run.at)).monospacedDigit().foregroundStyle(.secondaryText)
            Text(text).lineLimit(row.run.report == nil ? 3 : 1)
            Spacer(minLength: 0)
            if opens { Image(systemName: "chevron.forward").foregroundStyle(.secondaryText).accessibilityHidden(true) }
        }
        .scaledFont(.callout)
        .padding(.vertical, 3)
        .help(row.run.reason ?? "")
    }
}

@MainActor @Observable
final class BotReports {
    private(set) var rows: [BotRunRow] = []
    private(set) var titles: [String: String] = [:]
    @ObservationIgnored private var stamp: FileStamp?

    func read(_ id: String, from store: BotStore) {
        let now = fileStamp(store.folder(id) + "/runs.jsonl")
        guard now != stamp else { return }
        stamp = now
        rows = botRunRows(store.runs(id))
        titles = Dictionary(uniqueKeysWithValues: store.reports(id).compactMap { name in
            store.report(name, of: id).flatMap(botReportTitle).map { (name, $0) }
        })
    }
}

/// What it shows is what its buttons run and approve.
struct BotPlanCard: View {
    let card: BotCard
    let trial: BotTrial?
    let isTrialWaiting: Bool
    let tryOut: (BotContent) -> Bool
    let approve: (BotContent) throws -> Bool
    let open: (BotAttempt) -> Void
    /// The content shown long enough to be what the user presses for: a draft that changes under the pointer is not.
    @State private var settled: BotContent?
    @State private var note: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("계획").scaledFont(.headline, weight: .semibold)
                Text(status).scaledFont(.callout).foregroundStyle(card.waiting == nil && card.problem == nil ? TaskColor.secondaryText : TaskColor.orange)
            }
            if let problem = card.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(TaskColor.orange).textSelection(.enabled)
            }
            if card.problem != nil, card.approved?.planned != nil { Text("지금 실행하는 계획").scaledFont(.callout, weight: .semibold) }
            if let shown = card.waiting ?? card.approved { content(shown) }
            if let waiting = card.waiting { buttons(waiting) }
            if let note { Text(note).scaledFont(.callout).foregroundStyle(TaskColor.orange) }
            if let trial, trial.content == card.waiting { outcome(trial) }
        }
        .task(id: card.waiting) {
            settled = nil
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { settled = card.waiting }
        }
    }

    private var status: String {
        if card.problem != nil { return "초안에 고칠 것이 있습니다. bot에게도 알렸습니다" }
        if card.waiting != nil { return "승인을 기다립니다" }
        return card.approved?.planned == nil ? "아직 없습니다" : "승인됨"
    }

    @ViewBuilder private func content(_ shown: BotContent) -> some View {
        let waits = card.waiting != nil, before = waits ? card.approved : nil
        if let planned = shown.planned {
            ForEach(planned.plan.warnings, id: \.self) {
                Label($0, systemImage: "exclamationmark.triangle.fill").foregroundStyle(TaskColor.orange).textSelection(.enabled)
            }
            CodeLines(lines: changedLines(from: before?.planned?.plan.lines.joined(separator: "\n"), to: planned.plan.lines.joined(separator: "\n")))
        }
        if let script = shown.planned?.script {
            part("스크립트", open: waits, lines: changedLines(from: before?.planned.map { $0.script ?? "" }, to: script))
        }
        let sameInstructions = before.map { $0.instructions.utf8.elementsEqual(shown.instructions.utf8) } ?? false
        part("지침", open: waits && !sameInstructions, lines: changedLines(from: before?.instructions, to: shown.instructions))
    }

    @ViewBuilder private func part(_ title: String, open: Bool, lines: [DiffLine]) -> some View {
        if open {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).scaledFont(.callout, weight: .semibold)
                CodeLines(lines: lines)
            }
        } else {
            DisclosureGroup(title) { CodeLines(lines: lines).padding(.top, 4) }.scaledFont(.callout)
        }
    }

    private func buttons(_ waiting: BotContent) -> some View {
        HStack(spacing: 8) {
            if waiting.planned != nil {
                Button("시험 실행") { press { tryOut(waiting) } }
                    .disabled(trial.map { $0.content == waiting && $0.attempt == nil } ?? false)
                    .help("이 초안을 한 번 실행해 보고서를 보여 줍니다. 등록하지 않습니다")
            }
            Button("승인") { press { try approve(waiting) } }
                .buttonStyle(.borderedProminent)
                .help(waiting.planned == nil ? "이 지침을 씁니다" : "이 계획과 스크립트를 정한 때마다 실행합니다")
        }
        .disabled(settled != waiting)
    }

    private func press(_ act: () throws -> Bool) {
        do {
            note = try act() ? nil : "그사이 초안이 바뀌어 새로 보였습니다. 읽고 다시 눌러야 합니다."
        } catch { note = "승인하지 못했습니다: \(error.localizedDescription)" }
    }

    @ViewBuilder private func outcome(_ trial: BotTrial) -> some View {
        HStack(spacing: 8) {
            if let attempt = trial.attempt {
                switch attempt.result {
                case .report: Button("시험 보고서 보기", systemImage: "doc.text") { open(attempt) }
                case .nothing(let reason): Text("시험 실행: 알릴 것이 없습니다" + (reason.map { ". \($0)" } ?? ""))
                case .quiet: EmptyView()
                case .limited(let reason), .failed(let reason): Text("시험 실행이 실패했습니다: \(reason)").foregroundStyle(TaskColor.orange)
                }
            } else {
                ProgressView().controlSize(.small)
                Text(isTrialWaiting ? "앞의 실행이 끝나기를 기다립니다" : "시험 실행 중")
            }
        }
        .scaledFont(.callout).textSelection(.enabled)
    }
}

private struct CodeLines: View {
    let lines: [DiffLine]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if changes { Text(line.kind == .added ? "+" : line.kind == .removed ? "−" : " ") }
                    Text(line.text.isEmpty ? " " : line.text).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8).padding(.vertical, 1)
                .background(line.kind == .added ? DiffColors.addedLine : line.kind == .removed ? DiffColors.removedLine : .clear)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken(line))
                .accessibilityAddTraits(.isStaticText)
            }
        }
        .scaledFont(.callout, design: .monospaced)
        .foregroundStyle(DiffColors.text)
        .textSelection(.enabled)
        .padding(.vertical, 6)
        .background(DiffColors.canvas, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(DiffColors.border) }
    }

    private var changes: Bool { lines.contains { $0.kind != .context } }

    private func spoken(_ line: DiffLine) -> String {
        switch line.kind {
        case .added: "더한 줄, " + line.text
        case .removed: "뺀 줄, " + line.text
        case .context, .hunk: line.text
        }
    }
}

func botRunWords(_ row: BotRunRow) -> String {
    let what = switch row.run.outcome {
    case .report: "보고서"
    case .nothing: "알릴 것 없음"
    case .quiet: "보고서 간격 안이라 넘어감"
    case .skipped: "앞의 실행이 끝나지 않아 건너뜀"
    case .limited: "claude 사용량 한도"
    case .failed: "실패"
    }
    let times = row.count > 1 ? " \(row.count)번 (\(botTime(row.since))부터)" : ""
    return what + times + (row.run.reason.map { ": \($0)" } ?? "")
}

func botTime(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
    let c = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
    let day = [-1: "어제", 0: "오늘", 1: "내일"][days] ?? "\(c.month ?? 0)월 \(c.day ?? 0)일"
    return day + String(format: " %02d:%02d", c.hour ?? 0, c.minute ?? 0)
}
