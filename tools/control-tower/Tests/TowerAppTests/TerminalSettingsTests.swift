import AppKit
import SwiftTerm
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

/// R123 L2, R169 L1: the user's own text color starts from the theme's text color, not from a fixed light gray that
/// reads 1.37:1 on the bright theme's white. Turning it on stores nothing, so turned off, the theme changed and
/// turned on again, it starts from the theme of now; a color they picked stays.
@Test func theUsersOwnTextColorStartsFromTheThemeOfNow() {
    #expect(terminalTextColorStart(stored: "", theme: .bright, systemText: 0x000000) == 0x000000)
    #expect(terminalTextColorStart(stored: "", theme: .highContrast, systemText: 0x000000) == 0xFFFFFF)
    #expect(terminalTextColorStart(stored: "", theme: .soft, systemText: 0x000000) == 0xABB2BF)
    #expect(terminalTextColorStart(stored: "bad", theme: .soft, systemText: 0x000000) == 0xABB2BF)
    // on with none picked: the terminal draws the theme's text, whatever theme comes next
    #expect(terminalTextColor(on: true, stored: "") == nil)
    // picked: kept over every theme, on again after off
    #expect(terminalTextColorStart(stored: "#112233", theme: .soft, systemText: 0x000000) == 0x112233)
    #expect(terminalTextColor(on: true, stored: "#112233") == 0x112233)
}

/// R123 L3: a terminal view takes the look's palette, text and background, and the user's own text color over the
/// theme's.
@MainActor @Test func aTerminalViewTakesTheLooksColors() {
    func rgb(_ c: NSColor) -> UInt32? {
        guard let c = c.usingColorSpace(.sRGB) else { return nil }
        func byte(_ v: CGFloat) -> UInt32 { UInt32((v * 255).rounded()) }
        let (r, g, b) = (byte(c.redComponent), byte(c.greenComponent), byte(c.blueComponent))
        return r << 16 | g << 8 | b
    }
    let view = AttachTerminalView(frame: .zero)
    func palette() -> [UInt32] {
        (view.terminalContentSnapshot(region: .viewport)?.palette ?? []).prefix(16).map { c in
            let (r, g, b) = (UInt32(c.red / 257), UInt32(c.green / 257), UInt32(c.blue / 257))
            return r << 16 | g << 8 | b
        }
    }
    let font = terminalFont(ofSize: 13)
    view.apply(TerminalLook(font: font, theme: .soft, text: nil))
    #expect(palette() == TerminalTheme.soft.palette(dark: true))
    #expect(rgb(view.nativeForegroundColor) == 0xABB2BF)
    #expect(rgb(view.nativeBackgroundColor) == 0x1E2127)

    view.apply(TerminalLook(font: font, theme: .highContrast, text: 0x112233))
    #expect(palette() == TerminalTheme.highContrast.palette(dark: true))
    #expect(rgb(view.nativeForegroundColor) == 0x112233, "the user's own color over the theme's")
    #expect(rgb(view.nativeBackgroundColor) == 0x000000)

    // the bright theme follows the appearance: the system's colors, and the palette of the view's appearance
    view.appearance = NSAppearance(named: .aqua)
    view.apply(TerminalLook(font: font, theme: .bright, text: nil))
    #expect(palette() == TerminalPalette.hex(dark: false))
    #expect(view.nativeForegroundColor == .textColor)
    #expect(view.nativeBackgroundColor == .textBackgroundColor)
}

