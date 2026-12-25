import AppKit
@testable import SwiftTerm
import Testing
@testable import TowerApp
@testable import TowerCore
import TowerTestSupport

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
    #expect(!terminal.takesKey(in: window, pane: 1, mods: [], code: 0, key: nil), "with no worker pane to zoom, the key goes on to the program")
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

/// A terminal in a window, whose program writes every byte it reads to a file: no line editing of the tty's own.
@MainActor private final class RawProgram {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
    let terminal = AttachTerminalView(frame: NSRect(x: 100, y: 0, width: 300, height: 300))
    private let dir = FileManager.default.temporaryDirectory.appending(path: "tower-keys-\(UUID().uuidString)").path

    init() async throws {
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(terminal)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // `ready` once the tty is raw
        terminal.startProcess(executable: "/bin/sh", args: ["-c", "stty raw -echo; : > ready; exec cat > read"], currentDirectory: dir)
        try await wait("the program reads raw") { FileManager.default.fileExists(atPath: dir + "/ready") && FileManager.default.fileExists(atPath: dir + "/read") }
    }

    func end() {
        terminal.terminate()
        try? FileManager.default.removeItem(atPath: dir)
    }

    var read: String { String(decoding: FileManager.default.contents(atPath: dir + "/read") ?? Data(), as: UTF8.self) }

    func press(_ code: UInt16, _ mods: NSEvent.ModifierFlags = .command, key: String? = nil) -> Bool {
        terminal.takesKey(in: window, pane: nil, mods: mods, code: code, key: key)
    }
}

/// Steps aside while it waits: the other tests' turns on the main actor go on.
@MainActor private func wait(_ what: String, _ done: () -> Bool) async throws {
    let end = Date().addingTimeInterval(testPatience)
    while !done() && Date() < end { try await Task.sleep(for: .milliseconds(20)) }
    #expect(done(), "timed out: \(what)")
}

/// ⌘← and ⌘→ pressed with the keyboard in the terminal: the terminal takes the key and its program reads Ctrl-A or
/// Ctrl-E. With the keyboard elsewhere in the window the key is not the terminal's, and the program reads nothing.
@MainActor @Test func theTerminalTakesCommandLeftAndRightAndItsProgramReadsTheLinesStartAndEnd() async throws {
    let program = try await RawProgram()
    defer { program.end() }
    let sidebar = NSTableView(frame: NSRect(x: 0, y: 0, width: 100, height: 300))
    program.window.contentView?.addSubview(sidebar)

    #expect(program.window.makeFirstResponder(sidebar))
    #expect(!program.press(123) && !program.press(124), "the sidebar has the keyboard")
    #expect(program.window.makeFirstResponder(program.terminal))
    #expect(!program.press(123, [.command, .option]), "⌥⌘← is the task board's")
    #expect(program.press(123))
    try await wait("Ctrl-A is read") { program.read == "\u{01}" }
    #expect(program.press(124))
    try await wait("Ctrl-E is read, and nothing from the keys that were not the terminal's") { program.read == "\u{01}\u{05}" }
}

