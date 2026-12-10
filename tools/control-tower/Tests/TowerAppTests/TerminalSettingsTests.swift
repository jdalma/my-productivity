import AppKit
import Testing
@testable import TowerApp

@Test func aStoredTerminalSizeOutsideItsRangeRestoresTheStandardSize() {
    #expect(TerminalFontSize(stored: 15).value == 15)
    #expect(TerminalFontSize(stored: 14.6).value == 14)
    for bad in [8.0, 33, .nan, .infinity, -1] { #expect(TerminalFontSize(stored: bad) == .standard) }
}

@Test func theTerminalSizeStepsByOnePointAndStopsAtItsBounds() {
    #expect(TerminalFontSize(stored: 13).bigger().value == 14)
    #expect(TerminalFontSize(stored: 13).smaller().value == 12)
    #expect(TerminalFontSize(stored: 32).bigger().value == 32)
    #expect(TerminalFontSize(stored: 9).smaller().value == 9)
}

@Test func anUnknownStoredThemeIsTheBrightOne() {
    #expect(TerminalTheme(stored: "highContrast") == .highContrast)
    #expect(TerminalTheme(stored: "no such theme") == .bright)
    #expect(TerminalTheme(stored: "") == .bright)
}

@Test func aStoredTextColorIsSixHexDigits() {
    #expect(rgbHex("#C8C8C8") == 0xC8C8C8)
    #expect(rgbHex("c8c8c8") == 0xC8C8C8)
    for bad in ["", "#C8C8", "#GGGGGG", "#C8C8C8C8"] { #expect(rgbHex(bad) == nil, "\(bad)") }
    #expect(hexString(0x0A0B0C) == "#0A0B0C")
    #expect(rgbHex(hexString(0x123456)) == 0x123456)
}

/// The text color the user picked wins over the theme's; off, or unreadable as stored, the theme's stays.
@Test func thePickedTextColorReplacesTheThemesOnlyWhenOn() {
    #expect(terminalTextColor(on: true, stored: "#112233") == 0x112233)
    #expect(terminalTextColor(on: false, stored: "#112233") == nil)
    #expect(terminalTextColor(on: true, stored: "bad") == nil)
}

@Test func theFontListHasOnlyMonospacedFamilies() {
    let families = terminalFontFamilies()
    #expect(families.contains("Menlo"))
    #expect(!families.contains("Helvetica"))
}
