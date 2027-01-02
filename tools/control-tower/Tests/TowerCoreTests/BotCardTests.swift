import Foundation
import Testing
@testable import TowerCore

private func marked(_ lines: [DiffLine]) -> [String] {
    lines.map { ($0.kind == .added ? "+" : $0.kind == .removed ? "-" : " ") + $0.text }
}

@Test func theCardShowsEveryLineAndMarksTheChangedOnes() {
    #expect(marked(changedLines(from: "a\nb\nc\nd", to: "a\nB\nc\nd\ne")) == [" a", "-b", "+B", " c", " d", "+e"])
    #expect(marked(changedLines(from: "a\nb", to: "a\nb")) == [" a", " b"])
    #expect(marked(changedLines(from: "a", to: "b")) == ["-a", "+b"])
}

/// Swift takes both lines of each pair for the same text. bash does not: U+037E ends no command, and the two spellings of
/// a Hangul name are two words.
private let sameTextOtherBytes = [("echo a\u{37E} ps", "echo a; ps"), ("echo \u{AC00}", "echo \u{1100}\u{1161}")]

@Test(arguments: sameTextOtherBytes)
func aLineOfOtherBytesIsAChangedOne(old: String, new: String) {
    let lines = changedLines(from: "uptime\n" + old, to: "uptime\n" + new)
    #expect(lines.map(\.kind) == [.context, .removed, .added])
    #expect(lines.last.map { Array($0.text.utf8) } == Array(new.utf8))
}

@Test func withNothingApprovedNoLineIsMarked() {
    #expect(marked(changedLines(from: nil, to: "a\n\nb\n")) == [" a", " ", " b"], "the last line break is not a line")
}

@Test func aCharacterThatShowsNothingIsSpelledOut() {
    #expect(marked(changedLines(from: nil, to: "uptime\r\n# ok \u{202E}x\t.")) == [" uptime<U+000D>", " # ok <U+202E>x\t."])
    #expect(marked(changedLines(from: nil, to: "a\u{2028}rm")) == [" a<U+2028>rm"])
    #expect(marked(changedLines(from: nil, to: "rm\u{A0}-r\u{3000}\u{2003}\u{2800} x")) == [" rm<U+00A0>-r<U+3000><U+2003><U+2800> x"],
            "a blank bash does not take for a space")
    #expect(marked(changedLines(from: nil, to: "a\u{3164}b\u{115F}\u{FE0F}\u{E0101} 한글")) == [" a<U+3164>b<U+115F><U+FE0F><U+E0101> 한글"])
}

