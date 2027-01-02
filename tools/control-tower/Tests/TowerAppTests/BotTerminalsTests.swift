import AppKit
import Testing
@testable import TowerApp
@testable import TowerCore
import TowerTestSupport

private let realTmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"].first { FileManager.default.isExecutableFile(atPath: $0) }

@MainActor private final class Bench {
    let dir: String
    let store: BotStore
    let tmux: [String]

    init() throws {
        dir = "/private/tmp/bot-terminals-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: dir + "/projects/any", withIntermediateDirectories: true)
        store = BotStore(home: dir)
        tmux = [try #require(realTmux), "-S", dir + "/s", "-f", "/dev/null"]
        try """
            #!/bin/sh
            cd '\(dir)' || exit 9
            printf '%s\\n' "$@" > said.new; mv said.new said
            if [ -e fail ]; then cat fail; exit 1; fi
            for a in "$@"; do case "$last" in --session-id) echo '{}' > "projects/any/$a.jsonl" ;; esac; last="$a"; done
            exec sleep 600
            """.write(toFile: dir + "/claude", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/claude")
    }

    /// A tmux client sends its whole environment, here more than a stopped server takes in. It skips a variable over 16 KB.
    var crowdedTmux: [String] { ["/usr/bin/env"] + (0..<40).map { "BIG\($0)=" + String(repeating: "0", count: 490) } + tmux }

    func end() {
        _ = try? runCommand(tmux + ["kill-server"], timeout: 10)
        try? FileManager.default.removeItem(atPath: dir)
    }

    func terminals(tmux other: [String]? = nil, now: @escaping () -> Date = Date.init) -> BotTerminals {
        BotTerminals(store: store, claude: dir + "/claude", guardProgram: "/usr/bin/false", projects: dir + "/projects", tmux: other ?? tmux, dryRun: nil,
                     now: now)
    }

    var first: String { dir + "/first" }

    func tmuxThatFirst(_ script: String, at command: String) throws -> String {
        let program = dir + "/tmux"
        try "".write(toFile: first, atomically: true, encoding: .utf8)
        try """
        #!/bin/sh
        case "$*" in *\(command)*) if [ -e '\(first)' ]; then rm '\(first)'; \(script); fi ;; esac
        exec \(shellCommandLine(crowdedTmux)) "$@"
        """.write(toFile: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program)
        return program
    }

    func fail(_ text: String?) throws {
        if let text { try text.write(toFile: dir + "/fail", atomically: true, encoding: .utf8) } else { try FileManager.default.removeItem(atPath: dir + "/fail") }
    }

    func sessions() -> [String] {
        (try? runCommand(tmux + ["-u", "list-sessions", "-F", "#{session_name}"], timeout: 10))?.stdout.split(separator: "\n").map(String.init) ?? []
    }

    func shownIn(_ id: String) -> String {
        AttachTarget(session: botSessionName(id), window: "", pane: nil, othersAttached: false).groupName
    }

    func makeGroupedSession(_ id: String) async throws {
        try await FocusRunner.run([tmux + ["new-session", "-d", "-t", "=" + botSessionName(id), "-s", shownIn(id)]], dryRun: nil)
    }

    /// A tmux busy with the other tests may not answer the read an opening begins with.
    func open(_ id: String, in terminals: BotTerminals) async throws {
        try await until { await terminals.open(id); return terminals.runs(id) }
    }

    func nextArguments() async throws -> [String] {
        try await until { FileManager.default.fileExists(atPath: self.dir + "/said") }
        defer { try? FileManager.default.removeItem(atPath: dir + "/said") }
        return try String(contentsOfFile: dir + "/said", encoding: .utf8).split(separator: "\n").map(String.init)
    }

    func until(_ done: () async -> Bool) async throws {
        let end = Date().addingTimeInterval(testPatience)
        while await !done() {
            try #require(Date() < end, "timed out")
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}

private extension BotTerminals {
    func runs(_ id: String) -> Bool { if case .running = states[id] { true } else { false } }
    func hasFailed(_ id: String) -> Bool { if case .failed = states[id] { true } else { false } }
}

@MainActor @Test(.enabled(if: realTmux != nil))
func aBotsTerminalGoesOnWithItsConversation() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "아침 보고", request: "r"), terminals = bench.terminals()
    await terminals.open(id)
    let first = try await bench.nextArguments(), conversation = try #require(bench.store.state(id).conversation)
    #expect(terminals.runs(id))
    #expect(first.dropLast().suffix(2) == ["--session-id", conversation] && first.last?.hasPrefix("CLAUDE.md") == true)

    let later = bench.terminals()
    await later.open(id)
    #expect(later.states == terminals.states, "the app opened again finds it running")

    try await FocusRunner.run([bench.tmux + ["kill-server"]], dryRun: nil)
    await terminals.check(id)
    #expect(terminals.states[id] == .ended)
    await terminals.open(id)
    #expect(try await bench.nextArguments().suffix(2) == ["--resume", conversation], "nothing new to tell it")
}

@MainActor @Test(.enabled(if: realTmux != nil), arguments: [true, false])
func whatABotThatFailedToStartWasToldIsToldAgain(screenSeesIt: Bool) async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), terminals = bench.terminals()
    await terminals.open(id)
    _ = try await bench.nextArguments()
    try await FocusRunner.run([bench.tmux + ["kill-server"]], dryRun: nil)
    await terminals.check(id)
    try "바뀐 지침".write(toFile: bench.store.folder(id) + "/draft/bot.md", atomically: true, encoding: .utf8)
    try bench.store.approve(bench.store.proposal(id), for: id)

