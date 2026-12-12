import AppKit
import Testing
import WebKit
@testable import TowerApp

// Who takes a shortcut both the app and the editor know (G4 I8, T14 §5): the app's menu acts
// only when the key is the app's for the focus it comes from.

@Test func theEditorKeepsItsOwnKeysAndLeavesTheWindowsToTheApp() {
    for key in [SharedKey.find, .searchK, .escape, .back, .forward, .openDiff, .undo, .commandPalette] {
        #expect(keyConsumer(key, focus: .editor) == .editor, "\(key)")
    }
    for key in [SharedKey.close, .fontBigger, .fontSmaller, .fontReset] {
        #expect(keyConsumer(key, focus: .editor) == .app, "\(key)")
    }
}

@Test func elsewhereEveryKeyIsTheApps() {
    for key in SharedKey.allCases { #expect(keyConsumer(key, focus: .other) == .app, "\(key)") }
}

@Test func aTerminalLeavesEverySharedKeyToTheApp() {
    // the terminal has no find of its own: ⌘F there is the window's search
    for key in SharedKey.allCases { #expect(keyConsumer(key, focus: .terminal) == .app, "\(key)") }
}

@MainActor @Test func theFocusIsTheTerminalForAnAttachedTerminalView() {
    #expect(KeyFocus(responder: AttachTerminalView(frame: .zero)) == .terminal)
}

@MainActor @Test func theFocusIsTheEditorForTheWebViewAndAnythingInsideIt() {
    let web = EditorPageView(frame: .zero, configuration: WKWebViewConfiguration())
    let inside = NSView()
    web.addSubview(inside)
    #expect(KeyFocus(responder: web) == .editor)
    #expect(KeyFocus(responder: inside) == .editor)
    #expect(KeyFocus(responder: NSView()) == .other)
    #expect(KeyFocus(responder: nil) == .other)
    #expect(KeyFocus(responder: NSWindow()) == .other)
}

/// F1 to F12 pick a worker's pane wherever the keyboard is in the window (the sidebar, a field, the terminal), but an
/// editor keeps them: Monaco's F1 command palette, F2 rename, F8 next problem and F12 go to definition.
@Test func theTerminalTakesFKeysUnlessAnEditorHasTheKeyboard() {
    #expect(terminalTakesPaneKeys(focus: .terminal))
    #expect(terminalTakesPaneKeys(focus: .other))
    #expect(!terminalTakesPaneKeys(focus: .editor))
}
