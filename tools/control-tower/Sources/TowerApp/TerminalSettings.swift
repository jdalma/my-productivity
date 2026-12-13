import AppKit
import SwiftUI

// The terminal's look as the user sets it in Settings › 터미널 and the 터미널 menu: its font, its size apart from the
// board's text scale, a theme, and a text color of the user's own over the theme's.

enum TerminalSettingsKey {
    static let font = "terminalFont"
    static let size = "terminalFontSize"
    static let theme = "terminalTheme"
    static let customText = "terminalCustomTextColor"
    static let text = "terminalTextColor"
}

/// The font the user set in Ghostty, so the two terminals look alike.
let terminalFontStandard = "D2Coding"

/// The font the user picked; one this Mac does not have gives the system's monospaced font.
func terminalFont(ofSize size: CGFloat, named name: String = terminalFontStandard) -> NSFont {
    NSFont(name: name, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
}

/// The families of this Mac whose regular face is monospaced, for the font picker.
func terminalFontFamilies() -> [String] {
    NSFontManager.shared.availableFontFamilies.filter { NSFont(name: $0, size: 12)?.isFixedPitch == true }
}

/// The terminal's text size in whole points, 9 to 32.
struct TerminalFontSize: Equatable {
    static let standard = TerminalFontSize(points: 13)
    private static let bounds = 9...32

    let points: Int

    private init(points: Int) { self.points = min(max(points, Self.bounds.lowerBound), Self.bounds.upperBound) }

    /// A stored value outside 9...32 (or not a number) restores the standard size.
    init(stored: Double) {
        guard stored.isFinite, (Double(Self.bounds.lowerBound)...Double(Self.bounds.upperBound)).contains(stored) else {
            self = .standard
            return
        }
        self.init(points: Int(stored))
    }

    var value: Double { Double(points) }
    func bigger() -> TerminalFontSize { TerminalFontSize(points: points + 1) }
    func smaller() -> TerminalFontSize { TerminalFontSize(points: points - 1) }
}

/// A set of colors for the text, the background and ANSI 0-15. Each reads 4.5:1 on its background (DiffContrastTests).
enum TerminalTheme: String, CaseIterable {
    case bright, highContrast, soft

    init(stored: String) { self = TerminalTheme(rawValue: stored) ?? .bright }

    var label: String {
        switch self {
        case .bright: "밝게 (기본)"
        case .highContrast: "대비 높게"
        case .soft: "부드럽게"
        }
    }

    /// The text and background colors; nil for the system's, which follow the appearance.
    var ground: (text: UInt32, background: UInt32)? {
        switch self {
        case .bright: nil
        case .highContrast: (0xFFFFFF, 0x000000)
        case .soft: (0xABB2BF, 0x1E2127)
        }
    }

    /// ANSI 0-15. A theme with a ground of its own has one palette whatever the appearance.
    func palette(dark: Bool) -> [UInt32] {
        switch self {
        case .bright: TerminalPalette.hex(dark: dark)
        case .highContrast:
            [0x000000, 0xFF6B68, 0x6EF06E, 0xFFD866, 0x82B1FF, 0xE39CFF, 0x6FE3F0, 0xFFFFFF,
             0xB3B3B3, 0xFF8A87, 0x90F590, 0xFFE48F, 0xA3C6FF, 0xEDB8FF, 0x9AF0F7, 0xFFFFFF]
        case .soft:
            [0x1E2127, 0xE06C75, 0x98C379, 0xE5C07B, 0x61AFEF, 0xC678DD, 0x56B6C2, 0xABB2BF,
             0x8B919C, 0xEF7F88, 0xA9D48A, 0xEBCB8B, 0x7CC0F5, 0xD38FE6, 0x6CC5D0, 0xD7DAE0]
        }
    }
}

/// ANSI colors 0-15 of the bright theme, for each appearance. SwiftTerm's own, Terminal.app's, reads under 4.5:1 on
/// black (blue 2.76:1), and the dark one's light colors would not read on the light background.
enum TerminalPalette {
    static func hex(dark: Bool) -> [UInt32] {
        dark
            ? [0x000000, 0xF0524F, 0x5FD35F, 0xE5C07B, 0x6CA0FF, 0xD77EF0, 0x56C8D8, 0xDCDCDC,
               0x9A9A9A, 0xFF6E6B, 0x7CE07C, 0xF0D58C, 0x8AB4FF, 0xE59CFF, 0x7DE3EE, 0xFFFFFF]
            : [0x24292F, 0xC4232E, 0x116329, 0x6F4A00, 0x0757B8, 0x7A3FCF, 0x1B6E75, 0x57606A,
               0x636C76, 0xA40E26, 0x1A7F37, 0x633C01, 0x0550AE, 0x8A3FD0, 0x136670, 0x4D5560]
    }
}

/// `#RRGGBB` or `RRGGBB`; anything else is nil.
func rgbHex(_ s: String) -> UInt32? {
    let digits = s.hasPrefix("#") ? s.dropFirst() : Substring(s)
    guard digits.count == 6 else { return nil }
    return UInt32(digits, radix: 16)
}

func hexString(_ rgb: UInt32) -> String { String(format: "#%06X", rgb) }

/// The user's own text color, when they turned it on and it is stored readably.
func terminalTextColor(on: Bool, stored: String) -> UInt32? { on ? rgbHex(stored) : nil }

/// The color the user's own text color starts from when they turn it on: one they stored before, else the theme's
/// text color, the system's (`systemText`) for a theme that follows the appearance.
func terminalTextColorStart(stored: String?, theme: TerminalTheme, systemText: UInt32) -> UInt32 {
    stored.flatMap(rgbHex) ?? theme.ground?.text ?? systemText
}

func nsColor(rgb: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat(rgb >> 16 & 0xFF) / 255, green: CGFloat(rgb >> 8 & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
}

/// What a terminal view draws with; a change of any is applied to the open terminals.
struct TerminalLook: Equatable {
    var font: NSFont
    var theme: TerminalTheme
    var text: UInt32?

    /// The stored settings, read where SwiftUI watches them.
    struct Stored: DynamicProperty {
        @AppStorage(TerminalSettingsKey.font) var font = terminalFontStandard
        @AppStorage(TerminalSettingsKey.size) var size = TerminalFontSize.standard.value
        @AppStorage(TerminalSettingsKey.theme) var theme = TerminalTheme.bright.rawValue
        @AppStorage(TerminalSettingsKey.customText) var customText = false
        @AppStorage(TerminalSettingsKey.text) var text = hexString(0xDCDCDC)

        var look: TerminalLook {
            TerminalLook(font: terminalFont(ofSize: TerminalFontSize(stored: size).value, named: font),
                         theme: TerminalTheme(stored: theme), text: terminalTextColor(on: customText, stored: text))
        }
    }
}

/// Settings › 터미널: the font, its size, the theme and the user's own text color, with a preview in them.
struct TerminalSettingsView: View {
    var stored = TerminalLook.Stored()
    private let families = terminalFontFamilies()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let size = TerminalFontSize(stored: stored.size)
        Form {
            Section("글자") {
                Picker("폰트", selection: stored.$font) {
                    if !families.contains(stored.font) { Text("\(stored.font) (이 Mac에 없음)").tag(stored.font) }
                    ForEach(families, id: \.self) { Text($0).tag($0) }
                }
                LabeledContent("크기") {
                    HStack {
                        Text("\(size.points)pt").monospacedDigit()
                        Stepper("크기", onIncrement: { stored.size = size.bigger().value },
                                onDecrement: { stored.size = size.smaller().value }).labelsHidden()
                    }
                }
            }
            Section {
                Picker("테마", selection: stored.$theme) {
                    ForEach(TerminalTheme.allCases, id: \.self) { Text($0.label).tag($0.rawValue) }
                }
                Toggle("기본 글자 색 직접 정하기", isOn: Binding(get: { stored.customText }, set: { on in
                    if on {
                        stored.text = hexString(terminalTextColorStart(
                            stored: UserDefaults.standard.string(forKey: TerminalSettingsKey.text),
                            theme: TerminalTheme(stored: stored.theme), systemText: systemText))
                    }
                    stored.customText = on
                }))
                ColorPicker("기본 글자 색", selection: Binding(
                    get: { Color(nsColor: nsColor(rgb: rgbHex(stored.text) ?? 0xDCDCDC)) },
                    set: { stored.text = hexString(rgb(of: $0)) }), supportsOpacity: false)
                    .disabled(!stored.customText)
            } header: {
                Text("색")
            } footer: {
                Text("테마는 글자, 배경, ANSI 16색을 함께 정합니다. 기본 글자 색만 바꾸려면 직접 정하기를 켭니다. 직접 고른 색은 배경과 대비를 검사하지 않습니다.")
            }
            Section("미리보기") {
                TerminalPreview(look: stored.look)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// The system's text color in the settings window's appearance.
    private var systemText: UInt32 {
        var text: UInt32 = 0
        NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            text = rgb(of: Color(nsColor: .textColor))
        }
        return text
    }

    private func rgb(of color: Color) -> UInt32 {
        let c = NSColor(color).usingColorSpace(.sRGB) ?? .white
        func byte(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
        return byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent)
    }
}

/// A few lines as the terminal would draw them in the look, and the theme's sixteen colors.
private struct TerminalPreview: View {
    let look: TerminalLook
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = look.theme.palette(dark: scheme == .dark)
        let ground = look.theme.ground
        let text = (look.text ?? ground?.text).map { Color(nsColor: nsColor(rgb: $0)) } ?? Color(nsColor: .textColor)
        func ansi(_ i: Int) -> Color { Color(nsColor: nsColor(rgb: palette[i])) }
        return VStack(alignment: .leading, spacing: 2) {
            Text("~/work $ git status").foregroundStyle(text)
            Text("수정함: ").foregroundStyle(text) + Text("src/main.swift").foregroundStyle(ansi(1))
            Text("새 파일: ").foregroundStyle(text) + Text("docs/guide.md").foregroundStyle(ansi(2))
            HStack(spacing: 4) {
                ForEach(0..<16, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 2).fill(ansi(i)).frame(width: 14, height: 14)
                        .overlay(RoundedRectangle(cornerRadius: 2).strokeBorder(.separator))
                }
            }
            .padding(.top, 4)
            .accessibilityHidden(true)
        }
        .font(Font(look.font))
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ground.map { Color(nsColor: nsColor(rgb: $0.background)) } ?? Color(nsColor: .textBackgroundColor),
                    in: .rect(cornerRadius: 6))
    }
}