    try bench.fail("example: cannot start")
    await terminals.open(id)
    let told = try await bench.nextArguments().last
    #expect(told?.hasPrefix("bot.md가 바뀌었습니다") == true)
    if screenSeesIt {
        try await bench.until { await terminals.check(id); return terminals.hasFailed(id) }
    } else {
        try await bench.until { if case .failed = readResume(botSessionName(id), tmux: bench.tmux) { true } else { false } }
    }
    try bench.fail(nil)
    await (screenSeesIt ? terminals : bench.terminals()).open(id)
    #expect(try await bench.nextArguments().last == told)
}

@MainActor @Test(.enabled(if: realTmux != nil), arguments: ["load v1.2", "a:b", "a#Sb", "a\\b"])
func aBotOpensWhateverItsFolderIsNamed(folder: String) async throws {
    let bench = try Bench()
    defer { bench.end() }
    let made = try bench.store.create(name: "x", request: "r")
    try FileManager.default.moveItem(atPath: bench.store.folder(made), toPath: bench.store.folder(folder))
    let terminals = bench.terminals()
    await terminals.open(folder)
    #expect(terminals.runs(folder), "\(String(describing: terminals.states[folder]))")
    #expect(bench.sessions() == [botSessionName(folder)])
}

@MainActor @Test(.enabled(if: realTmux != nil))
func aBotOpensWhileTheAppShowsTheOneItsNameBeginsWith() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let foo = try bench.store.create(name: "foo", request: "r"), longer = try bench.store.create(name: "foo ct", request: "r")
    let terminals = bench.terminals()
    await terminals.open(foo)
    try await bench.makeGroupedSession(foo)
    await terminals.open(longer)
    #expect(terminals.runs(foo) && terminals.runs(longer))
    #expect(bench.sessions().sorted() == [botSessionName(foo), bench.shownIn(foo), botSessionName(longer)].sorted())
}

@MainActor @Test(.enabled(if: realTmux != nil))
func endingATerminalEndsItsClaudeWhileTheAppShowsIt() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), other = try bench.store.create(name: "y", request: "r"), terminals = bench.terminals()
    await terminals.open(id)
    await terminals.open(other)
    try await bench.makeGroupedSession(id)
    try await terminals.end(id)
    #expect(bench.sessions() == [botSessionName(other)] && terminals.states[id] == nil)
    try await terminals.end(id)
}

@MainActor @Test(.enabled(if: realTmux != nil))
func aTmuxThatDoesNotAnswerOnceSaysNothingOfTheEnd() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), busy = bench.dir + "/busy", program = bench.dir + "/tmux"
    try """
    #!/bin/sh
    case "$*" in *list-panes*) [ -e '\(busy)' ] && rm '\(busy)' && exit 1 ;; esac
    exec \(shellCommandLine(bench.tmux)) "$@"
    """.write(toFile: program, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program)
    let terminals = bench.terminals(tmux: [program])
    await terminals.open(id)
    try "".write(toFile: busy, atomically: true, encoding: .utf8)
    try await terminals.end(id)
    #expect(bench.sessions().isEmpty && terminals.states[id] == nil)
}

