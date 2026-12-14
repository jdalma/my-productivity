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

/// An F key pressed while the sidebar has the keyboard zooms the team's pane; an editor keeps its own F keys, and
/// another window's keys are not the terminal's.
@MainActor @Test func anFKeyZoomsThePaneWhileTheSidebarHasTheKeyboardButNotFromAnEditor() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    let terminal = AttachTerminalView(frame: NSRect(x: 100, y: 0, width: 300, height: 300))
    let sidebar = NSTableView(frame: NSRect(x: 0, y: 0, width: 100, height: 300))
    let editor = EditorPageView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    for view in [terminal, sidebar, editor] { window.contentView?.addSubview(view) }
    var zoomed: [Int] = []
    terminal.zoomPane = { zoomed.append($0) }
    func f(_ pane: Int?, in w: NSWindow?) -> Bool { terminal.takesKey(in: w, pane: pane, mods: [], code: 0, key: nil) }

    #expect(window.makeFirstResponder(sidebar))
    #expect(f(2, in: window) && zoomed == [2])
    #expect(!f(nil, in: window), "a key that is not an F key stays the sidebar's")
    #expect(!f(3, in: NSWindow()) && zoomed == [2])
    #expect(window.makeFirstResponder(editor))
    #expect(!f(4, in: window) && zoomed == [2])
}

/// ⌘← and ⌘→ in a terminal: the start and the end of the input line, as Ctrl-A and Ctrl-E, which a shell's line
/// editor and the input boxes of claude and codex all take. With another modifier the key is not the terminal's
/// (⌥⌘←, ⌥⌘→ move a task board's panel).
@Test func commandLeftAndRightAreTheLinesStartAndEnd() {
    #expect(lineEndKey(mods: .command, code: 123) == 0x01)
    #expect(lineEndKey(mods: .command, code: 124) == 0x05)
    #expect(lineEndKey(mods: [.command, .option], code: 123) == nil)
    #expect(lineEndKey(mods: [.command, .shift], code: 124) == nil)
    #expect(lineEndKey(mods: [], code: 123) == nil, "a plain arrow is the terminal's own")
    #expect(lineEndKey(mods: .command, code: 126) == nil, "⌘↑")
}
