import AppKit
import Observation
import TowerCore

/// The one collection loop. Menu bar and board window read the same `board`.
@MainActor @Observable
final class Tower {
    private(set) var board: Board?
    /// Why the board has no teams, when my-team failed. A GUI app's stderr is invisible.
    private(set) var myTeamError: String?
    /// Past sessions, newest first. Its own loop: the first scan takes 2-3 s and must not delay the board.
    private(set) var history: [HistorySession] = []
    /// The history has been read once: until then 실행 cannot tell a team with a stopped run from one without (T208).
    private(set) var historyRead = false
    /// A row the dropdown asked the board to select; the board takes it, open already or opening now.
    var boardSelectRequest: RowID?
    /// A screen the app opens by itself (a started team's): not counted in `screenPicks`, which are the user's (R158 L1).
    var appSelectRequest: RowID?
    /// Screens the board has gone to: a 실행 opens its team's screen only when none was picked since (T164 U32).
    var screenPicks = 0
    /// A task board link's file for the board window's editor (D#17); the board takes it with the row it selects.
    var ideOpenRequest: IdeOpenRequest?
    /// Launch or reopen asked for the board window; the menu bar label opens it and clears this.
    var boardOpenRequested = false
    /// Teams the board asked to start and has not seen running yet: their resume button waits.
    private(set) var launches = TeamLaunches()
    /// The 팀 종료 dialog and the teams being shut down.
    private(set) var shutdowns = TeamShutdowns()
    /// The sessions being resumed and not on the board yet.
    private(set) var resumes = SessionResumes()
    /// Resumed sessions the board now has, by transcript path: each one's screen takes the place of its history row's.
    var resumedRows: [String: RowID] = [:]
    /// What 새 세션… has written so far: it outlives the sheet, and a start that failed puts its own back.
    var newSession = NewSession()
    /// The team configs in `~/teams` the 실행 menu offers, read with each collection.
    private(set) var teamConfigList = TeamConfigList()
    private(set) var stoppedSessionList: [StoppedSession] = []
    /// What each 실행 line would start, by team (`launchWorkerCounts`).
    private(set) var launchWorkers: [String: Int] = [:]
    /// Task boards of the running teams that keep one (T70), read only while the board or a task board window is open.
    private(set) var taskBoards: [String: TaskBoardState] = [:]
    /// Each open task board window's goal order (T214), read with the boards; nil before the first read.
    private(set) var goalOrders: [String: GoalOrderRead] = [:]
    /// A failure the board window shows attached to itself, until it is dismissed.
    var failure: Failure?
    /// The task picked in each team's task board window (T70a, T86); their families are read with the boards.
    var taskPicks = TaskBoardPicks() {
        didSet { if taskPicks != oldValue { reloadTaskBoards() } }
    }
    @ObservationIgnored private(set) lazy var decisionAnswers = DecisionAnswers(
        record: { [unowned self] in await answerDecision(team: $0, decision: $1, chosen: $2, answer: $3) },
        tell: { [unowned self] in show($0) })
    /// The picked tasks' families, last read; one stays while a read of it fails.
    private(set) var taskFamilies: [TaskRef: TaskFamilyState] = [:]
    /// The windows on screen; BoardView, DiffWindow and TaskBoardWindow set it.
    var windows = OpenWindows() {
        didSet {
            if windows.board && !oldValue.board || !windows.taskBoards.isSubset(of: oldValue.taskBoards) { reloadTaskBoards() }
            OpenWindows.apply(windows.policy)
        }
    }
    @ObservationIgnored private var notifier: Notifier?
    @ObservationIgnored private var taskBoardReading = false
    /// When the boards were last read, for the slower reads while no window is open.
    @ObservationIgnored private var lastTaskBoardRead: Date?
    /// Every decision read since launch; a notification goes out for an open one not seen before (T147, T148).
    @ObservationIgnored private var seenDecisions = SeenDecisions()
    /// The usage dashboard's report, period and scroll position, kept while the board shows other screens.
    let usage = UsageDashboard()
    let diffTotals = WorkerDiffTotals()
    /// The dashboard's analysis and advice. The test instance never starts `claude`.
    let advisor = UsageAdvisor(defaults: .standard, store: UsageAdviceStore(), run: towerDryRun.map(dryAdviceRun) ?? claudeAdviceRun)
    /// The test instance never starts `claude`, and its bots are in a home of its own.
    @ObservationIgnored private(set) lazy var bots = Bots(store: BotStore(), run: towerDryRun.map(dryBotRun) ?? botRun) { [weak self] in self?.tell($0, $1) }
    @ObservationIgnored private(set) lazy var botTerminals = BotTerminals(store: bots.store)
    /// The bot whose 이름 바꾸기 or bot 지우기 dialog is open.
    var renamingBot: BotLine?
    var deletingBot: BotLine?

