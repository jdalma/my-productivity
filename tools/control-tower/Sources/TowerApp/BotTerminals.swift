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

    init(store: BotStore, claude: String = resumeBins[.claude] ?? "claude", guardProgram: String = Bundle.main.executablePath ?? CommandLine.arguments[0],
         projects: String? = nil, tmux: [String] = towerTmux, dryRun: String? = attachDryRun()) {
        self.store = store
        self.claude = claude
        self.guardProgram = guardProgram
        self.projects = projects
        self.tmux = tmux
        self.dryRun = dryRun
    }

    func open(_ id: String, fresh: Bool = false) async {
        guard starting.insert(id).inserted else { return }
        defer { starting.remove(id) }
        let name = botSessionName(id), found = await read(name)
        switch found {
        case .running, nil: return show(found, of: id)
        case .failed:
            show(found, of: id)
            try? await FocusRunner.run([tmux + ["kill-session", "-t", "=" + name]], dryRun: dryRun)
        case .ended: break
        }
        states[id] = .opening
        do {
            let opening = try store.opening(id, fresh: fresh, guardProgram: guardProgram, projects: projects)
            try await FocusRunner.run([planSession([claude] + opening.arguments, name: name, cwd: store.folder(id), tmux: tmux)],
                                      env: myTeamEnvironment(), dryRun: dryRun)
            try store.opened(opening, of: id)
            show(await read(name), of: id)
        } catch {
            states[id] = .failed(error.localizedDescription)
        }
    }

    func check(_ id: String) async {
        guard case .running = states[id], let now = await read(botSessionName(id)), case .running = states[id] else { return }
        show(now, of: id)
    }

    private func show(_ found: ResumeState?, of id: String) {
        let state = Self.state(found)
        guard state != states[id] else { return }
        if case .failed = found { try? store.openingFailed(of: id) }
        states[id] = state
    }

    func note(_ sessions: [Session]) {
        for session in sessions { try? store.noteConversation(of: session) }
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