@MainActor @Test(.enabled(if: realTmux != nil))
func aTmuxThatStopsDoesNotHoldTheEndOfATerminal() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), terminals = bench.terminals(tmux: bench.crowdedTmux)
    await terminals.open(id)
    let asked = try runCommand(bench.tmux + ["display-message", "-p", "#{pid}"], timeout: 10).stdout
    let server = try #require(pid_t(asked.trimmingCharacters(in: .whitespacesAndNewlines)))
    kill(server, SIGSTOP)
    defer { kill(server, SIGCONT) }
    var failure: (any Error)?, returned = false
    Task {
        do { try await terminals.end(id) } catch { failure = error }
        returned = true
    }
    try await bench.until { returned }
    #expect(failure is BotProblem, "its claude still runs")
}

@MainActor @Test(.enabled(if: realTmux != nil), .timeLimit(.minutes(testPatienceMinutes)), arguments: ["new-session", "kill-session"])
func aTmuxThatStopsDoesNotHoldTheOpeningOfATerminal(at command: String) async throws {
    let bench = try Bench()
    defer { bench.end() }
    let other = try bench.store.create(name: "y", request: "r"), id = try bench.store.create(name: "x", request: "r")
    try await bench.open(other, in: bench.terminals())
    let asked = try runCommand(bench.tmux + ["display-message", "-p", "#{pid}"], timeout: 10).stdout
    let server = try #require(pid_t(asked.trimmingCharacters(in: .whitespacesAndNewlines)))
    defer { kill(server, SIGCONT) }
    let program = try bench.tmuxThatFirst("kill -STOP \(server)", at: command)
    let terminals = bench.terminals(tmux: [program])
    if command == "kill-session" {
        try bench.fail("example: cannot start")
        let failing = bench.terminals()
        try await bench.until {
            await failing.open(id)
            return if case .failed = readResume(botSessionName(id), tmux: bench.tmux) { true } else { false }
        }
        try bench.fail(nil)
    }

    var returned = false
    Task {
        repeat { await terminals.open(id) } while FileManager.default.fileExists(atPath: bench.first)
        returned = true
    }
    try await bench.until { returned }
    #expect(terminals.hasFailed(id), "\(String(describing: terminals.states[id]))")

    kill(server, SIGCONT)
    try await bench.open(id, in: terminals)
    #expect(bench.sessions().sorted() == [botSessionName(id), botSessionName(other)].sorted())
}

@MainActor @Test(.enabled(if: realTmux != nil))
func aBotOpenedWhileTheAppEndsItsIdleTerminalIsNotLeftOpening() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), start = Date()
    var now = start
    let ending = bench.dir + "/ending", shown = bench.dir + "/shown"
    let program = try bench.tmuxThatFirst("touch '\(ending)'; while [ ! -e '\(shown)' ]; do sleep 0.02; done", at: "kill-window")
    let terminals = bench.terminals(tmux: [program]) { now }
    try await bench.open(id, in: terminals)
    now += 3600
    let idle = Session(handle: "", agent: .claude, pid: 1, cwd: bench.store.folder(id), startedAt: nil, status: .wait, myTurn: true,
                       since: start.formatted(.iso8601), permissionPrompt: false, title: "",
                       tmux: TmuxRef(session: botSessionName(id), window: "@0", pane: "%0"), transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
    let end = Task { await terminals.endIdle([idle]) }
    try await bench.until { FileManager.default.fileExists(atPath: ending) }
    terminals.enter(id)
    await terminals.open(id)
    try "".write(toFile: shown, atomically: true, encoding: .utf8)
    await end.value
    await terminals.check(id)
    #expect(terminals.states[id] != nil)
    try await bench.open(id, in: terminals)
    #expect(bench.sessions() == [botSessionName(id)])
}

