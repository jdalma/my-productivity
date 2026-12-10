import AppKit
import Testing
@testable import TowerApp

@MainActor @Test func theTerminalsChildRunsOutsideTmuxAsXterm() {
    let env = AttachSession.environment(["TMUX": "/x,1,0", "TMUX_PANE": "%1", "TERM": "dumb", "HOME": "/h"])
    #expect(Set(env) == ["TERM=xterm-256color", "HOME=/h", "LANG=ko_KR.UTF-8"])
    #expect(AttachSession.environment(["LANG": "en_US.UTF-8"]).contains("LANG=en_US.UTF-8"))
}

@Test(.enabled(if: NSFont(name: "D2Coding", size: 13) != nil))
func theTerminalDrawsInD2CodingAtTheSizeItIsGiven() {
    let font = terminalFont(ofSize: 17)
    #expect(font.familyName == "D2Coding")
    #expect(font.pointSize == 17)
}

@Test func withoutTheFontTheTerminalDrawsInTheSystemMonospacedFont() {
    #expect(terminalFont(ofSize: 17, named: "No Such Font") == .monospacedSystemFont(ofSize: 17, weight: .regular))
}

@Test func f1ToF12AreThePaneNumbersAndOtherKeysAreNot() throws {
    func number(_ key: String, _ mods: NSEvent.ModifierFlags = []) throws -> Int? {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods.union(.function),
                                                  timestamp: 0, windowNumber: 0, context: nil, characters: key,
                                                  charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
        return paneNumber(of: event)
    }
    #expect(try number("\u{F704}") == 0)
    #expect(try number("\u{F70F}") == 11)
    #expect(try number("\u{F710}") == nil, "F13 goes to the terminal")
    #expect(try number("\u{F704}", .shift) == nil)
    #expect(try number("a") == nil)
}
