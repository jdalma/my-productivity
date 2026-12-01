import Foundation
import Testing
@testable import TowerCore

// The board's ids in a text, with a title each and what they open (T69).

private let ids = BoardIds(
    titles: ["T61": "메일함 읽기 오류", "T61#1": "메일함 읽기 오류", "D#34": "스킬 경로는 어떻게 적습니까?",
             "R58a": "excuse 규칙", "R62 L1": "경로가 잘린다", "G4": "보드 편집기", "T5:1": "기다리는 결정"],
    opens: ["T61": "T61", "T61#1": "T61", "D#34": "D#34", "R58a": "T58", "R62 L1": "T62", "T5:1": "T5:1"])

private func found(_ text: String) -> [String] { boardIdSpans(in: text, known: ids).map(\.id) }

@Test func eachFormIsFoundAsOneId() {
    #expect(found("T61와 T61#1, D#34를 본다") == ["T61", "T61#1", "D#34"])
    #expect(found("R58a 판정과 R62 L1 지적, G4 목표, T5:1 결정") == ["R58a", "R62 L1", "G4", "T5:1"])
}

@Test func anIdTheBoardDoesNotHaveIsLeftAsItIs() {
    #expect(found("T999, D#1, R1 L1은 없다") == [])
    // the verdict is known even where its finding is not
    #expect(found("R58a L9") == ["R58a"])
}

@Test func aParticleAfterTheIdIsNotPartOfItAndWordsAroundAreNot() throws {
    let spans = boardIdSpans(in: "T61의 수정은 D#34에 따른다", known: ids)
    #expect(spans.map(\.id) == ["T61", "D#34"])
    #expect(spans.map(\.range) == [0..<3, 9..<13])
    #expect(found("XT61 T610 docs/T61 T61a.md") == [])
}

@Test func aLongTitleIsCutAtThirtyCharacters() {
    #expect(boardIdTitle("짧은 제목") == "짧은 제목")
    #expect(boardIdTitle(String(repeating: "가", count: 31)) == String(repeating: "가", count: 30) + "…")
    #expect(boardIdTitle("첫 줄\n둘째 줄") == "첫 줄")
}

@Test func theIndexComesFromTheBoardItsFindingsAndGoals() throws {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let status = try decoder.decode(TaskBoardStatus.self, from: Data("""
    {"tasks":[{"id":"T61","title":"my-team: 메일함 읽기 오류","state":"done","priority":100}],"workers":[],
     "open_findings":[{"id":"R61 S1","verdict_id":"R61","task_id":"T61","severity":"should","summary":"빈 메일함","state":"open"}],
     "recent":[{"seq":1,"at":"2026-12-01T00:00:00Z","action":"verdict","ref":"R60","detail":{"landing":"T61#1","verdict":"approve"}}],
     "announcements":[],
     "decisions":[{"id":"D#34","tasks":[],"state":"answered","question":"스킬 경로는?"}]}
    """.utf8))
    let verdict = try decoder.decode(TaskBoardVerdict.self, from: Data(#"{"id":"R61a","landing_id":"T61#2","verdict":"approve"}"#.utf8))
    let index = BoardIds(status: status, team: "my-team", findings: [], verdicts: [verdict], goals: [("G4", "보드 편집기")])
    #expect(index.titles["T61"] == "메일함 읽기 오류")
    #expect(index.titles["T61#2"] == nil)
    #expect(index.titles["R61 S1"] == "빈 메일함" && index.opens["R61 S1"] == "T61")
    #expect(index.titles["R61"] == "메일함 읽기 오류" && index.opens["R61"] == "T61")
    // a verdict without findings: from the picked task's family, and from the board's recent events (R69 S1)
    #expect(index.titles["R61a"] == "메일함 읽기 오류" && index.opens["R61a"] == "T61")
    #expect(index.titles["R60"] == "메일함 읽기 오류" && index.opens["R60"] == "T61")
    #expect(index.titles["D#34"] == "스킬 경로는?" && index.opens["D#34"] == "D#34")
    #expect(index.titles["G4"] == "보드 편집기" && index.opens["G4"] == nil)
    // a submission is known by its task
    #expect(boardIdSpans(in: "T61#2", known: index).map(\.id) == ["T61#2"])
    #expect(index.title(of: "T61#2") == "메일함 읽기 오류" && index.open(of: "T61#2") == "T61")
}
