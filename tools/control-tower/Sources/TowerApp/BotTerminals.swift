import Foundation
import Observation
import TowerCore

@MainActor @Observable
final class BotTerminals {
    enum State: Equatable {
        case opening
        case running(AttachTarget)
        case failed(String)
        case ended
    }

    private(set) var states: [String: State] = [:]
    @ObservationIgnored private var starting: Set<String> = []
    private let store: BotStore
    private let claude: String
    private let guardProgram: String
    private let projects: String?
    private let tmux: [String]
    private let dryRun: String?
    private let now: () -> Date
    private let idleLimit: TimeInterval
    private(set) var asking: Set<String> = []
    /// Counted: a screen left and soon opened again can enter before the task of the one that was left ends.
    @ObservationIgnored private var screens: [String: Int] = [:]
    /// None for a terminal an earlier run of the app left: that one counts from `started`.
    @ObservationIgnored private var left: [String: Date] = [:]
    @ObservationIgnored private let started: Date

    init(store: BotStore, claude: String = resumeBins[.claude] ?? "claude", guardProgram: String = Bundle.main.executablePath ?? CommandLine.arguments[0],
         projects: String? = nil, tmux: [String] = towerTmux, dryRun: String? = attachDryRun(),
         now: @escaping () -> Date = Date.init, idleLimit: TimeInterval = 30 * 60) {
        self.store = store
        self.claude = claude
        self.guardProgram = guardProgram
        self.projects = projects
        self.tmux = tmux
        self.dryRun = dryRun
        self.now = now
        self.idleLimit = idleLimit
        started = now()
    }

    func open(_ id: String, fresh: Bool = false) async {
        guard starting.insert(id).inserted else { return }
        defer { starting.remove(id) }
        let name = botSessionName(id), found = await read(name)
        switch found {
        case .running, nil: return show(found, of: id)
        case .failed:
            show(found, of: id)
            try? await FocusRunner.run([tmux + ["kill-session", "-t", "=" + name]], timeout: 2, dryRun: dryRun)
        case .ended: break
        }
        states[id] = .opening
        do {
            let opening = try store.opening(id, fresh: fresh, guardProgram: guardProgram, projects: projects)
            try await FocusRunner.run([planSession([claude] + opening.arguments, name: name, cwd: store.folder(id), tmux: tmux)],
                                      env: myTeamEnvironment(), timeout: 10, dryRun: dryRun)
            try store.opened(opening, of: id)
            show(await read(name), of: id)
        } catch {
            states[id] = .failed(error.localizedDescription)
        }
    }

    func check(_ id: String) async {
        // the app ended it, as idle or to delete the bot, and its screen is still there
        if states[id] == nil { return await open(id) }
        guard case .running = states[id], let now = await read(botSessionName(id)), case .running = states[id] else { return }
        show(now, of: id)
    }

    private func show(_ found: ResumeState?, of id: String) {
        let state = Self.state(found)
        guard state != states[id] else { return }
        if case .failed = found { try? store.openingFailed(of: id) }
        states[id] = state
    }

    func takeBots(from read: Snapshot) async -> Board {
        let (board, sessions) = store.withoutBots(read.board)
        guard !read.isPrevious else { return board }
        note(sessions)
        await endIdle(sessions)
        return board
    }

    func note(_ sessions: [Session]) {
        for session in sessions { try? store.noteConversation(of: session) }
        let waiting = Set(sessions.filter(\.myTurn).compactMap(store.bot(of:)))
        if waiting != asking { asking = waiting }
    }

    func enter(_ id: String) { screens[id, default: 0] += 1 }

    func leave(_ id: String) {
        screens[id, default: 0] -= 1
        left[id] = now()
    }

    func endIdle(_ sessions: [Session]) async {
        for session in sessions {
            guard let id = store.bot(of: session), screens[id, default: 0] == 0,
                  botTerminalIsIdle(session, leftAt: left[id] ?? started, now: now(), after: idleLimit) else { continue }
            // a failed end is tried again with the next board
            try? await end(id)
        }
    }

    func end(_ id: String) async throws {
        while starting.contains(id) { try await Task.sleep(for: .milliseconds(100)) }
        let name = botSessionName(id)
        // the window too: the session the app shows it in holds the same one, and would keep `claude`
        try? await FocusRunner.run([tmux + ["kill-window", "-t", "=\(name):", ";", "kill-session", "-t", "=" + name]], timeout: 2, dryRun: dryRun)
        var left = await read(name)
        // no answer from a busy tmux says nothing of whether it ended
        for _ in 0..<4 where left == nil { left = await read(name) }
        guard case .ended = left else { throw BotProblem("터미널의 claude를 끝내지 못했습니다.") }
        states[id] = nil
    }

    private func read(_ name: String) async -> ResumeState? {
        let tmux = tmux
        return await Task.detached { readResume(name, tmux: tmux) }.value
    }

    private static func state(_ read: ResumeState?) -> State {
        switch read {
        case .running(let target): .running(target)
        // the pane's rows under the words are blank
        case .failed(let reason): .failed(reason.split(separator: "\n").joined(separator: "\n"))
        case .ended: .ended
        case nil: .failed("tmux가 답하지 않았습니다.")
        }
    }
}
