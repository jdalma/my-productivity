import Darwin
import Foundation
import os
import Testing
@testable import TowerCore
import TowerTestSupport

// The attach command against a real tmux server of its own, named by a socket in a temp folder: the user's server
// and teams are never touched. A pty stands in for the terminal view; it is made with openpty and handed to the
// client as its stdin and stdout, which is all a tmux client needs, and the process is the client itself, so a test
// can kill it the way a killed app would.

// TOWER_TEST_TMUX: another tmux to run these against (a newer one in a temp folder), the user's left as it is
let realTmux = ([ProcessInfo.processInfo.environment["TOWER_TEST_TMUX"]].compactMap { $0 }
    + ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"])
    .first { FileManager.default.isExecutableFile(atPath: $0) }

private struct Server {
    let socket: String
    var tmux: [String] { [realTmux!, "-S", socket] }

    @discardableResult
    func run(_ args: [String]) throws -> String {
        let r = try runCommand(tmux + args, timeout: 10, unset: ["TMUX", "TMUX_PANE"])
        #expect(r.status == 0, "\(args): \(r.stderr)")
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func sessions() -> [String] {
        let r = try? runCommand(tmux + ["-u", "list-sessions", "-F", "#{session_name}"], timeout: 10, unset: ["TMUX", "TMUX_PANE"])
        return r?.stdout.split(whereSeparator: \.isNewline).map(String.init) ?? []
    }

    func clients() -> [String] {
        let r = try? runCommand(tmux + ["-u", "list-clients", "-F", "#{client_session}"], timeout: 10, unset: ["TMUX", "TMUX_PANE"])
        return r?.stdout.split(whereSeparator: \.isNewline).map(String.init) ?? []
    }
}

/// The servers' folders, `<root>/tower-attach-<8 letters>`: `owner` with the pid of the test process that made the
/// folder, and the sockets of the servers the test started, `tmux.sock` there or further in.
private let serverRoot = "/tmp"

/// A new folder of this test process for its servers.
private func serverFolder() throws -> String {
    // a socket path is at most 104 bytes, which the per-user temp folder's long path overruns
    let dir = serverRoot + "/tower-attach-" + UUID().uuidString.prefix(8)
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try Data("\(getpid())".utf8).write(to: URL(fileURLWithPath: dir + "/owner"))
    return dir
}

/// What is at `path` itself: a link is a link, whatever it names.
private func kind(of path: String) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
}

/// Ends each server whose socket is `tmux.sock` in `dir` or further in, by that socket. A link of that name is no
/// socket of this folder's: the server it names is someone else's.
private func endServers(in dir: String) {
    let sockets = [dir + "/tmux.sock"] + (FileManager.default.subpaths(atPath: dir) ?? [])
        .filter { ($0 as NSString).lastPathComponent == "tmux.sock" && $0 != "tmux.sock" }.map { dir + "/" + $0 }
    for socket in sockets where kind(of: socket) == .typeSocket {
        _ = try? runCommand(Server(socket: socket).tmux + ["kill-server"], timeout: 10, unset: ["TMUX", "TMUX_PANE"])
    }
}

/// Takes down what a run that was cut short left: under `root`, each folder whose owner is no longer running, with
/// every server in it. One it could not remove whole keeps its `owner` and is not among those returned. A run's clean-up is in a `defer`, which a killed process never gets to. Another run that goes now
/// (another worker's, a review's copy) has its owner running and is left; so is a folder with no `owner`, which an
/// older version of these tests may be using. Returns the folders it removed.
@discardableResult
private func sweepLeftServers(under root: String = serverRoot,
                              remove: (String) throws -> Void = { try FileManager.default.removeItem(atPath: $0) }) -> [String] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
    return names.filter { $0.hasPrefix("tower-attach-") }.map { root + "/" + $0 }.filter { dir in
        // a folder itself: a link of that name is none of these tests' folders, and what it names is left
        guard kind(of: dir) == .typeDirectory else { return false }
        guard let owner = (try? String(contentsOfFile: dir + "/owner", encoding: .utf8)).flatMap({ pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
              owner > 0, kill(owner, 0) != 0, errno == ESRCH else { return false }
        // only this folder's servers, by their sockets
        endServers(in: dir)
        return removeLeft(dir, remove: remove)
    }
}

/// Removes a cut run's folder, `owner` last: a folder that could not be emptied is still a cut run's, and the next
/// run tries again. A folder in it that a test left taking no change is opened first.
private func removeLeft(_ dir: String, remove: (String) throws -> Void) -> Bool {
    let fm = FileManager.default
    for sub in fm.subpaths(atPath: dir) ?? [] {
        // a folder itself, never a link to one: what a link names is not this folder's, and its permissions stay
        if kind(of: dir + "/" + sub) == .typeDirectory {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/" + sub)
        }
    }
    let rest = ((try? fm.contentsOfDirectory(atPath: dir)) ?? []).filter { $0 != "owner" }
    let emptied = rest.map { (try? remove(dir + "/" + $0)) != nil }.allSatisfy { $0 }
    return emptied && (try? remove(dir)) != nil
}

/// Once in a test process, before its first server.
private let leftServersSwept: Void = { sweepLeftServers() }()

/// A server with session `team`: one window, three panes running `sh`, whose ids are %0 %1 %2.
private func withServer(_ body: (Server) throws -> Void) throws {
    _ = leftServersSwept
    let dir = try serverFolder()
    let server = Server(socket: dir + "/tmux.sock")
    defer {
        _ = try? runCommand(server.tmux + ["kill-server"], timeout: 10, unset: ["TMUX", "TMUX_PANE"])
        try? FileManager.default.removeItem(atPath: dir)
    }
    try server.run(["-f", "/dev/null", "new-session", "-d", "-s", "team", "-x", "120", "-y", "40", "sh"])
    try server.run(["split-window", "-t", "team", "sh"])
    try server.run(["split-window", "-t", "team", "sh"])
    try body(server)
}

private final class Pty {
    let process = Process()
    let master: Int32
    private let reader: FileHandle
    private var ended = false
    private let output = OSAllocatedUnfairLock(initialState: Data())
    /// What the client has written to its terminal.
    var screen: String { String(decoding: output.withLock { $0 }, as: UTF8.self) }

    init(_ argv: [String], cols: UInt16, rows: UInt16) throws {
        var m: Int32 = 0, s: Int32 = 0
        var size = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&m, &s, nil, nil, &size) == 0 else { throw CommandError(description: "openpty failed") }
        master = m
        let slave = FileHandle(fileDescriptor: s, closeOnDealloc: true)
        process.executableURL = URL(fileURLWithPath: argv[0])
        process.arguments = Array(argv.dropFirst())
        var env = ProcessInfo.processInfo.environment
        env["TMUX"] = nil
        env["TERM"] = "xterm-256color"
        env["LANG"] = "en_US.UTF-8"
        process.environment = env
        process.standardInput = slave
        process.standardOutput = slave
        process.standardError = slave
        try process.run()
        // read all along: a full pty would stop the client
        reader = FileHandle(fileDescriptor: m, closeOnDealloc: false)
        reader.readabilityHandler = { [output] handle in
            let data = handle.availableData
            output.withLock { $0 += data }
        }
    }

    func type(_ text: String) { _ = text.withCString { write(master, $0, strlen($0)) } }
    func kill9() { kill(process.processIdentifier, SIGKILL) }

    func end() {
        guard !ended else { return }
        ended = true
        // The client ends when its terminal does. A SIGTERM from here may never reach it: a test process can
        // leave SIGTERM blocked, and a child inherits that.
        reader.readabilityHandler = nil
        close(master)
        let deadline = Date().addingTimeInterval(3)
        while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { kill9() }
        process.waitUntilExit()
    }
}

private func eventually(_ what: String, _ done: () throws -> Bool) rethrows {
    let end = Date().addingTimeInterval(testPatience)
    while Date() < end {
        if try done() { return }
        Thread.sleep(forTimeInterval: 0.05)
    }
    Issue.record("timed out: \(what)")
}

private let team = AttachTarget(session: "team", window: "@0", pane: nil, othersAttached: false)

@Test(.enabled(if: realTmux != nil))
func theAppsClientIsAttachedThroughItsOwnSessionAndLeavesNothingBehind() throws {
    try withServer { server in
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        #expect(Set(server.sessions()) == ["team", "team-ct"])
        try eventually("the window is drawn") { pty.screen.contains("\u{1b}[?1049h") }
        #expect(!pty.screen.contains("@control-tower"), "what the attach command asks tmux is not on the screen")
        pty.end()
        try eventually("team-ct is gone") { server.sessions() == ["team"] }
    }
}

@Test(.enabled(if: realTmux != nil))
func aKilledAppLeavesNoSessionOfItsOwn() throws {
    try withServer { server in
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        pty.kill9()
        try eventually("team-ct is gone") { server.sessions() == ["team"] }
    }
}

enum SessionEnd: CaseIterable { case exits, killPane, killWindow, killSession, killAppsSession, appLeaves }

/// No Hangul: `Process` hands it over taken apart.
@Test(.enabled(if: realTmux != nil), arguments: ["my-team-x", "app", "日誌 x"], SessionEnd.allCases)
func aSessionThatEndsWhileTheAppShowsItLeavesTheOthersRunning(name: String, end: SessionEnd) throws {
    try withServer { server in
        try server.run(["-u", "new-session", "-d", "-s", name, "cat"])
        let ids = try server.run(["list-panes", "-t", "=\(name):", "-F", "#{window_id} #{pane_id}"]).split(separator: " ").map(String.init)
        let shown = AttachTarget(session: name, window: ids[0], pane: nil, othersAttached: false)
        let pty = try Pty(attachCommand(shown, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the app is attached") { server.clients() == [shown.groupName] }
        switch end {
        case .exits: pty.type("\u{04}")
        case .killPane: try server.run(["kill-pane", "-t", ids[1]])
        case .killWindow: try server.run(["kill-window", "-t", ids[0]])
        case .killSession:
            try server.run(["-u", "kill-session", "-t", "=" + name])
            #expect(Set(server.sessions()) == ["team", shown.groupName], "the app shows it until it leaves")
            pty.end()
        case .killAppsSession: try server.run(["-u", "kill-session", "-t", "=" + shown.groupName])
        case .appLeaves: pty.end()
        }
        let left: Set = [.killAppsSession, .appLeaves].contains(end) ? ["team", name] : ["team"]
        try eventually("the session or the server is gone") { server.sessions().isEmpty || Set(server.sessions()) == left }
        #expect(Set(server.sessions()) == left)
    }
}

/// The app sends a window picked while the client starts once the client has drawn (`AttachTerminalView.clientDrew`):
/// on the alternate screen, or with the mouse on where the user's terminal-overrides keep that screen from tmux.
@Test(.enabled(if: realTmux != nil), arguments: [nil, "xterm*:smcup@:rmcup@"])
func aWindowPickedIsShownOnceTheClientHasDrawn(overrides: String?) throws {
    try withServer { server in
        if let overrides { try server.run(["set-option", "-ga", "terminal-overrides", "," + overrides]) }
        var other = team
        (other.window, other.pane) = (try server.run(["new-window", "-d", "-P", "-F", "#{window_id}", "-t", "team", "sh"]), nil)
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        let drawn = overrides == nil ? "\u{1b}[?1049h" : "\u{1b}[?1006h"
        let end = Date().addingTimeInterval(testPatience)
        while !pty.screen.contains(drawn), Date() < end {}   // no pause: the window is asked for as soon as it has
        for c in try #require(followCommands(from: team, to: other, tmux: server.tmux)) {
            let r = try runCommand(c, timeout: 10, unset: ["TMUX", "TMUX_PANE"])
            #expect(r.status == 0, "\(r.stderr)")
        }
        #expect(try server.run(["display-message", "-p", "-t", "team-ct", "#{window_id}"]) == other.window)
        #expect(overrides == nil || !pty.screen.contains("\u{1b}[?1049h"))
    }
}

/// Attached to the window all the same, the client would show another worker's pane as if it were the one asked for.
@Test(.enabled(if: realTmux != nil))
func aPaneOrWindowThatIsGoneIsNotAttachedTo() throws {
    try withServer { server in
        var pane = team, window = team
        pane.pane = "%99"
        window.window = "@99"
        for gone in [pane, window] {
            let pty = try Pty(attachCommand(gone, tmux: server.tmux), cols: 120, rows: 40)
            defer { pty.end() }
            try eventually("the client ends or attaches") { !pty.process.isRunning || server.clients() == ["team-ct"] }
            #expect(!pty.process.isRunning && pty.process.terminationStatus == 1, "\(gone.pane ?? gone.window)")
        }
        #expect(server.sessions() == ["team"])
    }
}

@Test(.enabled(if: realTmux != nil))
func whatIsTypedGoesToTheWorkersPane() throws {
    try withServer { server in
        var worker = team
        worker.pane = "%2"
        let pty = try Pty(attachCommand(worker, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        pty.type("echo t111-ok\r")
        try eventually("the typed line is in %2") { try server.run(["capture-pane", "-p", "-t", "%2"]).contains("t111-ok") }
        #expect(!(try server.run(["capture-pane", "-p", "-t", "%0"]).contains("t111-ok")))
    }
}

@Test(.enabled(if: realTmux != nil))
func anotherPaneOfTheSameGroupIsSelectedFromOutsideTheClient() throws {
    try withServer { server in
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        try server.run(selectPaneCommand("%1", tmux: []))
        #expect(try server.run(["display-message", "-p", "-t", "team-ct", "#{pane_id}"]) == "%1")
    }
}

@Test(.enabled(if: realTmux != nil))
func anAppClientThatIgnoresSizeLeavesTheOtherClientsWindowAsItIs() throws {
    try withServer { server in
        let other = try Pty(server.tmux + ["-u", "attach", "-t", "team"], cols: 100, rows: 30)
        defer { other.end() }
        try eventually("the other client is on team") { server.clients() == ["team"] }
        let size = { try server.run(["display-message", "-p", "-t", "team:@0", "#{window_width}x#{window_height}"]) }
        try eventually("the window has the other client's size") { try size() == "100x29" }

        var ignoring = team
        ignoring.othersAttached = true
        let app = try Pty(attachCommand(ignoring, tmux: server.tmux), cols: 150, rows: 45)
        defer { app.end() }
        try eventually("the app is attached") { server.clients().contains("team-ct") }
        // the app asks tmux for its own size, as it does when it types
        app.type(" ")
        Thread.sleep(forTimeInterval: 0.5)
        #expect(try size() == "100x29")
    }
}

@Test(.enabled(if: realTmux != nil))
func anAppClientThatDoesNotIgnoreSizeSetsTheWindowSize() throws {
    try withServer { server in
        let other = try Pty(server.tmux + ["-u", "attach", "-t", "team"], cols: 100, rows: 30)
        defer { other.end() }
        try eventually("the other client is on team") { server.clients() == ["team"] }

        let app = try Pty(attachCommand(team, tmux: server.tmux), cols: 150, rows: 45)
        defer { app.end() }
        try eventually("the window takes the app's size") {
            try server.run(["display-message", "-p", "-t", "team:@0", "#{window_width}x#{window_height}"]) == "150x45"
        }
    }
}

@Test(.enabled(if: realTmux != nil))
func theSizeCommandSwitchesIgnoreSizeOnAnAttachedClient() throws {
    try withServer { server in
        let app = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { app.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        let tty = try #require(appClientTTY(group: "team-ct", tmux: server.tmux))
        let flags = { try server.run(["list-clients", "-t", "team-ct", "-F", "#{client_flags}"]) }
        try server.run(sizeCommand(clientTTY: tty, ignore: true, tmux: []))
        #expect(try flags().contains("ignore-size"))
        try server.run(sizeCommand(clientTTY: tty, ignore: false, tmux: []))
        #expect(!(try flags().contains("ignore-size")))
    }
}

@Test(.enabled(if: realTmux != nil))
func aStaleSessionOfTheAppIsFoundByTheFormatTheAppReads() throws {
    try withServer { server in
        for left in ["ct-team", "team-ct"] { try server.run(["new-session", "-d", "-t", "team", "-s", left]) }
        #expect(readStaleGroupSessions(tmux: server.tmux) == ["ct-team"], "an older version's; without the mark team-ct is the user's")
        for left in ["ct-team", "team-ct"] { try server.run(["kill-session", "-t", "=" + left]) }
        let app = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { app.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        #expect(readStaleGroupSessions(tmux: server.tmux).isEmpty, "a session with a client is in use")
        try server.run(["set-option", "-t", "team-ct", "destroy-unattached", "off"])
        app.end()
        try eventually("nobody is on team-ct") { server.clients().isEmpty }
        #expect(readStaleGroupSessions(tmux: server.tmux) == ["team-ct"])
        try server.run(["new-session", "-d", "-s", "mine", "cat"])
        try server.run(["new-session", "-d", "-s", "mine-ct", "cat"])
        try server.run(["set-option", "-g", "@control-tower", "1"])
        #expect(readStaleGroupSessions(tmux: server.tmux) == ["team-ct"], "a format reads the user's global option for a session without its own")
    }
}

enum UsersSession: CaseIterable { case apart, linked, grouped }

@Test(.enabled(if: realTmux != nil), arguments: UsersSession.allCases)
func aSessionOfTheUsersThatHasTheNameOfTheAppsIsNotAttachedToAndStays(kind: UsersSession) throws {
    try withServer { server in
        switch kind {
        case .apart: try server.run(["new-session", "-d", "-s", team.groupName, "cat"])
        case .linked:
            try server.run(["new-session", "-d", "-s", team.groupName, "cat"])
            try server.run(["link-window", "-s", team.window, "-t", "=\(team.groupName):5"])
        case .grouped: try server.run(["new-session", "-d", "-t", "team", "-s", team.groupName])
        }
        let panes = { try server.run(["list-panes", "-a", "-F", "#{session_name} #{window_id} #{pane_id} #{pane_pid} #{pane_dead}"]) }
        let before = try panes()
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client ends or attaches") { !pty.process.isRunning || !server.clients().isEmpty }
        #expect(!pty.process.isRunning && pty.process.terminationStatus == 1)
        pty.end()
        try eventually("no client is left") { server.clients().isEmpty }
        #expect(try panes() == before)
        #expect(try server.run(["show-options", "-t", team.groupName]).isEmpty)
        #expect(readStaleGroupSessions(tmux: server.tmux).isEmpty)
    }
}

@Test(.enabled(if: realTmux != nil))
func theBoardReadsAUsersSessionThatSharesAWindowAndNotTheAppsOwn() throws {
    try withServer { server in
        try server.run(["new-session", "-d", "-s", "user", "cat"])
        try server.run(["new-session", "-d", "-s", "team-ct", "cat"])
        try server.run(["link-window", "-s", "@0", "-t", "=team-ct:5"])
        let user = AttachTarget(session: "user", window: "@1", pane: nil, othersAttached: false)
        let app = try Pty(attachCommand(user, tmux: server.tmux), cols: 120, rows: 40)
        defer { app.end() }
        try eventually("the app is attached") { server.clients() == ["user-ct"] }
        let panes = try #require(listPanes(tmux: server.tmux))
        #expect(Set(panes.map { "\($0.session) \($0.pane)" })
            == ["team %0", "team %1", "team %2", "team-ct %0", "team-ct %1", "team-ct %2", "team-ct %4", "user %3"])
        try server.run(["set-option", "-g", "@control-tower", "1"])
        #expect(Set(try #require(listPanes(tmux: server.tmux)).map(\.session)) == ["team", "team-ct", "user"])
    }
}

/// `format`: what tmux makes the name of. Attached twice: the second finds the app's session there.
@Test(.enabled(if: realTmux != nil), arguments: ["it's; a $x \"b\"", "a,b}c", "a#b", "C##Samples", "a####b", "a##{b}", "a#[b]", "a##[b]", "a\\b %H"])
func aSessionIsShownWhateverItsNameHolds(format: String) throws {
    try withServer { server in
        let window = try server.run(["new-session", "-d", "-P", "-F", "#{window_id}", "-s", format, "cat"])
        let name = try server.run(["display-message", "-p", "-t", window, "#{session_name}"])
        let shown = AttachTarget(session: name, window: window, pane: nil, othersAttached: false)
        let first = try Pty(attachCommand(shown, tmux: server.tmux), cols: 120, rows: 40)
        defer { first.end() }
        try eventually("the app is attached") { server.clients() == [shown.groupName] || !first.process.isRunning }
        let second = try Pty(attachCommand(shown, tmux: server.tmux), cols: 120, rows: 40)
        defer { second.end() }
        try eventually("both are attached") { server.clients().count == 2 || !second.process.isRunning }
        #expect(server.clients() == [shown.groupName, shown.groupName])
        for client in [first, second] { client.end() }
        try eventually("the app has left") { server.clients().isEmpty && !server.sessions().contains(shown.groupName) }
        #expect(Set(server.sessions()) == ["team", name])
    }
}

@Test(.enabled(if: realTmux != nil))
func aWindowOfAnotherSessionIsNotAttachedToAndLeavesNoSessionOfTheApps() throws {
    try withServer { server in
        let window = try server.run(["new-session", "-d", "-P", "-F", "#{window_id}", "-s", "elsewhere", "cat"])
        let moved = AttachTarget(session: "team", window: window, pane: nil, othersAttached: false)
        let pty = try Pty(attachCommand(moved, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client ends or attaches") { !pty.process.isRunning || !server.clients().isEmpty }
        #expect(!pty.process.isRunning)
        #expect(Set(server.sessions()) == ["team", "elsewhere"])
    }
}

@Test(.enabled(if: realTmux != nil))
func aSessionThatIsGoneIsNotAttachedAndLeavesNoSessionOfItsOwn() throws {
    try withServer { server in
        let gone = AttachTarget(session: "te", window: "@0", pane: nil, othersAttached: false)
        let pty = try Pty(attachCommand(gone, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client exits") { !pty.process.isRunning }
        #expect(server.sessions() == ["team"])
        pty.end()
        #expect(pty.process.terminationStatus != 0)
    }
}

@Test(.enabled(if: realTmux != nil))
func onlyTheAppsSessionTakesTheMouse() throws {
    try withServer { server in
        // off first, as tmux 3.8 has it on by default and 3.6 off: the app turning it on beyond its session would show
        try server.run(["set-option", "-g", "mouse", "off"])
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        #expect(try server.run(["show-options", "-v", "-t", "team-ct", "mouse"]) == "on")
        #expect(try server.run(["show-options", "-t", "team", "mouse"]).isEmpty, "team keeps the global value")
        #expect(try server.run(["show-options", "-gv", "mouse"]) == "off")
    }
}

@Test(.enabled(if: realTmux != nil))
func onlyTheAppsSessionHidesTheStatusBar() throws {
    try withServer { server in
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        #expect(try server.run(["show-options", "-v", "-t", "team-ct", "status"]) == "off")
        #expect(try server.run(["show-options", "-t", "team", "status"]).isEmpty, "team keeps the global value")
        #expect(try server.run(["show-options", "-gv", "status"]) == "on")
        // the line the status bar took goes to the window
        #expect(try server.run(["display-message", "-p", "-t", "team:@0", "#{window_height}"]) == "40")
    }
}

private func zoomed(_ server: Server) throws -> String {
    try server.run(["display-message", "-p", "-t", "team:@0", "#{window_zoomed_flag} #{pane_id}"])
}

@Test(.enabled(if: realTmux != nil))
func aClickOnAPaneInTheAppSelectsItAndTheWindowsLayoutStays() throws {
    try withServer { server in
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        #expect(try zoomed(server) == "0 %2")
        // where each pane is and how large: `window_layout` also says which pane is active (tmux 3.8), so it
        // changes with a selection that moves nothing
        let places = { try server.run(["list-panes", "-t", "team:@0", "-F", "#{pane_id} #{pane_left},#{pane_top} #{pane_width}x#{pane_height}"]) }
        let before = try places()
        #expect(before.split(separator: "\n").count == 3)
        pty.type("\u{1b}[<0;5;2M\u{1b}[<0;5;2m")   // a left click on the top pane, %0
        try eventually("%0 is selected, not zoomed") { try zoomed(server) == "0 %0" }
        #expect(try places() == before)
        #expect(try server.run(["show-hooks", "-t", "team-ct"]).isEmpty, "the app's session has no hook")
        #expect(try server.run(["show-hooks", "-t", "team"]).isEmpty, "team keeps its hooks")
        try server.run(zoomPaneCommand("%1", tmux: []))
        #expect(try zoomed(server) == "1 %1", "F1 to F12 and a worker's line still zoom")
    }
}

/// The app's session of a version that zoomed a clicked pane with a hook lives on while a client is attached: the
/// next attach takes the hook away.
@Test(.enabled(if: realTmux != nil))
func attachingAgainTakesAwayTheHookAnOlderVersionSet() throws {
    try withServer { server in
        let first = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { first.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        try server.run(["set-hook", "-t", "team-ct", "after-select-pane",
                        "if-shell -F '#{?mouse_pane,#{?window_zoomed_flag,0,1},0}' 'resize-pane -Z'"])
        #expect(try server.run(["show-hooks", "-t", "team-ct"]).contains("after-select-pane"))
        let second = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { second.end() }
        try eventually("the hook is gone") { try server.run(["show-hooks", "-t", "team-ct"]).isEmpty }
        second.type("\u{1b}[<0;5;2M\u{1b}[<0;5;2m")
        try eventually("%0 is selected, not zoomed") { try zoomed(server) == "0 %0" }
    }
}

@Test(.enabled(if: realTmux != nil))
func aNumberedPaneIsZoomedFromOutsideTheClient() throws {
    try withServer { server in
        let pty = try Pty(attachCommand(team, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        for p in ["%1", "%2"] { try server.run(["set-option", "-p", "-t", p, "@worker_name", "w" + p]) }
        let panes = numberedPanes(try server.run(["list-panes", "-t", "team-ct:@0", "-F", numberedPanesFormat]))
        try #require(panes == ["%1", "%2"], "the panes are stacked and %0 has no worker name")
        try server.run(zoomPaneCommand(panes[1], tmux: []))
        #expect(try zoomed(server) == "1 %2")
        try server.run(zoomPaneCommand(panes[0], tmux: []))
        #expect(try zoomed(server) == "1 %1")
    }
}

@Test(.enabled(if: realTmux != nil))
func aPaneChosenOutsideTheAppIsNotZoomed() throws {
    try withServer { server in
        var worker = team
        worker.pane = "%1"
        let pty = try Pty(attachCommand(worker, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        #expect(try zoomed(server) == "0 %1", "the worker row's own pane is chosen, not zoomed")
        // tmux takes team-ct as the session of a pane named by its id, as my-team's select-pane does
        try server.run(selectPaneCommand("%0", tmux: []))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(try zoomed(server) == "0 %0")
    }
}

@Test(.enabled(if: realTmux != nil))
func aWorkersScreenZoomsItsPaneAndTheTeamsScreenShowsEveryPane() throws {
    try withServer { server in
        var worker = team
        worker.pane = "%1"
        worker.zoom = true
        let pty = try Pty(attachCommand(worker, tmux: server.tmux), cols: 120, rows: 40)
        try eventually("%1 is zoomed") { try zoomed(server) == "1 %1" }
        pty.end()
        try eventually("the client is gone") { server.clients().isEmpty }
        var whole = team
        whole.zoom = false
        let again = try Pty(attachCommand(whole, tmux: server.tmux), cols: 120, rows: 40)
        defer { again.end() }
        try eventually("every pane shows") { try zoomed(server) == "0 %1" }
    }
}

@Test(.enabled(if: realTmux != nil))
func aTeamsLinePickedAgainUndoesAZoomMadeSince() throws {
    try withServer { server in
        var whole = team
        whole.zoom = false
        let pty = try Pty(attachCommand(whole, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        try eventually("the client is on team-ct") { server.clients() == ["team-ct"] }
        try server.run(zoomPaneCommand("%0", tmux: []))   // as F1 in the terminal does
        #expect(try zoomed(server) == "1 %0")
        for c in zoomCommands(whole, tmux: server.tmux) { _ = try runCommand(c, timeout: 10, unset: ["TMUX", "TMUX_PANE"]) }
        #expect(try zoomed(server).hasPrefix("0 "))
    }
}

/// They name no session of the app's: F1 to F12 can come before its client is attached.
@Test(.enabled(if: realTmux != nil))
func showingTheWholeTeamNeedsNoAttachedClient() throws {
    try withServer { server in
        var whole = team
        whole.zoom = false
        var worker = team
        (worker.pane, worker.zoom) = ("%0", true)
        for commands in [zoomCommands(whole, tmux: server.tmux), try #require(followCommands(from: worker, to: whole, tmux: server.tmux))] {
            try server.run(zoomPaneCommand("%0", tmux: []))
            for c in commands {
                let r = try runCommand(c, timeout: 10, unset: ["TMUX", "TMUX_PANE"])
                #expect(r.status == 0, "\(r.stderr)")
            }
            #expect(try server.run(["display-message", "-p", "-t", "team", "#{window_zoomed_flag}"]) == "0")
        }
        try server.run(["set-option", "-p", "-t", "%1", "@worker_name", "w"])
        #expect(readNumberedPanes(window: whole.window, tmux: server.tmux) == ["%1"], "what F1 to F12 number")
    }
}

/// A session named in Hangul keeps its letters: tmux gets the name letter for letter from the app, so the session a
/// terminal made (`my-team start`) and the one the app names are the same.
@Test(.enabled(if: realTmux != nil))
func aHangulSessionNameReachesTmuxLetterForLetter() throws {
    try withServer { server in
        let name = "한글팀"
        try server.run(["new-session", "-d", "-s", name, "sh"])
        let listed = server.sessions().map { Array($0.unicodeScalars) }
        #expect(listed.contains(Array(name.unicodeScalars)), "\(listed)")
        // and the app finds the session by that name: `run` expects tmux to end with 0
        try server.run(["has-session", "-t", "=" + name])
    }
}

/// A run cut short leaves its servers: the next run takes down those whose test process is gone, and leaves the
/// servers of a process that still runs and the folders that name no owner.
@Test(.enabled(if: realTmux != nil))
func theServersOfARunCutShortAreTakenDownByTheNextRun() throws {
    // in a folder of this run's own: were the test cut short, the next run takes these servers down too
    let root = try serverFolder()
    defer {
        endServers(in: root)
        try? FileManager.default.removeItem(atPath: root)
    }
    // a process that has ended: its pid is no one's for the moment of the test
    let ended = DispatchSemaphore(value: 0)
    let gone = try startProgram("/usr/bin/true", [], env: [:], stdin: nil, stdout: nil, stderr: nil) { _ in ended.signal() }
    #expect(ended.wait(timeout: .now() + testPatience) == .success)
    func leftServer(_ name: String, owner: String?) throws -> Server {
        let dir = "\(root)/tower-attach-\(name)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let owner { try Data(owner.utf8).write(to: URL(fileURLWithPath: dir + "/owner")) }
        let server = Server(socket: dir + "/tmux.sock")
        try server.run(["-f", "/dev/null", "new-session", "-d", "-s", "team", "sh"])
        return server
    }
    let cut = try leftServer("cutshort", owner: "\(gone)")
    // a server the cut run had started further in (a test that keeps its servers in its own folder, as this one)
    let inner = Server(socket: "\(root)/tower-attach-cutshort/in/tmux.sock")
    try FileManager.default.createDirectory(atPath: "\(root)/tower-attach-cutshort/in", withIntermediateDirectories: true)
    try inner.run(["-f", "/dev/null", "new-session", "-d", "-s", "team", "sh"])
    // and a folder in it that takes no change, as the test-instance sweep's test makes: the cut run's folder goes all the same
    try FileManager.default.createDirectory(atPath: "\(root)/tower-attach-cutshort/t/locked", withIntermediateDirectories: true)
    try Data().write(to: URL(fileURLWithPath: "\(root)/tower-attach-cutshort/t/locked/file"))
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: "\(root)/tower-attach-cutshort/t/locked")
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(root)/tower-attach-cutshort/t/locked") }
    // and a link out of it: what the link names is not the cut run's, and stays as it is
    let outside = "\(root)/outside"
    try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
    try Data().write(to: URL(fileURLWithPath: outside + "/file"))
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: outside)
    try FileManager.default.createSymbolicLink(atPath: "\(root)/tower-attach-cutshort/link", withDestinationPath: outside)
    // a cut run's folder with a file the sweep fails to remove this time: it keeps its owner, for the next run
    let stuck = try leftServer("stuck001", owner: "\(gone)")
    let fixed = "\(root)/tower-attach-stuck001/fixed"
    try Data().write(to: URL(fileURLWithPath: fixed))
    struct NotNow: Error {}
    let failingOnce: (String) throws -> Void = { path in
        if path == fixed { throw NotNow() }
        try FileManager.default.removeItem(atPath: path)
    }
    let running = try leftServer("running1", owner: "\(getpid())")
    // in the cut run's folder, a link named as a socket to a running run's socket: that server is not the cut run's
    try FileManager.default.createDirectory(atPath: "\(root)/tower-attach-cutshort/l", withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: "\(root)/tower-attach-cutshort/l/tmux.sock", withDestinationPath: running.socket)
    // a link named as a cut run's folder, to a folder with a gone owner's name in it: not a folder of these tests
    let target = "\(root)/target"
    try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
    try Data("\(gone)".utf8).write(to: URL(fileURLWithPath: target + "/owner"))
    try Data().write(to: URL(fileURLWithPath: target + "/file"))
    try FileManager.default.createSymbolicLink(atPath: "\(root)/tower-attach-linked01", withDestinationPath: target)
    let unnamed = try leftServer("unnamed1", owner: nil)
    let unreadable = try leftServer("unread01", owner: "not a pid")

    #expect(sweepLeftServers(under: root, remove: failingOnce) == ["\(root)/tower-attach-cutshort"])
    #expect(cut.sessions().isEmpty && !FileManager.default.fileExists(atPath: "\(root)/tower-attach-cutshort"))
    #expect(inner.sessions().isEmpty, "the server further in went too")
    #expect(try FileManager.default.attributesOfItem(atPath: outside)[.posixPermissions] as? Int == 0o700)
    #expect(FileManager.default.fileExists(atPath: outside + "/file"), "the link went, not what it named")
    #expect(FileManager.default.fileExists(atPath: target + "/file") && FileManager.default.fileExists(atPath: target + "/owner"))
    #expect(stuck.sessions().isEmpty, "its server is down")
    #expect((try? String(contentsOfFile: "\(root)/tower-attach-stuck001/owner", encoding: .utf8)) == "\(gone)", "and it is still a cut run's folder")
    #expect(sweepLeftServers(under: root) == ["\(root)/tower-attach-stuck001"], "the next run takes it")
    for kept in [running, unnamed, unreadable] { #expect(kept.sessions() == ["team"]) }
}

/// test-instance.sh's own sweep, for a script that was killed: a folder whose script and app are both gone loses
/// its server and goes; one whose app still runs, whose script still runs, or that names no owner stays.
@Test(.enabled(if: realTmux != nil))
func whatAKilledTestInstanceLeftIsSweptByTheNextOne() throws {
    // in a folder of this run's own: were the test cut short, the next run takes these servers down too
    let own = try serverFolder()
    defer {
        endServers(in: own)
        try? FileManager.default.removeItem(atPath: own)
    }
    let root = own + "/t"
    let ended = DispatchSemaphore(value: 0)
    let gone = try startProgram("/usr/bin/true", [], env: [:], stdin: nil, stdout: nil, stderr: nil) { _ in ended.signal() }
    #expect(ended.wait(timeout: .now() + testPatience) == .success)
    let here = "\(getpid())"
    func left(_ name: String, owner: String?, app: String?) throws -> Server {
        let dir = "\(root)/ct-test.\(name)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let owner { try Data((owner + "\n").utf8).write(to: URL(fileURLWithPath: dir + "/owner")) }
        if let app { try Data((app + "\n").utf8).write(to: URL(fileURLWithPath: dir + "/app.pid")) }
        let server = Server(socket: dir + "/tmux.sock")
        try server.run(["-f", "/dev/null", "new-session", "-d", "-s", "team", "sh"])
        return server
    }
    let killed = try left("killed", owner: "\(gone)", app: "\(gone)")
    let early = try left("early", owner: "\(gone)", app: nil)   // killed before it started its app
    let kept = [
        try left("appruns", owner: "\(gone)", app: here),
        try left("running", owner: here, app: here),
        try left("unnamed", owner: nil, app: nil),
        try left("unread", owner: "not a pid", app: nil),
        try left("toolong", owner: "99999999999", app: nil),
        try left("starting", owner: "\(gone)", app: "starting"),   // killed between starting its app and noting the pid
    ]
    let script = URL(fileURLWithPath: #filePath).appending(path: "../../../scripts/test-instance/sweep.sh").standardizedFileURL.path
    // a killed run's folder that cannot be removed (a folder in it that takes no change), the last one the sweep
    // comes to: it stays, and the script that called the sweep starts all the same
    let locked = "\(root)/ct-test.zlocked"
    try FileManager.default.createDirectory(atPath: locked + "/kept", withIntermediateDirectories: true)
    try Data("\(gone)\n".utf8).write(to: URL(fileURLWithPath: locked + "/owner"))
    try Data().write(to: URL(fileURLWithPath: locked + "/kept/file"))
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked + "/kept")
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked + "/kept") }
    let r = try runCommand(["/bin/bash", script, root, try #require(realTmux)], timeout: 30)
    #expect(r.status == 0, "\(r.stderr)")
    #expect(FileManager.default.fileExists(atPath: locked + "/kept/file"))
    for gone in [killed, early] { #expect(gone.sessions().isEmpty) }
    let folders = try FileManager.default.contentsOfDirectory(atPath: root).sorted()
    #expect(folders == ["ct-test.appruns", "ct-test.running", "ct-test.starting", "ct-test.toolong", "ct-test.unnamed", "ct-test.unread", "ct-test.zlocked"])
    for server in kept { #expect(server.sessions() == ["team"]) }
}

// MARK: - resume

private func ended(in workspace: String) -> HistorySession {
    HistorySession(id: "0123456789", agent: .claude, title: "", workspace: workspace, branch: nil, createdAt: nil, updatedAt: "",
                   lastPrompt: nil, transcriptPath: "/t", live: false, resumeCommand: ["claude", "--resume", "0123456789"])
}

/// Resumes in a folder of `server`'s with `script` as claude, run with `path` as the app runs it.
private func resume(_ server: Server, name: String, script: String, path: String = "/usr/bin:/bin") throws -> String {
    let folder = (server.socket as NSString).deletingLastPathComponent + "/my #S app"
    try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    let claude = folder + "/claude"
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: URL(fileURLWithPath: claude))
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude)
    let argv = try #require(planResume(ended(in: folder), name: name, bins: [.claude: claude], tmux: server.tmux))
    let r = try runCommand(argv, timeout: 10, env: ["PATH": path], unset: ["TMUX", "TMUX_PANE"])
    #expect(r.status == 0, "\(r.stderr)")
    return folder
}

@Test(.enabled(if: realTmux != nil))
func aResumeRunsInTheWorkspaceWithTheAppsPathAndTheAppAttachesToIt() throws {
    try withServer { server in
        let folder = try resume(server, name: "claude-x", script: "echo \"$PWD|$PATH|$*\" > out; exec sleep 600",
                                         path: "/usr/bin:/bin:/home/.local/bin")
        guard case .running(let target)? = readResume("claude-x", tmux: server.tmux) else { Issue.record("not running"); return }
        eventually("the program ran") { FileManager.default.fileExists(atPath: folder + "/out") }
        try eventually("its line is written") {
            let line = try String(contentsOfFile: folder + "/out", encoding: .utf8).trimmed
            return line.hasSuffix("/my #S app|/usr/bin:/bin:/home/.local/bin|--resume 0123456789")
        }
        let pty = try Pty(attachCommand(target, tmux: server.tmux), cols: 120, rows: 40)
        defer { pty.end() }
        eventually("the app is attached") { server.clients() == ["claude-x-ct"] }
        #expect(readResume("claude-x", tmux: server.tmux) == .running(target), "the app's own session in the group changes nothing")
    }
}

@Test(.enabled(if: realTmux != nil))
func aFailedResumeKeepsItsReasonAndOneThatEndsWellLeavesNothing() throws {
    try withServer { server in
        _ = try resume(server, name: "bad", script: "echo 'No conversation found' >&2; exit 1")
        eventually("the reason is read") {
            if case .failed(let reason)? = readResume("bad", tmux: server.tmux) { reason.contains("No conversation found") } else { false }
        }
        _ = try resume(server, name: "good", script: "sleep 0.3; exit 0")
        eventually("the session is gone") { !server.sessions().contains("good") }
        #expect(readResume("good", tmux: server.tmux) == .ended)
    }
}

@Test(.enabled(if: realTmux != nil))
func aStartedSessionThatEndsInAnErrorLeavesNoPane() throws {
    try withServer { server in
        _ = try resume(server, name: "claude-x", script: "sleep 600; exit 1")
        try server.run(keepNoFailedPane("claude-x", tmux: []))
        try server.run(["send-keys", "-t", "=claude-x:", "C-c"])
        eventually("the session is gone") { server.sessions() == ["team"] }
    }
}

/// A tmux that does not answer in time says nothing about the resume: it is neither gone nor failed for no reason.
@Test(.enabled(if: realTmux != nil), arguments: ["list-panes", "capture-pane"])
func aTmuxThatDoesNotAnswerDoesNotEndAResume(slowCommand: String) throws {
    try withServer { server in
        _ = try resume(server, name: "bad", script: "echo 'No conversation found' >&2; exit 1")
        eventually("the resume has failed") { if case .failed? = readResume("bad", tmux: server.tmux) { true } else { false } }
        let slow = (server.socket as NSString).deletingLastPathComponent + "/slow-tmux"
        try Data("#!/bin/sh\ncase \"$*\" in *\(slowCommand)*) sleep 3;; esac\nexec '\(realTmux!)' \"$@\"\n".utf8).write(to: URL(fileURLWithPath: slow))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow)
        #expect(readResume("bad", tmux: [slow, "-S", server.socket]) == nil)
    }
}