private func plan(_ fields: String) throws -> BotPlan {
    try botPlan(Data(#"{"when": [{"everyMinutes": 5}], "report": "x"\#(fields)}"#.utf8))
}

@Test func aPlanIsReadInWords() throws {
    let read = try botPlan(Data(#"""
    {"when": [{"days": ["fri", "mon", "tue", "wed", "thu"], "time": "09:00"}, {"days": ["sat", "mon"], "time": "18:30"}, {"everyMinutes": 60}],
     "script": 90, "report": "머지된 PR\n남은 일", "readFolders": ["/tmp/a", "/tmp/b"], "quietMinutes": 30, "notify": false}
    """#.utf8))
    #expect(read.lines == [
        "실행: 평일 09:00, 월·토 18:30, 60분마다",
        "스크립트: 90초 안에 끝나야 함",
        "보고서를 쓸 때 읽는 폴더: /tmp/a, /tmp/b",
        "스크립트가 쓰는 폴더: 없음",
        "Docker: 안 씀",
        "알림: 없음",
        "보고서 간격: 30분 이상",
        "보고서에 담을 것: 머지된 PR\n    남은 일",
    ])
    #expect(try plan("").lines.contains("스크립트: 없음"))
    let every = #"{"when": [{"days": ["sun","mon","tue","wed","thu","fri","sat"], "time": "07:05"}, {"days": ["sat","sun"], "time": "10:00"}], "report": "x"}"#
    #expect(try botPlan(Data(every.utf8)).lines.first == "실행: 매일 07:05, 주말 10:00")
}

@Test func aPlanThatCanChangeThisMacWarns() throws {
    #expect(try plan("").warnings.isEmpty)
    let write = try plan(#", "writeFolders": ["/tmp/out"]"#).warnings
    #expect(write.count == 1 && write[0].contains("/tmp/out"))
    let docker = try plan(#", "docker": true"#).warnings
    #expect(docker.count == 1 && docker[0].contains("이 Mac의 파일도 바꿀 수 있"))
}

private final class Home {
    let path = NSTemporaryDirectory() + "bot-card-\(UUID().uuidString)"
    let store: BotStore
    let id: String

    init() throws {
        store = BotStore(home: path)
        id = try store.create(name: "부하", request: "느려지면 알려 줘")
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func draft(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: URL(fileURLWithPath: "\(store.folder(id))/draft/\(name)")) }
    var error: String? { try? String(contentsOfFile: store.folder(id) + "/draft/error.txt", encoding: .utf8) }
}

@Test func theCardWaitsForWhatIsNotApprovedYet() throws {
    let home = try Home()
    #expect(home.store.card(home.id).waiting == nil, "the request alone is the user's own words")
    try home.draft("plan.json", #"{"when": [{"everyMinutes": 5}], "report": "x"}"#)
    let shown = try #require(home.store.card(home.id).waiting)
    try home.store.approve(shown, for: home.id)
    #expect(home.store.card(home.id) == BotCard(approved: shown, offer: .success(shown)))
    #expect(home.store.card(home.id).waiting == nil)
    try home.draft("bot.md", "부하가 높을 때만")
    #expect(home.store.card(home.id).waiting?.instructions == "부하가 높을 때만")
}

@Test(arguments: ["bot.md", "plan.json", "collect.sh"], sameTextOtherBytes)
func aDraftOfOtherBytesWaitsForApproval(file: String, text: (old: String, new: String)) throws {
    let home = try Home()
    func draft(_ text: String) throws {
        let plan = #"{"when": [{"everyMinutes": 5}], "script": 60, "report": "\#(file == "plan.json" ? text : "x")"}"#
        try home.draft("bot.md", file == "bot.md" ? text : "x")
        try home.draft("plan.json", plan)
        try home.draft("collect.sh", file == "collect.sh" ? text : "x")
    }
    try draft(text.old)
    try home.store.approve(home.store.proposal(home.id), for: home.id)
    #expect(home.store.card(home.id).waiting == nil)
    try draft(text.new)
    let waiting = try #require(home.store.card(home.id).waiting)
    try home.store.approve(waiting, for: home.id)
    #expect(home.store.card(home.id).waiting == nil)
}

@Test func theBotIsToldWhatIsWrongWithItsDraftUntilItIsRight() throws {
    let home = try Home()
    try home.draft("plan.json", #"{"when": [], "report": "x"}"#)
    let card = home.store.card(home.id)
    #expect(card.waiting == nil)
    let problem = try #require(card.problem)
    #expect(home.error?.trimmed == problem)
    try home.draft("plan.json", #"{"when": [{"everyMinutes": 5}], "report": "x"}"#)
    #expect(home.store.card(home.id).problem == nil)
    #expect(home.error == nil)
}

// MARK: the report list

private func run(_ minute: Double, _ outcome: BotRun.Outcome, report: String? = nil, reason: String? = nil) -> BotRun {
    BotRun(at: Date(timeIntervalSince1970: minute * 60), outcome: outcome, report: report, reason: reason)
}

@Test func runsWithNothingToReadAreOneLineBetweenReports() {
    let rows = botRunRows([run(0, .report, report: "a"), run(5, .nothing), run(10, .nothing), run(15, .failed, reason: "x"), run(20, .failed, reason: "y"),
                           run(25, .nothing), run(30, .report, report: "b"), run(35, .report, report: "c")])
    #expect(rows.map(\.count) == [1, 1, 1, 1, 1, 2, 1])
    #expect(rows.map(\.run.report) == ["c", "b", nil, nil, nil, nil, "a"], "the newest first")
    #expect(rows[5].run.at == Date(timeIntervalSince1970: 600) && rows[5].since == Date(timeIntervalSince1970: 300))
}

@Test func aReportsTitleIsItsFirstLine() {
    #expect(botReportTitle("\n\n## PR 3건\n\n본문") == "PR 3건")
    #expect(botReportTitle("본문만") == "본문만")
    #expect(botReportTitle("- **부하 9.43**: `node`가 높다\n- 둘째") == "부하 9.43: node가 높다", "a notification shows no markdown")
    #expect(botReportTitle(" \n") == nil)
}

@Test(arguments: ["2026. 12. 31. 아침 보고", "12. 31. 아침 보고"], ["", "# ", "- ", "> ", "**"])
func aReportsTitleKeepsTheDateItBeginsWith(title: String, mark: String) {
    #expect(botReportTitle(mark + title + (mark == "**" ? mark : "") + "\n\n본문") == title)
}
