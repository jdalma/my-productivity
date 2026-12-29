import AppKit
import Testing
@testable import TowerApp

@Test func storedChoiceMapsToAnAppearance() {
    #expect(AppearanceChoice(stored: "system").appearanceName == nil)
    #expect(AppearanceChoice(stored: "light").appearanceName == .aqua)
    #expect(AppearanceChoice(stored: "dark").appearanceName == .darkAqua)
    #expect(AppearanceChoice(stored: "sepia") == .system)
    #expect(AppearanceChoice.allCases.map(\.label) == ["시스템", "라이트", "다크"])
}
