import Foundation
import SwiftUI
import Testing
@testable import TowerApp
@testable import TowerCore

// The board's ids titled in a text and made links (T69).

private let ids = BoardIds(titles: ["T61": "메일함 읽기 오류", "D#34": String(repeating: "가", count: 40), "G4": "보드 편집기"],
                           opens: ["T61": "T61", "D#34": "D#34"])

@Test func anIdGetsItsTitleAfterItAndALinkToWhatItOpens() throws {
    let text = boardMarkdown("T61의 수정은 D#34에 따른다", ids)
    #expect(String(text.characters) == "T61 메일함 읽기 오류의 수정은 D#34 \(String(repeating: "가", count: 30))…에 따른다")
    let links = text.runs.compactMap { run in run.link.map { (String(text[run.range].characters), boardIdOpened($0)) } }
    #expect(links.map(\.0) == ["T61", "D#34"] && links.map(\.1) == ["T61", "D#34"])
    let title = try #require(text.runs.first { String(text[$0.range].characters) == " 메일함 읽기 오류" })
    #expect(title.foregroundColor == TaskColor.secondaryText)
}

@Test func aGoalIsTitledWithoutALinkAndCodeAndOtherWindowsAreLeftAlone() {
    let goal = boardMarkdown("G4 단계", ids)
    #expect(String(goal.characters) == "G4 보드 편집기 단계" && goal.runs.allSatisfy { $0.link == nil })
    #expect(String(boardMarkdown("`T61` 그대로", ids).characters) == "T61 그대로")
    #expect(boardMarkdown("T61", nil) == inlineMarkdown("T61"))
}

@Test func aLinkThatIsNotABoardIdsOpensNothingHere() {
    #expect(boardIdOpened(URL(string: "https://example.com/?id=T61")!) == nil)
    #expect(boardIdOpened(URL(string: "ctid://open?id=R62%20L1")!) == "R62 L1")
}