/// A key the terminal acts on at once never reaches the input method, which would have ended the syllable first.
@MainActor @Test func theSyllableBeingComposedIsReadBeforeTheKeyPressedOverIt() async throws {
    let program = try await RawProgram()
    defer { program.end() }
    let pasteboard = NSPasteboard(name: .init("local.control-tower.tests.\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    pasteboard.put("붙임")
    program.terminal.selectionPasteboard = pasteboard
    #expect(program.window.makeFirstResponder(program.terminal))
    let none = NSRange(location: NSNotFound, length: 0)
    var expected = ""
    let keys: [(code: UInt16, mods: NSEvent.ModifierFlags, key: String?, reads: String)] =
        [(53, [], nil, "\u{1b}"), (123, .command, nil, "\u{01}"), (124, .command, nil, "\u{05}"), (9, .command, "v", "붙임")]
    for k in keys {
        program.terminal.insertText("안", replacementRange: none)
        // input methods mark with an attributed string
        program.terminal.setMarkedText(NSAttributedString(string: "녕"), selectedRange: NSRange(location: 1, length: 0), replacementRange: none)
        #expect(program.press(k.code, k.mods, key: k.key))
        #expect(!program.terminal.hasMarkedText())
        expected += "안녕" + k.reads
        try await wait("the syllable, then the key \(k.code)") { program.read.count >= expected.count }
        #expect(program.read == expected)
    }
}

/// Stands in for tmux: the client stays until its terminal goes, `list-panes` prints `panes`, and any other command is
/// written to `log`. With `refuse` there, or no `panes`, the command ends as tmux's do for a pane that is gone. The
/// client is still starting: the app's own session is not there to list.
private struct FakeTmux {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-tmux-\(UUID().uuidString)").path
    var command: [String] { ["/bin/sh", dir + "/tmux"] }
    var log: String { (try? String(contentsOfFile: dir + "/log", encoding: .utf8)) ?? "" }

    init() throws {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try """
            cd "$(dirname "$0")"
            gone() { echo "can't find pane: %9" >&2; exit 1; }
            case "$1" in
              -u) exec cat ;;
              list-panes) case "$3" in ct-*) gone ;; esac; cat panes 2>/dev/null || gone ;;
              *) echo "$*" >> log; [ ! -e refuse ] || gone ;;
            esac
            """.write(toFile: dir + "/tmux", atomically: true, encoding: .utf8)
    }

    func refuse() throws { try "".write(toFile: dir + "/refuse", atomically: true, encoding: .utf8) }

    func panes(_ ids: String...) throws {
        let layout = "x,80x24,0,0[" + ids.enumerated().map { "80x5,0,\($0.offset * 6),\($0.element.dropFirst())" }.joined(separator: ",") + "]"
        try ids.map { "\($0)\tw\t\(layout)\n" }.joined().write(toFile: dir + "/panes", atomically: true, encoding: .utf8)
    }
}

/// A terminal attached through `tmux` to `target`.
@MainActor private final class Attached {
    let link = AttachLink(), view = AttachTerminalView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
    let session: AttachSession
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)

    init(_ target: AttachTarget, tmux: FakeTmux) {
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        session = AttachSession(link: link, tmux: tmux.command)
        session.start(in: view, target)
    }

    func f(_ n: Int) -> Bool { view.takesKey(in: window, pane: n - 1, mods: [], code: 0, key: nil) }
}

private let wholeTeam = AttachTarget(session: "team", window: "@0", pane: nil, othersAttached: false, zoom: false)
private let workerPane = AttachTarget(session: "team", window: "@0", pane: "%1", othersAttached: false, zoom: true)
private let singleSession = AttachTarget(session: "team", window: "@0", pane: nil, othersAttached: false)

@MainActor @Test func onlyATeamsOrAWorkersScreenTakesTheFKeys() throws {
    let tmux = try FakeTmux()
    defer { try? FileManager.default.removeItem(atPath: tmux.dir) }
    try tmux.panes("%0", "%1")
    let a = Attached(singleSession, tmux: tmux)
    defer { a.session.stop(a.view) }
    #expect(!a.f(1), "a single session's program has its own F keys")
    a.session.update(in: a.view, workerPane)
    #expect(a.f(1))
    a.session.update(in: a.view, wholeTeam)
    #expect(a.f(1))
    a.session.update(in: a.view, singleSession)
    #expect(!a.f(1))
}

/// Left as it was, the terminal would go on showing another worker as if it were the one picked.
@MainActor @Test func aPaneThatCannotBeShownIsSaid() async throws {
    let tmux = try FakeTmux()
    defer { try? FileManager.default.removeItem(atPath: tmux.dir) }
    try tmux.refuse()
    func fails(_ what: String, from target: AttachTarget = wholeTeam, _ act: (Attached) -> Void) async throws {
        let a = Attached(target, tmux: tmux)
        defer { a.session.stop(a.view) }
        a.link.picked = { Issue.record("\(what): \($0) was not shown") }
        act(a)
        try await wait(what) { a.link.gone?.contains("can't find pane: %9") == true }
    }
    try await fails("another worker picked") { $0.session.update(in: $0.view, workerPane) }
    try await fails("the shown worker picked again", from: workerPane) { $0.session.reapply(0); $0.session.reapply(1) }
    try tmux.panes("%0", "%1")
    try await fails("F2") { _ = $0.f(2) }
}

@MainActor @Test func anFKeyThatReadsNoPanesIsSaidAndOnePastTheLastPaneDoesNothing() async throws {
    let tmux = try FakeTmux()
    defer { try? FileManager.default.removeItem(atPath: tmux.dir) }
    let a = Attached(wholeTeam, tmux: tmux)
    defer { a.session.stop(a.view) }
    #expect(a.f(1))
    try await wait("tmux gave no panes") { a.link.gone != nil }
    a.link.gone = nil
    try tmux.panes("%0", "%1")
    var picked: [String] = []
    a.link.picked = { picked.append($0) }
    #expect(a.f(3) && a.f(2))
    try await wait("F2 shows the second pane") { picked == ["%1"] }
    #expect(a.link.gone == nil && !tmux.log.contains("%0"))
}

/// Under the editor the terminal is hidden, which stops its drawing. Its client and size stay for when it shows again.
@MainActor @Test func aCoveredTerminalIsHiddenWithoutTheKeyboardAndKeepsItsClientAndSize() async throws {
    let program = try await RawProgram()
    defer { program.end() }
    let terminal = program.terminal, field = NSTextField(frame: NSRect(x: 0, y: 0, width: 90, height: 20))
    program.window.contentView?.addSubview(field)
    terminal.nextKeyView = field
    #expect(program.window.makeFirstResponder(terminal))
    let size = terminal.withTerminal { [$0.cols, $0.rows] }

    terminal.covered = true
    try await wait("hidden") { terminal.isHidden }
    #expect(program.window.firstResponder === program.window, "what is typed next goes nowhere, the next field included")
    #expect(terminal.process.running && terminal.withTerminal { [$0.cols, $0.rows] } == size)
    terminal.setFrameSize(NSSize(width: 200, height: 200))
    #expect(terminal.withTerminal { [$0.cols, $0.rows] } != size, "it follows its place's size while hidden")

    terminal.covered = false
    #expect(!terminal.isHidden)
    terminal.covered = true
    terminal.covered = false
    await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }   // after the hop that hides
    #expect(!terminal.isHidden, "uncovered before it was hidden")
}

/// SwiftTerm draws nothing in a window nobody sees, which a test instance's windows are.
@MainActor @Test func onlyATestInstancesTerminalIsDrawnWhereNobodySeesIt() {
    func suspends(_ windows: TestInstanceWindows?) -> Bool {
        AttachTerminalView(frame: .zero, testInstance: windows).suspendsRenderingWhenNotVisible
    }
    #expect(suspends(nil))
    #expect(!suspends(TestInstanceWindows(env: ["TOWER_DRY_RUN": "/t/actions.log"])))
}