@MainActor @Test(.enabled(if: realTmux != nil))
func aBotStillAsksWhenTmuxDoesNotAnswerOnce() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), terminals = bench.terminals()
    let asks = Session(handle: "", agent: .claude, pid: 1, cwd: bench.store.folder(id), startedAt: nil, status: .wait, myTurn: true,
                       since: nil, permissionPrompt: false, title: "", tmux: TmuxRef(session: botSessionName(id), window: "@0", pane: "%0"),
                       transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
    let board = await terminals.takeBots(from: Snapshot(board: Board(at: "", teams: [], loose: [asks])))
    #expect(terminals.asking == [id] && board.loose.isEmpty)

    var deps = CollectDeps.live
    deps.listPanes = { nil }
    let kept = await terminals.takeBots(from: snapshot(deps: deps, previous: board))
    #expect(terminals.asking == [id] && kept == board)

    _ = await terminals.takeBots(from: Snapshot(board: board))
    #expect(terminals.asking.isEmpty, "a read that found it gone")
}

@MainActor @Test(.enabled(if: realTmux != nil))
func aTerminalLeftAloneEndsAndOneOnTheScreenDoesNot() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), start = Date()
    var now = start
    let terminals = bench.terminals { now }
    await terminals.open(id)
    let pane = TmuxRef(session: botSessionName(id), window: "@0", pane: "%0")
    func session(tmux: TmuxRef? = nil) -> Session {
        Session(handle: "", agent: .claude, pid: 1, cwd: bench.store.folder(id), startedAt: nil, status: .wait, myTurn: true,
                since: start.formatted(.iso8601), permissionPrompt: false, title: "", tmux: tmux ?? pane, transcript: nil,
                lastUser: "", lastAssistant: "", termProgram: nil)
    }
    terminals.note([session()])
    #expect(terminals.asking == [id])

    terminals.enter(id)
    now = start + 3600
    await terminals.endIdle([session()])
    #expect(bench.sessions() == [botSessionName(id)], "its screen is shown")
    terminals.leave(id)
    now += 29 * 60
    await terminals.endIdle([session()])
    #expect(bench.sessions() == [botSessionName(id)])
    now += 60
    await terminals.endIdle([session(tmux: TmuxRef(session: "user", window: "@1", pane: "%1"))])
    #expect(bench.sessions() == [botSessionName(id)], "a session the user started in the bot's folder")
    await terminals.endIdle([session()])
    #expect(bench.sessions().isEmpty && terminals.states[id] == nil)
    terminals.note([])
    #expect(terminals.asking.isEmpty)
}

@MainActor @Test func theCardOpensInstructionsOfOtherBytes() async throws {
    let approved = BotContent(instructions: "echo a\u{37E} ps"), draft = BotContent(instructions: "echo a; ps")
    let card = BotPlanCard(card: BotCard(approved: approved, offer: .success(draft)), trial: nil, isTrialWaiting: false,
                           tryOut: { _ in true }, approve: { _ in true }, open: { _ in })
    let window = OffscreenWindow(card, height: 560)
    defer { window.close() }
    #expect(try await window.until { window.shows("더한 줄, echo a; ps") })
    #expect(window.shows("뺀 줄, echo a\u{37E} ps"))
}

@MainActor @Test(.enabled(if: realTmux != nil))
func theEndOfWhatAFailedBotShowedIsInSight() async throws {
    let bench = try Bench()
    defer { bench.end() }
    let id = try bench.store.create(name: "x", request: "r"), terminals = bench.terminals()
    try bench.fail((1...120).map { "conversation line \($0)" }.joined(separator: "\n") + "\nFINAL ERROR: why it ended\n")
    let screen = BotScreen(bot: BotLine(id: id, name: "x", paused: false), bots: Bots(store: bench.store, run: { _ in nil }), terminals: terminals,
                           repick: 0, keyboard: 0, act: { _ in })
    let window = OffscreenWindow(screen, height: 560)
    defer { window.close() }
    #expect(try await window.until { window.shows("FINAL ERROR") })
    func scrolls(in v: NSView) -> [NSScrollView] { ((v as? NSScrollView).map { [$0] } ?? []) + v.subviews.flatMap(scrolls) }
    let long = scrolls(in: try #require(window.window.contentView)).filter { ($0.documentView?.frame.height ?? 0) > $0.contentSize.height + 1 }
    let shown = try #require(long.first, "the text is cut off")
    #expect(abs(shown.documentVisibleRect.maxY - (shown.documentView?.bounds.maxY ?? 0)) < 1)
}