    init() {
        notifier = Notifier(onClick: { [weak self] in self?.show($0) },
                            onDecision: { [weak self] team, id in self?.openDecision(team: team, id: id) },
                            onFailure: { [weak self] f in
                                self?.failure = f
                                self?.boardOpenRequested = true
                            },
                            onBot: { [weak self] id, page in
                                self?.bots.asked = BotPageRequest(id: id, page: page)
                                self?.boardSelectRequest = .bot(id)
                                self?.boardOpenRequested = true
                            })
        // the terminals' sessions an app killed before it could end its tmux clients
        Task.detached {
            for name in readStaleGroupSessions() {
                try? await FocusRunner.run([towerTmux + ["kill-session", "-t", "=" + name]])
            }
        }
        // Lives as long as the app.
        Task {
            while true {
                await refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        // 5 s: the open board within 10 s of the truth, every team's counts within 15 s (design §6 U1, U2)
        Task {
            while true {
                try? await Task.sleep(for: .seconds(5))
                reloadTaskBoards()
            }
        }
        Task {
            while true {
                bots.look()
                bots.lineUpDue()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        Task {
            while true {
                await diffTotals.refresh()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        Task {
            while true {
                guard let board else {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                let store = bots.store
                history = await Task.detached { store.withoutBots(await collectHistory(board: board)) }.value
                historyRead = true
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    private func refresh() async {
        // collect blocks for about a second; keep it off the main actor.
        let previous = board
        let snap = await Task.detached { await collectSnapshot(previous: previous) }.value
        let (next, botSessions) = bots.store.withoutBots(snap.board)
        botTerminals.note(botSessions)
        await botTerminals.endIdle(botSessions)
        myTeamError = snap.myTeamError
        for s in newlyMyTurn(prev: board, next: next) {
            notifier?.post(s, title: displayTitle(s, in: next))
        }
        board = next
        for team in launches.sessionsToShow(running: runningTeams(next), picks: screenPicks) {
            let dev = next.teams.first { $0.name == team }?.workers.first { $0.role == "orchestrator" && $0.alive }
            appSelectRequest = dev.map { .live($0.session.rowID) } ?? .team(team)
        }
        for late in launches.settle(running: runningTeams(next), now: Date()) {
            if let asked = late.session {
                sessionFailed(asked, CommandError(argv: [], output: "my-team solo는 끝났지만 \(Int(TeamLaunches.wait))초 안에 세션이 보드에 보이지 않았습니다."))
            } else {
                show(teamNeverShowedFailure(team: late.team, config: late.config))
            }
        }
        shutdowns.settle(running: runningTeams(next))
        await settleResumes(next)
        let up = runningTeams(next)
        stoppedSessionList = await Task.detached { stoppedSessions(running: up) }.value
        let list = await Task.detached { teamConfigs(in: teamsDir) }.value
        let read = history
        launchWorkers = await Task.detached { launchWorkerCounts(list.configs, history: read) }.value
        teamConfigList = list
    }

    var myTurn: Int { board.map { myTurnShown($0, taskBoards: taskBoardStatuses) } ?? 0 }

    /// Each team's last good board read.
    var taskBoardStatuses: [String: TaskBoardStatus] { taskBoards.compactMapValues(\.status) }

    /// A task board window asked for from outside a view (a notification click); the menu bar label opens it (T147).
    var taskBoardOpenRequest: TaskBoardTarget?

    /// Opens the team's task board window with the decision picked.
    func openDecision(team: String, id: String) {
        taskBoardOpenRequest = taskPicks.open(team, task: id)
    }

    /// Reads every task board now (⌘R, the timer, a window opening). With every window closed, at most every 15 s:
    /// a decision waiting for the user is in the menu bar and the notifications anyway (T147, D#1; was U3). Nothing
    /// when no running team keeps a task board: then my-team is never run.
    func reloadTaskBoards() {
        let now = Date()
        guard !taskBoardReading, let board,
              taskBoardReadDue(windowsOpen: windows.readsTaskBoards, last: lastTaskBoardRead, now: now) else { return }
        lastTaskBoardRead = now
        taskBoardReading = true
        let picked = taskPicks.reads(open: windows.taskBoards)
        Task {
            // the picked tasks first: a detail fills right after the click (U6), the lists follow
            var families: [TaskRef: TaskFamilyState] = [:]
            for ref in picked {
                let read = await Task.detached { readTaskFamily(team: ref.team, task: ref.task) }.value
                families[ref] = taskFamilies[ref].applying(read, to: ref)
            }
            taskFamilies = families
            let reads = await Task.detached { readTaskBoards(board) }.value
            let now = Date()
            var next = taskBoards.filter { reads[$0.key] != nil }
            for (team, read) in reads { next[team, default: TaskBoardState()].apply(read, at: now) }
            for w in decisionsToNotify(seen: &seenDecisions, next: next.compactMapValues(\.status)) { notifier?.post(w) }
            taskBoards = next
            forgetLeftPins(next.compactMapValues(\.status))
            // every open task board window's, whichever view it shows: a task's detail lists its 선행·후행 in both (D#13)
            let open = windows.taskBoards
            goalOrders = await Task.detached { readGoalOrders(openViews: open) }.value
            taskBoardReading = false
            // picked or opened while this read ran: read those families now
            if taskPicks.reads(open: windows.taskBoards) != picked { reloadTaskBoards() }
        }
    }

    /// A task put on top of a panel is no longer on top once it has left that panel, whether or not its window is
    /// open at the time (v4 §7.9.3), so a task back later is not on top again.
    private func forgetLeftPins(_ statuses: [String: TaskBoardStatus]) {
        let stored = UserDefaults.standard.string(forKey: taskPanelPrefsKey) ?? ""
        var all = readPanelPrefs(stored)
        for (team, s) in statuses { all[team] = all[team]?.cleaned(taskPanels(s)) }
        let next = storedPanelPrefs(all)
        if !all.isEmpty, next != stored { UserDefaults.standard.set(next, forKey: taskPanelPrefsKey) }
    }

    /// Shows `handle`'s session: its screen on the board when it is in tmux, else its own terminal (`focus`).
    func show(_ handle: String) {
        if let board, let row = appScreen(of: handle, in: board, home: homeDirectory()) {
            boardSelectRequest = row
            boardOpenRequested = true
        } else {
            focus(handle)
        }
    }

    /// Moves focus to `handle`. Failures surface as an alert or a notification; the app never crashes on them.
    func focus(_ handle: String) {
        guard let board else { return }
        logAction(.terminalFocused)
        Task {
            do {
                let clients = await Task.detached { listClients() }.value
                let plan = planFocus(handle: handle, board: board, clients: clients)
                guard plan.kind != .none else { throw FocusError.unreachable(handle) }
                // ponytail: only Ghostty is narrowed to a tab; other terminals and the detached path raise the app as before.
                guard plan.commands.last == ["open", "-a", "Ghostty"],
                      let s = sessions(board).first(where: { $0.handle == handle }) else {
                    return try await FocusRunner.run(plan.commands)
                }
                try await FocusRunner.run(plan.commands.dropLast())
                let title = s.transcript.flatMap { t in history.first { $0.transcriptPath == t }?.title }
                let tmuxSession = plan.kind == .attached ? s.tmux?.session : nil
                // Denied Automation, an old Ghostty or no single match: skip the tab and just raise the app.
                if let id = await Task.detached(operation: { listGhosttyTerminals() }).value
                    .flatMap({ pickTerminal($0, tmuxSession: tmuxSession, title: title, cwd: s.cwd) }) {
                    try? await FocusRunner.run([ghosttyFocusArgv(id)])
                }
                try await FocusRunner.run([["open", "-a", "Ghostty"]])
            } catch {
                showAlert("세션으로 이동하지 못함", error)
            }
        }
    }

    /// Double click on a history row: show the running session that reads it (`show`), else resume it in a tmux session
    /// of its own, which the row's screen shows until the board has the session.
    func open(_ h: HistorySession) {
        if let s = sessions(board ?? Board(at: "", teams: [], loose: [])).first(where: { $0.transcripts.contains(h.transcriptPath) }) {
            show(s.handle)
            return
        }
        guard resumes.begin(h.transcriptPath) else { return }
        var ended = h
        ended.live = false
        logAction(.terminalResumed)
        let name = resumeSessionName(ended)
        Task {
            do {
                // tmux starts a session whose folder is gone in the home folder, without a word
                guard let argv = planResume(ended, name: name), !folderIsGone(h.workspace) else {
                    throw FocusError.noWorkspace(h.workspace)
                }
                try await FocusRunner.run([argv], env: myTeamEnvironment(), dryRun: attachDryRun())
                resumes.made(h.transcriptPath, name: name)
                // anything else is the next refresh's to settle
                if case .running(let target)? = await Task.detached(operation: { readResume(name) }).value {
                    resumes.found(h.transcriptPath, target)
                }
            } catch {
                resumes.end(h.transcriptPath)
                showAlert("세션을 resume하지 못함", error)
            }
        }
    }

    /// Hands each resume the board now has to its own row, and says why one failed.
    private func settleResumes(_ board: Board) async {
        for (path, name) in resumes.names {
            guard let state = await Task.detached(operation: { readResume(name) }).value else { continue }
            switch state {
            case .running(let target):
                resumes.found(path, target)
                guard let row = resumedScreen(target, in: board, home: homeDirectory()) else { continue }
                try? await FocusRunner.run([keepNoFailedPane(name)], dryRun: attachDryRun())
                resumedRows[path] = row
            case .failed(let reason):
                try? await FocusRunner.run([towerTmux + ["kill-session", "-t", "=" + name]], dryRun: attachDryRun())
                show(Failure(title: "세션을 resume하지 못함", reason: reason))
            case .ended: break
            }
            resumes.end(path)
        }
    }

    /// Opens a terminal where Claude writes a new team's config in `~/teams` with the user and starts it.
    func newTeam() {
        let command = newTeamCommand(teams: teamsDir, claude: resumeBins[.claude] ?? "claude")
        // the window opens in the home folder; the command makes ~/teams and moves there
        run("새 팀 터미널을 열지 못함", [planTerminal(in: homeDirectory(), commandLine: shellCommandLine(command))])
    }

    /// Starts one run of a stopped team again, each claude worker resuming its last session.
    func resumeTeam(_ teamRun: TeamRun) {
        if isRunning(teamRun.team) { return showTeam(teamRun.team) }
        guard launches.begin(teamRun.team, at: Date(), picks: screenPicks) else { return }
        guard let resumed = resumeConfig(for: teamRun, history: history),
              let data = try? JSONSerialization.data(withJSONObject: resumed.config,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else {
            launches.cancel(teamRun.team)
            return showAlert("팀을 이어서 띄우지 못함", TeamLaunchError.noConfig(teamRun.team))
        }
        if let problem = resumed.problem(team: teamRun.team) {
            show(problem.failure)
            if problem.stops { return launches.cancel(teamRun.team) }
        }
        let path = "\(teamsDir)/\(teamRun.team).resume.json"
        do { try writeTeamConfig(data, to: path) } catch {
            launches.cancel(teamRun.team)
            // the resume file was not written: the command to try is the team's own config's (R158 L2)
            return show(teamStartFailure(team: teamRun.team, config: teamConfigPath(named: teamRun.team, in: teamsDir) ?? path, error))
        }
        startTeam(teamRun.team, config: path)
    }

    /// 실행: a team with a stopped run in the history comes back as that run, each worker resuming its last
    /// conversation; one with none starts from `config` with `--continue` (T208). Either way it starts in the background,
    /// with no terminal window, and its screen opens; a team that already runs only has its screen opened.
    func launchTeam(_ config: TeamConfig) {
        guard historyRead else { return }
        if case .resume(let run) = launchPlan(config, last: lastRuns(history)) { return resumeTeam(run) }
        if isRunning(config.team) { return showTeam(config.team) }
        guard launches.begin(config.team, at: Date(), picks: screenPicks) else { return }
        startTeam(config.team, config: config.path)
    }

    func makeBot(name: String, request: String) throws {
        let id = try bots.store.create(name: name, request: request)
        bots.look()
        boardSelectRequest = .bot(id)
    }

    private func tell(_ id: String, _ notice: BotNotice) {
        let title: String? = if case .report(let name) = notice { bots.store.report(name, of: id).flatMap(botReportTitle) } else { nil }
        notifier?.post(id, name: bots.store.state(id).name, notice, reportTitle: title)
    }

    func act(_ action: BotAction, on bot: BotLine) {
        switch action {
        case .rename: renamingBot = bot
        case .delete: deletingBot = bot
        case .pause, .resume:
            do {
                try action == .pause ? bots.pause(bot.id) : bots.resume(bot.id)
                bots.look()
            } catch { showAlert("“\(bot.name)” bot을 \(action == .pause ? "멈추지" : "다시 시작하지") 못함", error) }
        }
    }

    func renameBot(_ bot: BotLine, to name: String) throws {
        try bots.store.rename(bot.id, to: name)
        bots.look()
    }

    func deleteBot(_ bot: BotLine) {
        Task {
            do {
                try await botTerminals.end(bot.id)
                try bots.delete(bot.id, trash: trashAction())
            } catch { showAlert("“\(bot.name)” bot을 지우지 못함", error) }
        }
    }

    /// The dev's screen opens once the board sees the session run.
    func openSession() {
        let asked = newSession
        let running = board.map(runningTeams) ?? []
        let team = soloTeamName(folder: asked.folder, stateBase: stateRootBase()) { running.contains($0) || launches.holds($0) }
        newSession.purpose = ""
        startSession(team, asked: asked, argv: soloArgv(team: team, purpose: asked.purpose, myTeam: myTeamBin))
    }

    func reopenSession(_ s: StoppedSession) {
        if isRunning(s.team) { return showTeam(s.team) }
        startSession(s.team, asked: NewSession(folder: s.folder), argv: reopenArgv(s, myTeam: myTeamBin), mayRunAlready: true)
    }

    /// `mayRunAlready`: a `team` my-team says is running is the one asked for, started elsewhere a moment ago.
    private func startSession(_ team: String, asked: NewSession, argv: [String], mayRunAlready: Bool = false) {
        guard launches.begin(team, at: Date(), picks: screenPicks, session: asked) else { return }
        Task {
            do {
                try await FocusRunner.run([argv], env: myTeamEnvironment(), cwd: asked.folder, timeout: teamStartTimeout)
            } catch where mayRunAlready && teamAlreadyRuns(error) {
            } catch {
                launches.cancel(team)
                return sessionFailed(asked, error)
            }
            _ = launches.ran(team, config: asked.folder, at: Date(), picks: screenPicks)
        }
    }

    private func sessionFailed(_ asked: NewSession, _ error: any Error) {
        show(sessionFailure(asked, kept: newSession.takeBack(asked), error: error))
    }

    private func isRunning(_ team: String) -> Bool { board.map { runningTeams($0).contains(team) } ?? false }

    private func showTeam(_ team: String) { boardSelectRequest = .team(team) }

    /// `my-team start --detached` in the background; the sidebar shows the team as starting meanwhile (`launches`).
    private func startTeam(_ team: String, config: String) {
        Task {
            var failed: (any Error)?
            do {
                try await FocusRunner.run([teamStartArgv(config: config, myTeam: myTeamBin)], env: myTeamEnvironment(),
                                          timeout: teamStartTimeout)
            } catch {
                failed = error
            }
            let end = launches.ended(team, config: config, error: failed, at: Date(), picks: screenPicks)
            if end.opens { appSelectRequest = .team(team) }
            if let failure = end.failure { show(failure) }
        }
    }

    /// The user's answer to `decision` (T174), by my-team's board-answer as `user`; once recorded the board shows it
    /// answered. The board is read again either way: a refusal can mean the decision was closed or its options edited
    /// since the last read. The test instance writes the call to its actions log instead.
    private func answerDecision(team: String, decision: BoardDecision, chosen: String, answer: String) async -> DecisionAnswerOutcome {
        let outcome: DecisionAnswerOutcome
        if let dryRun = towerDryRun {
            recordDryRun("board-answer \(team) \(decision.id) \(chosen): \(answer)", to: dryRun)
            outcome = .recorded(warning: nil)
        } else {
            outcome = await Task.detached {
                TowerCore.answerDecision(team: team, decision: decision, chosen: chosen, answer: answer)
            }.value
        }
        if case .recorded(let warning) = outcome {
            taskBoards[team]?.answered(decision.id, chosen: chosen, answer: answer, at: Date())
            // recorded, but someone it tells may not know yet (R161 L3)
            if let warning { show(Failure(title: "\(decision.id) 답은 기록됨", reason: "알림을 다 보내지 못함: \(warning)")) }
        }
        lastTaskBoardRead = nil
        reloadTaskBoards()
        return outcome
    }

    /// Opens the 팀 종료 confirmation for `team`; nothing is shut down until it is confirmed.
    func askShutdown(_ team: String) { _ = shutdowns.ask(team) }

    /// The dialog closed, by a button or another way.
    func closeShutdown() { shutdowns.close() }

    func cancelShutdown() { shutdowns.cancel() }

    /// The confirmed team's `my-team shutdown`, in the background with no terminal; stderr shows on failure.
    func confirmShutdown(_ team: String) {
        guard shutdowns.confirm(team) else { return }
        Task {
            do { try await FocusRunner.run([shutdownTeamArgv(team: team, myTeam: myTeamBin)], env: myTeamEnvironment(),
                                           timeout: shutdownTimeout) } catch {
                shutdowns.failed(team)
                show(shutdownFailure(team: team, error))
            }
        }
    }

    /// Opens `~/teams` in Finder.
    func openTeamsFolder() { run("~/teams 폴더를 열지 못함", [["open", teamsDir]]) }

    private func run(_ failure: String, _ argvs: [[String]], onFailure: @escaping () -> Void = {}) {
        Task {
            do { try await FocusRunner.run(argvs) } catch {
                onFailure()
                showAlert(failure, error)
            }
        }
    }

    /// Never brings the app forward: a failed move to a terminal leaves the keyboard where the user is (T75).
    private func showAlert(_ title: String, _ error: any Error) {
        show(Failure(title: title, reason: error.localizedDescription))
    }

    private func show(_ failure: Failure) {
        switch failureRoute(windows) {
        case .sheet: self.failure = failure
        case .notification: notifier?.post(failure)
        }
    }
}

/// The board, diff and task board windows on screen (T73, T86). While any is open the app is a regular one, in the
/// Dock and ⌘Tab with a main menu; with none it is the menu bar icon alone, as Info.plist's LSUIElement starts it.
struct OpenWindows: Equatable {
    var board = false
    var diffs: Set<DiffTarget> = []
    /// Teams whose task board window is open.
    var taskBoards: Set<String> = []
    /// The board window has the keyboard: the user is looking at it.
    var boardKey = false

    var policy: NSApplication.ActivationPolicy { board || !diffs.isEmpty || !taskBoards.isEmpty ? .regular : .accessory }

    /// The sidebar's 작업판 counts and the task board windows need the boards read; nothing else does.
    var readsTaskBoards: Bool { board || !taskBoards.isEmpty }

    /// A test instance stays an accessory. Measured (T103): with `.canJoinAllSpaces` and `.fullScreenAuxiliary` its
    /// windows stayed off another app's full screen Space while the app was regular, and showed as an accessory.
    static func applied(_ policy: NSApplication.ActivationPolicy, test: Bool = testInstanceWindows != nil) -> NSApplication.ActivationPolicy {
        test ? .accessory : policy
    }

    @MainActor static func apply(_ policy: NSApplication.ActivationPolicy) {
        let policy = applied(policy)
        if NSApp.activationPolicy() != policy { NSApp.setActivationPolicy(policy) }
    }

    /// Opens a window from the menu bar: regular first, then activated, so the menu bar shows the app's menus
    /// at once; the window's appearing alone would switch only after it is up.
    @MainActor static func show(activates: Bool = testInstanceWindows == nil, _ open: () -> Void) {
        apply(.regular)
        open()
        if activates { NSApp.activate() }
    }
}

/// The history rows being resumed, by transcript path, until the board has their sessions.
struct SessionResumes: Equatable {
    private struct Resume: Equatable {
        /// Its tmux session, once made.
        var name: String?
        var target: AttachTarget?
    }
    private var started: [String: Resume] = [:]

    var names: [String: String] { started.compactMapValues(\.name) }

    /// What each resume's terminal attaches to, once tmux has told.
    var targets: [String: AttachTarget] { started.compactMapValues(\.target) }

    /// false while the row is already being resumed: a second click starts no second process on the conversation.
    mutating func begin(_ transcript: String) -> Bool {
        guard started[transcript] == nil else { return false }
        started[transcript] = Resume()
        return true
    }

    mutating func made(_ transcript: String, name: String) { started[transcript]?.name = name }

    /// Nothing for a resume that has ended meanwhile.
    mutating func found(_ transcript: String, _ target: AttachTarget) { started[transcript]?.target = target }

    mutating func end(_ transcript: String) { started[transcript] = nil }
}

/// The row of the session a resume's pane runs, once the board has it.
func resumedScreen(_ target: AttachTarget, in board: Board, home: String) -> RowID? {
    target.pane.flatMap { appScreen(of: handleOf(TmuxRef(session: target.session, window: target.window, pane: $0), pid: 0), in: board, home: home) }
}

/// What did not work, and why.
struct Failure: Equatable {
    var title: String
    var reason: String
}

/// How often the task boards are read while no board or task board window is open (T147, D#1).
let closedTaskBoardInterval: TimeInterval = 15

/// Whether to read the task boards now: whenever a window that shows them is open (every 5 s, and at once on ⌘R or
/// a pick); with none open, once `closedTaskBoardInterval` has passed since the last read.
func taskBoardReadDue(windowsOpen: Bool, last: Date?, now: Date) -> Bool {
    windowsOpen || last.map { now.timeIntervalSince($0) >= closedTaskBoardInterval } ?? true
}

enum FailureRoute { case sheet, notification }

/// On the board window while it is the key window, where the user is looking; in Notification Center otherwise,
/// the board behind another app or closed (T75 R4 L1).
func failureRoute(_ windows: OpenWindows) -> FailureRoute { windows.board && windows.boardKey ? .sheet : .notification }

enum FocusError: LocalizedError {
    case unreachable(String)
    case noWorkspace(String)
    var errorDescription: String? {
        switch self {
        case .unreachable(let h): "\(h)이(가) 보드에 없거나 앞으로 가져올 터미널이 없습니다."
        case .noWorkspace(let w): "resume할 수 없음: 세션의 워크스페이스가 없습니다(\(w))."
        }
    }
}

/// `team / worker` for a team worker, the card name otherwise.
func displayTitle(_ s: Session, in board: Board) -> String {
    for t in board.teams {
        if let w = t.workers.first(where: { $0.handle == s.handle }) { return "\(t.name) / \(w.cardName)" }
    }
    return s.cardName
}

func sessions(_ b: Board) -> [Session] {
    b.teams.flatMap { $0.workers.map(\.session) } + b.loose
}

extension Session {
    /// A list id unique across teams and loose. A handle alone repeats when two processes
    /// claim one pane; a pid alone repeats as 0 for workers with no recognized process.
    var rowID: String { "\(handle)#\(pid)" }
}

/// A task on one team's board.
struct TaskRef: Hashable {
    var team: String
    var task: String
}

/// The picked task's family over reads: the last answer stays when a read fails.
struct TaskFamilyState: Equatable {
    var ref: TaskRef
    var family: TaskFamily?
    var failure: TaskBoardFailure?
}

extension Optional where Wrapped == TaskFamilyState {
    func applying(_ read: Result<TaskFamily, TaskBoardFailure>, to ref: TaskRef) -> TaskFamilyState {
        var s = self ?? TaskFamilyState(ref: ref)
        switch read {
        case .success(let f): s.family = f; s.failure = nil
        case .failure(let e): s.failure = e
        }
        return s
    }
}
