import os
import SwiftUI
import TowerCore

/// Sidebar of running sessions (teams, then Claude Code and Codex sessions) and history; detail of the selected row.
/// Grouping, wording and search live in Sidebar.swift.
struct BoardView: View {
    let tower: Tower
    @State private var query = ""
    @State private var filter = HistoryFilter.claude
    @State private var historyLimit = historyPageSize
    /// Where the board is and has been: the sidebar's selection and the picked task are its current screen.
    @State private var nav = ScreenHistory()
    /// Counts the shown screen's line picked again, which asks its terminal for its zoom again.
    @State private var repicks = 0
    /// The team screen whose line the user clicked, and how many times: its terminal takes the keyboard, so typing and
    /// the F keys go to it at once.
    @State private var keyboardScreen: Screen?
    @State private var keyboardRequests = 0
    @State private var askingSession = false
    @State private var askingBot = false
    /// Bumped to put the keyboard in the search field.
    @State private var searchFocus = 0
    /// The sidebar list that has the keyboard.
    @FocusState private var listKeyboard: SidebarPane?
    /// The window's editor and folder tree, under a live session's terminal (D#8 b: this window's own).
    @State private var ide = IdeState()
    @Environment(\.openWindow) private var openWindow
    @AppStorage(FontScale.storageKey) private var storedScale = FontScale.standard.value
    @AppStorage(OpenedTeams.storageKey) private var storedOpened = ""
    @AppStorage(SidebarSplit.storageKey) private var splitRatio = SidebarSplit.standard
    @Environment(\.controlActiveState) private var activeState

    private let home = homeDirectory()

    var body: some View {
        let models = tower.board.map(readModels)
        let model = models?.unsearched
        let title = model.map { screenTitle(nav.current, model: $0, history: tower.history, usage: tower.usage.report) }
        VStack(alignment: .leading, spacing: 0) {
            if let error = tower.myTeamError {
                MyTeamErrorLine(error: error).scaledFont(.callout).padding([.horizontal, .top])
            }
            if let board = tower.board, let models {
                content(board, models)
            } else {
                ProgressView("수집 중…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .scaledFont(.body)
        .frame(minWidth: 760, minHeight: 440)
        .navigationTitle(title?.title ?? "Control Tower")
        .navigationSubtitle(title?.subtitle ?? "")
        // every worktree's editor, the ones left with edits on another screen too
        .background(WindowEdited(edited: !IdeParking.unsaved.isEmpty))
        .onChange(of: tower.boardSelectRequest, initial: true) { _, request in
            guard let request else { return }
            go(Screen(request))
            // a notification, a menu bar line, the task board: the terminal takes the keys as from the sidebar,
            // but not when the request comes with a file to open in the editor
            if tower.ideOpenRequest == nil { typeInto(Screen(request)) }
            tower.boardSelectRequest = nil
        }
        .onChange(of: tower.appSelectRequest, initial: true) { _, request in
            guard let request else { return }
            let picks = tower.screenPicks
            go(Screen(request))
            tower.screenPicks = picks  // the app's own move: another started team's screen still opens after it
            tower.appSelectRequest = nil
        }
        .onChange(of: tower.ideOpenRequest, initial: true) { _, request in
            guard let request else { return }
            tower.ideOpenRequest = nil
            Task { await ide.take(request) }
        }
        .onChange(of: query) { historyLimit = historyPageSize }
        .onChange(of: filter) { historyLimit = historyPageSize }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button("뒤로", systemImage: "chevron.backward") { back() }
                    .disabled(!nav.canGoBack).help("뒤로 (⌘[)")
                Button("앞으로", systemImage: "chevron.forward") { forward() }
                    .disabled(!nav.canGoForward).help("앞으로 (⌘])")
            }
            ToolbarItem {
                SearchField(text: $query, prompt: "검색", focusRequest: searchFocus, onReturn: openFirstResult, onDown: stepIntoList)
                    .frame(width: 240)
                    .help("세션, 팀, 워크스페이스, 제목 (⌘F, ⌘K)")
            }
        }
        .background {
            FontScaleAlias(stored: $storedScale)
            // ⌘K, the menu's ⌘F under another key
            // not while the editor has the keyboard: ⌘K starts its chords (⌘K ⌘C), and a disabled button lets it pass
            Button("검색") { searchFocus += 1 }
                .keyboardShortcut(Shortcut.boardSearch)
                .disabled(EditorKeyFocus.shared.inKeyWindow)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .focusedSceneValue(\.windowNavigation, WindowNavigation(
            // nil where there is nowhere to go, so the menu items are off as the toolbar's are (R3 L1)
            back: WindowNavigation.step(nav.canGoBack) { back() },
            forward: WindowNavigation.step(nav.canGoForward) { forward() },
            search: { searchFocus += 1 },
            quickOpen: ide.canSearch ? { ide.search(.files) } : nil,
            findInFiles: ide.canSearch ? { ide.search(.text) } : nil,
            reload: {
                tower.reloadTaskBoards()
                if nav.current.row == .dashboard { Task { await tower.usage.refresh() } }
            },
            openDiff: model.flatMap { workspace(of: nav.current.row, $0) }.map { w in
                { openWindow(id: "diff", value: DiffTarget(workspace: w)) }
            },
            openTaskBoard: model.flatMap { taskBoardTeam(of: nav.current.row, $0) }.map { team in { openTaskBoard(team) } },
            showTerminal: viewSwitchHere.map { s in {
                ide.screens.show(editor: false, on: s.screen)
                typeInto(nav.current)
            } },
            showEditor: viewSwitchHere.map { s in { ide.screens.show(editor: true, on: s.screen) } },
            // the whole sidebar's lines, not a search's: a search would renumber them
            lines: (tower.board.map { numberedLines(sidebarModel(board: $0, history: [], query: "", filter: .claude, historyLimit: 0, home: home)) } ?? [])
                // go, not pick: a search would hide the line it goes to, so it ends
                .map { line in (title: line.title, go: {
                    go(Screen(line.id))
                    typeInto(Screen(line.id))
                }) }))
        .modifier(Confirmations(tower: tower, leaveBot: leaveBot))
        .environment(\.boardFontScale, scale.value)
        .background(BoardWindowBehavior())
        .alert(tower.failure?.title ?? "", isPresented: Binding { tower.failure != nil } set: { if !$0 { tower.failure = nil } },
               presenting: tower.failure) { _ in
            Button("확인") {}
        } message: { Text($0.reason) }
        .modifier(OnResumed(tower: tower, follow: followResumed, known: followed, followKnown: follow))
        .onChange(of: activeState, initial: true) { tower.windows.boardKey = activeState == .key }
        .onAppear {
            tower.windows.board = true
            logAction(.boardOpened)
        }
        .onChange(of: models.map { diffTotalKeys($0.list.teams, taskBoards: tower.taskBoardStatuses) { opened.isExpanded($0, query: query) } } ?? [],
                  initial: true) {
            tower.diffTotals.keys = $1
        }
        .onDisappear {
            tower.windows.board = false
            tower.diffTotals.keys = []
            // the window's editor goes, and its language servers with it (K12)
            ide.close()
        }
    }

    private var scale: FontScale { FontScale(stored: storedScale) }

    /// A row the board now knows the process of (`knownRow`) goes on without its terminal closing in between.
    private var selection: RowID { followed ?? nav.current.row }
    private var followed: RowID? { tower.board.flatMap { knownRow(of: nav.current.row, in: $0) } }

    private func readModels(_ board: Board) -> BoardModels {
        boardModels(board: board, history: tower.history, query: query, filter: filter, historyLimit: historyLimit, home: home,
                    taskBoards: tower.taskBoardStatuses, bots: tower.bots.list)
    }

    private var firstResult: RowID? { tower.board.flatMap { readModels($0).firstResult } }

    private func openFirstResult() -> Bool {
        guard let firstResult else { return false }
        pick(Screen(firstResult))
        typeInto(Screen(firstResult))
        return true
    }

    /// Gives the list the keyboard on the search's first result; with nothing typed, on the line of the screen shown.
    private func stepIntoList() -> Bool {
        let searching = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let line = searching ? firstResult : selection else { return false }
        // picking the line shown again would reset its tmux window's zoom
        if line != selection { pick(Screen(line)) }
        listKeyboard = SidebarPane.history.shown(line) == nil ? .live : .history
        return true
    }

    /// Goes to `screen` from outside the sidebar: a search could hide its row, a folded team hide it.
    private func go(_ screen: Screen, leavesTerminal: Bool = true) {
        query = ""
        reveal(screen.row)
        pick(screen, leavesTerminal: leavesTerminal)
    }

    private func leaveBot(_ id: String) {
        if nav.current.row == .bot(id) { go(Screen(.dashboard)) }
    }

    /// A screen the user chose, from the sidebar or a link to it. Back and forward return to one and are not noted.
    /// `leavesTerminal` false: its terminal already shows `screen`, and the user types there.
    private func pick(_ screen: Screen, leavesTerminal: Bool = true) {
        // every live row, whatever the search hides
        let rows = tower.board.map {
            sidebarModel(board: $0, history: [], query: "", filter: .claude, historyLimit: 0, home: home).liveRows
        } ?? []
        if let event = pickEvent(from: nav.current, to: screen, liveRows: rows) { logAction(event) }
        // the terminal is left with the screen: another row does not receive what the user types next
        if leavesTerminal, let terminal = AttachTerminalView.focused() {
            terminal.commitComposing()
            terminal.window?.makeFirstResponder(nil)
        }
        if screen == nav.current { repicks += 1 }
        tower.screenPicks += 1
        // a request for the keyboard is for the visit that made it: a terminal made again on a later visit to that
        // screen would take it as new
        keyboardScreen = nil
        nav.go(screen)
    }

    // back and forward drop the keyboard's request as `pick` does: it was for the visit that made it
    private func back() {
        keyboardScreen = nil
        nav.back()
    }

    private func forward() {
        keyboardScreen = nil
        nav.forward()
    }

    /// `screen`'s terminal takes the keyboard once it shows: the user types into it without a click. Nothing on a
    /// screen with no terminal.
    private func typeInto(_ screen: Screen) {
        if let board = tower.board {
            let rows = sidebarModel(board: board, history: [], query: "", filter: .claude, historyLimit: 0, home: home).liveRows
            guard terminalTakesKeyboard(screen, board: board, liveRows: rows, screens: ide.screens) else { return }
        }
        keyboardScreen = screen
        keyboardRequests += 1
    }

    /// What 터미널 and 편집기 act on in the screen shown.
    private var viewSwitchHere: ViewSwitch? {
        guard let board = tower.board else { return nil }
        let rows = sidebarModel(board: board, history: [], query: "", filter: .claude, historyLimit: 0, home: home).liveRows
        return viewSwitch(for: nav.current, board: board, liveRows: rows)
    }

    /// The folder a session row's diff is of; nil for the dashboard and task boards.
    private func workspace(of id: RowID, _ model: SidebarModel) -> String? {
        switch id {
        case .live: model.liveRows.first { $0.id == id }?.session.cwd
        case .history(let path): (model.history + tower.history).first { $0.transcriptPath == path }?.workspace
        case .dashboard, .bot, .team: nil
        }
    }

    /// The team whose task board the selected worker's (or the selected team's own) is; nil off a team or without a board.
    private func taskBoardTeam(of id: RowID, _ model: SidebarModel) -> String? {
        let selected: String? = if case .team(let name) = id { name } else { model.liveRows.first(where: { $0.id == id })?.teamName }
        guard let name = selected,
              model.teams.contains(where: { $0.name == name && $0.hasTaskBoard }) else { return nil }
        return name
    }

    /// Brings the team's task board window forward, opening it on `task` when one is given (T86).
    private func openTaskBoard(_ team: String, task: String? = nil) {
        openWindow(id: "taskBoard", value: tower.taskPicks.open(team, task: task))
    }

    private func content(_ board: Board, _ models: BoardModels) -> some View {
        let model = models.list
        return NavigationSplitView {
            GeometryReader { geo in
                let h = SidebarSplit.heights(total: geo.size.height, ratio: splitRatio)
                // each list's head sits above it on the sidebar's own material, not as a bar over its rows (T124, MU13 c);
                // the end of each list keeps a margin so its last row does not stop against the line (D11)
                VStack(spacing: 0) {
                    VStack(spacing: 0) {
                        sidebarHeader(model)
                        liveList(board, model).contentMargins(.bottom, SidebarSplit.endMargin, for: .scrollContent)
                    }
                    .frame(height: h.top)
                    SidebarDivider(top: h.top, total: geo.size.height, ratio: $splitRatio)
                    VStack(spacing: 0) {
                        historyHeader
                        historyList(model).contentMargins(.bottom, SidebarSplit.endMargin, for: .scrollContent)
                    }
                    .frame(height: h.bottom)
                }
            }
            .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 520)
        } detail: {
            DetailView(board: board, model: models.unsearched, history: tower.history, selection: selection,
                       starting: tower.launches.teams, repick: repicks,
                       keyboard: keyboardScreen == nav.current ? keyboardRequests : 0, home: home,
                       taskBoards: tower.taskBoards, resumes: tower.resumes.targets, bots: tower.bots, botTerminals: tower.botTerminals, actOnBot: tower.act, ide: ide,
                       openTask: { openTaskBoard($0.team, task: $0.task) },
                       openBoard: { openTaskBoard($0) }, openPane: { pane in
                           // F1 to F12 in a team's terminal: the worker of that pane, in the board as it is now
                           if let board = tower.board, let row = workerRow(ofPane: pane, in: board, home: home) {
                               go(Screen(row), leavesTerminal: false)
                               typeInto(Screen(row))
                           }
                       },
                       dashboard: DashboardView(
                           usage: tower.usage,
                           advisor: tower.advisor,
                           teams: board.teams,
                           openProject: { query = $0 },
                           openSession: { path in
                               usageSessionTarget(path, model: models.unsearched, history: tower.history).map { id in { go(Screen(id)) } }
                           },
                           sessionTitle: { path in tower.history.first { $0.transcriptPath == path }.map(historyTitle) }))
        }
    }

    private func paneSelection(_ pane: SidebarPane) -> Binding<RowID?> {
        // a list letting go of its row (a click on blank space) keeps the screen: the board always shows one
        Binding { pane.shown(selection) } set: { if let id = $0 { pick(Screen(id)) } }
    }

    private func liveList(_ board: Board, _ model: SidebarModel) -> some View {
        List(selection: paneSelection(.live)) {
            DashboardRow().tag(RowID.dashboard)
            Section {
                ForEach(model.bots, id: \.id) { bot in
                    BotRowView(name: bot.name, status: tower.bots.status(bot, asking: tower.botTerminals.asking.contains(bot.id))).tag(RowID.bot(bot.id))
                }
            } header: {
                HStack {
                    Text("bot").scaledFont(.callout, weight: .semibold)
                    Spacer()
                    Button("새 bot", systemImage: "plus") { askingBot = true }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                        .help("새 bot: 되풀이해서 알고 싶은 것을 정기 보고서로 받습니다")
                }
            }
            if model.teams.isEmpty && model.singles.isEmpty {
                Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "실행 중인 세션 없음" : "검색과 맞는 실행 중 세션 없음").foregroundStyle(.secondaryText)
            }
            // a team asked to start and not running yet holds a line at the top until the board sees it (T206 §2)
            ForEach(tower.launches.teams, id: \.self) { name in
                Section {} header: { LaunchingTeamLine(team: name) }
            }
            ForEach(model.teams, id: \.name) { team in
                Section(isExpanded: teamExpanded(team.name)) {
                    ForEach(team.rows, id: \.id) {
                        LiveRowView(row: $0, change: rowChange($0, totals: tower.diffTotals.byKey, board: board, taskBoards: tower.taskBoardStatuses))
                            .padding(.leading, TeamHeader.workerInset(scale.value)).tag($0.id)
                    }
                } header: {
                    TeamHeader(team: team, expanded: opened.isExpanded(team.name, query: query),
                               board: TaskBoardButtonState(counts: team.taskCounts, problem: tower.taskBoards[team.name]?.shownFailure.map {
                                   let p = taskBoardProblem($0, bin: myTeamBin); return "\(p.title)\n\(p.detail)" }),
                               openBoard: { openTaskBoard(team.name) }, toggle: { toggleTeam(team.name) },
                               pick: {
                                   pick(Screen(.team(team.name)))
                                   typeInto(Screen(.team(team.name)))
                               }, selected: selection == .team(team.name),
                               shuttingDown: tower.shutdowns.running.contains(team.name),
                               shutdown: { tower.askShutdown(team.name) })
                    .contextMenu {
                        if team.hasTaskBoard {
                            Button("작업판 열기") { openTaskBoard(team.name) }
                            Divider()
                        }
                        Button("팀 종료…", role: .destructive) { tower.askShutdown(team.name) }
                            .disabled(tower.shutdowns.running.contains(team.name))
                    }
                }
            }
            Section {
                ForEach(model.singles, id: \.id) { LiveRowView(row: $0).padding(.leading, TeamHeader.singleInset(scale.value)).tag($0.id) }
            }
        }
        .sheet(isPresented: $askingBot) { NewBotSheet(make: tower.makeBot) }
        .focused($listKeyboard, equals: .live)
        .contextMenu(forSelectionType: RowID.self) { rowMenu($0, model) } primaryAction: { rowAction($0, model) }
        .onKeyPress(.rightArrow) { arrow(unfold: true, model) }
        .onKeyPress(.leftArrow) { arrow(unfold: false, model) }
        .onKeyPress(.upArrow) { teamStep(up: true, model) }
        .onKeyPress(.downArrow) { teamStep(up: false, model) }
    }

    private func teamStep(up: Bool, _ model: SidebarModel) -> KeyPress.Result {
        switch teamArrowStep(up: up, selection: selection, model: model, expanded: { opened.isExpanded($0, query: query) }) {
        case .list: return .ignored
        case .stay: return .handled
        case .to(let line):
            pick(Screen(line))
            return .handled
        }
    }

    private func arrow(unfold: Bool, _ model: SidebarModel) -> KeyPress.Result {
        guard let team = teamForArrow(unfold: unfold, selection: selection, teams: model.teams,
                                      expanded: { opened.isExpanded($0, query: query) }) else { return .ignored }
        var o = opened
        o.set(team, expanded: unfold, query: query)
        guard o != opened else { return .ignored }
        storedOpened = o.stored
        return .handled
    }

    private func historyList(_ model: SidebarModel) -> some View {
        List(selection: paneSelection(.history)) {
            ForEach(model.history, id: \.transcriptPath) { h in
                HistoryRowView(h: h, now: Date(), home: home) { resume(h) }.tag(RowID.history(h.transcriptPath))
            }
            if model.historyRemaining > 0 {
                Button("더 보기 (남은 \(model.historyRemaining)개)") { historyLimit += historyPageSize }
                    .buttonStyle(.link)
            }
        }
        .focused($listKeyboard, equals: .history)
        .contextMenu(forSelectionType: RowID.self) { rowMenu($0, model) } primaryAction: { rowAction($0, model) }
    }

    @ViewBuilder
    private func rowMenu(_ ids: Set<RowID>, _ model: SidebarModel) -> some View {
        if let id = ids.first {
            ForEach(rowMenuItems(id, in: model), id: \.self) { item in
                Button(item.title, role: item == .bot(.delete) ? .destructive : nil) { perform(item, on: id, model) }
            }
        }
    }

    /// A double click or Return: the menu's first item.
    private func rowAction(_ ids: Set<RowID>, _ model: SidebarModel) {
        guard let id = ids.first, let first = rowMenuItems(id, in: model).first else { return }
        perform(first, on: id, model)
    }

    private func perform(_ item: RowMenuItem, on id: RowID, _ model: SidebarModel) {
        let row = model.liveRows.first { $0.id == id }
        switch item {
        case .open:
            // its screen, its terminal taking the keyboard: Return and a double click type straight into the session
            pick(Screen(id))
            typeInto(Screen(id))
        case .focus: if let row { tower.focus(row.session.handle) }
        case .diff: if let row { openWindow(id: "diff", value: DiffTarget(workspace: row.session.cwd)) }
        case .copyPath: if let row { copy(row.session.cwd) }
        case .copyResume: if let h = historyEntry(id, model) { copy(resumeCopyText(h)) }
        case .resume: if let h = historyEntry(id, model) { resume(h) }
        case .bot(let action): if let bot = model.bots.first(where: { .bot($0.id) == id }) { tower.act(action, on: bot) }
        }
    }

    /// The board has a resumed session: its screen follows the history row's, unless the user left that one.
    private func followResumed(_ rows: [String: RowID]) {
        guard case .history(let path) = nav.current.row, let row = rows[path] else { return }
        // the history row's terminal may be gone by now, and the keyboard with it: only a text field or an editor keeps it
        let takesKeyboard = arrivingTerminalTakesKeyboard(from: NSApp.keyWindow?.firstResponder, askedFrom: nil)
        keyboardScreen = nil
        reveal(row)
        nav.go(Screen(row))
        if takesKeyboard { typeInto(Screen(row)) }
    }

    private func follow(_ row: RowID) {
        let old = nav.current
        nav.rename(old.row, to: row)
        if keyboardScreen == old { keyboardScreen = nav.current }
    }

    /// The row's own screen shows the resume's terminal, which takes the keyboard.
    private func resume(_ h: HistorySession) {
        let screen = Screen(.history(h.transcriptPath))
        pick(screen)
        typeInto(screen)
        tower.open(h)
    }

    private var opened: OpenedTeams { OpenedTeams(stored: storedOpened) }

    private func teamExpanded(_ team: String) -> Binding<Bool> {
        Binding {
            opened.isExpanded(team, query: query)
        } set: { open in
            var o = opened
            o.set(team, expanded: open, query: query)
            storedOpened = o.stored
        }
    }

    private func toggleTeam(_ team: String) {
        var o = opened
        o.toggle(team, query: query)
        storedOpened = o.stored
    }

    /// A row picked outside the sidebar opens its folded team, so the selection shows.
    private func reveal(_ id: RowID) {
        guard let board = tower.board else { return }
        var o = opened
        o.reveal(id, in: board)
        if o != opened { storedOpened = o.stored }
    }

    /// The history list's bar, built like the running list's so both line up with the sidebar's edges: a section
    /// header sits on the list's own insets, which put a fixed-width picker right of the rows below it.
    private var historyHeader: some View {
        HStack {
            Text("기록 · 최근순").scaledFont(.headline, weight: .semibold)
            Spacer()
            Picker("기록 종류", selection: $filter) {
                Text("Claude").tag(HistoryFilter.claude)
                Text("Codex").tag(HistoryFilter.codex)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func sidebarHeader(_ model: SidebarModel) -> some View {
        HStack {
            Text("실행 중").scaledFont(.headline, weight: .semibold)
            Spacer()
            launchMenu(running: tower.board.map(runningTeams) ?? [])
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    /// 실행 (T206 §2, T208): 새 세션…, the single sessions that stopped, then the team configs in ~/teams, the team run last first, each with when it last ran; then
    /// the files that are not one, then 새 팀 만들기… and the folder. A team that runs or is being started is dimmed.
    private func launchMenu(running: Set<String>) -> some View {
        let list = tower.teamConfigList
        let last = lastRuns(tower.history)
        let now = Date()
        return Menu {
            Button("새 세션…") { askingSession = true }
            if tower.stoppedSessionList.isEmpty {
                Divider()
            } else {
                Section("지난 세션") {
                    ForEach(tower.stoppedSessionList.prefix(10), id: \.team) { stoppedSessionButton($0, now: now) }
                    if tower.stoppedSessionList.count > 10 {
                        Menu("더 오래된 세션") {
                            ForEach(tower.stoppedSessionList.dropFirst(10), id: \.team) { stoppedSessionButton($0, now: now) }
                        }
                    }
                }
            }
            if list.configs.isEmpty { Text("~/teams 에 팀 config가 없습니다") }
            ForEach(launchOrder(list.configs, last: last), id: \.path) { c in
                let launching = tower.launches.pending(c.team)
                Button { tower.launchTeam(c) } label: {
                    Text(c.team)
                    Text(tower.historyRead ? launchItemSubtitle(workers: tower.launchWorkers[c.team] ?? c.workers, last: last[c.team], running: running.contains(c.team),
                                                                launching: launching, now: now, group: c.group)
                                           : "기록 읽는 중 · 워커 \(c.workers)")
                }
                // before the first history read every team would look never run, and start without its conversations
                .disabled(running.contains(c.team) || launching || !tower.historyRead)
                .help(launchItemTooltip(c, last: last[c.team], running: running.contains(c.team), home: home, now: now))
            }
            if !list.unreadable.isEmpty {
                Divider()
                Section("읽지 못한 파일") {
                    ForEach(list.unreadable, id: \.file) { u in Text("\(u.file) — \(u.reason.rawValue)") }
                }
            }
            Divider()
            Button("새 팀 만들기…") { tower.newTeam() }
            Button("~/teams 폴더 열기") { tower.openTeamsFolder() }
        } label: {
            Label("실행", systemImage: "play")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .scaledFont(.callout)
        .help("새 세션은 고른 폴더에서 단일 세션을 엽니다. 팀을 고르면 ~/teams 의 config로 팀을 앱이 뒤에서 실행하고 그 화면을 엽니다 (터미널 창은 뜨지 않음). 새 팀 만들기는 Claude와 config를 씁니다")
        .sheet(isPresented: $askingSession) {
            NewSessionSheet(session: Binding { tower.newSession } set: { tower.newSession = $0 },
                            recent: recentFolders(tower.history), open: tower.openSession)
        }
    }

    private func stoppedSessionButton(_ s: StoppedSession, now: Date) -> some View {
        let launching = tower.launches.pending(s.team)
        return Button { tower.reopenSession(s) } label: {
            Text(abbreviate(s.folder, home: home))
            Text(stoppedSessionSubtitle(s, launching: launching, now: now))
        }
        .disabled(s.folderGone || launching)
    }

    /// The history entry a row stands for: itself, or the entry reading a live session's transcript.
    private func historyEntry(_ id: RowID, _ model: SidebarModel) -> HistorySession? {
        switch id {
        case .history(let path): model.history.first { $0.transcriptPath == path } ?? tower.history.first { $0.transcriptPath == path }
        case .live: model.liveRows.first { $0.id == id }?.matched
        case .dashboard, .bot, .team: nil
        }
    }
}

/// The line between the sidebar's two lists. A drag moves it from where it was when the drag began, so the
/// first move does not jump; the resize cursor is an AppKit cursor rect, which AppKit sets and clears itself.
private struct SidebarDivider: View {
    let top: CGFloat
    let total: CGFloat
    @Binding var ratio: Double
    @State private var dragFrom: CGFloat?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: SidebarSplit.line)
            .overlay {
                Color.clear
                    .frame(height: 7)
                    .contentShape(.rect)
                    .background(ResizeUpDownCursor())
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                let from = dragFrom ?? top
                                dragFrom = from
                                ratio = SidebarSplit.ratio(top: from + drag.translation.height, total: total)
                            }
                            .onEnded { _ in dragFrom = nil }
                    )
                    .help("끌어서 실행 중과 기록의 높이 조절")
            }
            .zIndex(1)  // the grab strip reaches 3 points into each list
    }
}

/// Shows the up-down resize cursor over its bounds and lets clicks through to the SwiftUI view above it.
struct ResizeUpDownCursor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Area() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Area: NSView {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// A team, drawn as one folder line rather than a worker, without a band or an outline
/// (T124, MU10, MU13, T184): the fold chevron, the name, the task board button, the worker count, the decisions
/// waiting, then each state's icon and number. When the name whole does not fit, the line gives way through the
/// densities (`TeamLineDensity`): words become icons, then the worker count goes, then the working count. What is
/// my turn goes last (T189): the name is cut to its first four characters (`nameShortWidth`) before the my-turn
/// counts are added into one, and cut further before any count is. It never wraps. The name is `.primary`; the gray marks are
/// `TaskColor.sidebarGray`, which reads 4.5:1 where `.secondary` does not in light (T132, DiffContrastTests). The insets stay as the band had them.
struct TeamHeader: View {
    let team: TeamGroup
    /// Whether the team's workers are listed under the line.
    let expanded: Bool
    let board: TaskBoardButtonState
    let openBoard: () -> Void
    /// A click on the chevron, or VoiceOver's action.
    let toggle: () -> Void
    /// A click on the rest of the line, or VoiceOver's action: the team's screen.
    let pick: () -> Void
    /// The team's screen is the one shown. A section header cannot be a list selection, so the line paints its own.
    var selected = false
    /// 팀 종료 has been confirmed and the team still runs: its counts give way to a spinner (T206 §1).
    var shuttingDown = false
    /// VoiceOver's 팀 종료 action, as the line's context menu has it.
    var shutdown: (() -> Void)?
    @Environment(\.boardFontScale) private var scale
    /// Wide enough for the chevron at `.callout` up to the largest font scale (R47).
    private static let iconWidth: CGFloat = 26

    /// Where the team's name starts past the header cell's leading edge: outer inset 6, band inset 6, icon, spacing 6.
    static func nameInset(_ scale: CGFloat) -> CGFloat { 6 + 6 + iconWidth * scale + 6 }
    /// A single terminal row's inset, so its name starts where the team's does: a row cell sits 2 points right
    /// of a header cell in the sidebar style (R47), and the row's status icon and 6 points come before its name.
    static func singleInset(_ scale: CGFloat) -> CGFloat { nameInset(scale) - 2 - StatusIconView.size(.body, scale: scale) - 6 }
    /// A worker's name starts half a step (8) past its team's.
    static func workerInset(_ scale: CGFloat) -> CGFloat { singleInset(scale) + 8 }

    /// The name's width at the board's font scale.
    static func nameWidth(_ name: String, scale: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .headline).pointSize * scale, weight: .semibold)
        return (name as NSString).size(withAttributes: [.font: font]).width.rounded(.up)
    }

    /// The width of a name cut short: its first four characters and an ellipsis, or the name whole when it is
    /// shorter than that.
    static func nameShortWidth(_ name: String, scale: CGFloat) -> CGFloat {
        min(nameWidth(name, scale: scale), nameWidth(String(name.prefix(4)) + "…", scale: scale))
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(.full)
            line(.icons)
            line(.compact)
            line(.noWorkers)
            line(.myTurn)
            line(.myTurn, shortName: true)
            line(.myTurnTotal, shortName: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .padding(.leading, 6)
        .textCase(nil)
        .background(selected ? Color.accentColor.opacity(0.25) : .clear, in: .rect(cornerRadius: 6))
        .contentShape(.rect)
        .onTapGesture(perform: pick)
        .help(shuttingDown ? "팀을 종료하는 중" : teamLineTooltip(team))
        // a section header is one accessibility element: the name carries the line's whole label, the task board's
        // counts or failure in it, and the button reaches VoiceOver as an action of that element
        .accessibilityElement(children: .contain)
    }

    /// `shortName`: the line counts as fitting with the name cut to `nameShortWidth`, and shows as much of the name
    /// as there is room for.
    private func line(_ density: TeamLineDensity, shortName: Bool = false) -> some View {
        let parts = teamLine(team, density)
        let whole = Self.nameWidth(team.name, scale: scale)
        return HStack(spacing: 6) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right").scaledFont(.callout, weight: .semibold)
                .foregroundStyle(TaskColor.sidebarGray)
                .frame(width: Self.iconWidth * scale, alignment: .leading)
                .contentShape(.rect)
                .onTapGesture(perform: toggle)
                .accessibilityHidden(true)
            Text(team.name).scaledFont(.headline, weight: .semibold).foregroundStyle(shuttingDown ? AnyShapeStyle(.secondaryText) : AnyShapeStyle(.primary)).lineLimit(1)
                .frame(idealWidth: shortName ? Self.nameShortWidth(team.name, scale: scale) : whole, maxWidth: whole, alignment: .leading)
                .accessibilityLabel(shuttingDown ? "\(team.name), 팀을 종료하는 중"
                                                 : teamLineLabel(team) + (team.hasTaskBoard ? ", " + board.spoken : ""))
                .accessibilityValue(expanded ? "펼침" : "접힘")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityAction(named: expanded ? "접기" : "펴기", toggle)
                .accessibilityAction(named: "팀 화면 열기", pick)
                .accessibilityActions {
                    if parts.board != nil { Button(board.label, action: openBoard) }
                    if let shutdown, !shuttingDown { Button("팀 종료", action: shutdown) }
                }
            // hidden from accessibility: left in, the header's one element presses it along with the fold
            if let form = parts.board {
                TaskBoardButton(state: board, showsWord: form == .words, open: openBoard).accessibilityHidden(true)
            }
            Group {
                switch parts.workersForm {
                case .words: Text("워커 \(parts.workers)").monospacedDigit()
                case .icon: count("person.2", parts.workers).help("워커 \(parts.workers)")
                case nil: EmptyView()
                }
                if parts.decisions > 0 && !shuttingDown { decisions(parts) }
            }
            .scaledFont(.callout).foregroundStyle(TaskColor.sidebarGray).fixedSize().accessibilityHidden(true)
            Spacer(minLength: 8)
            if shuttingDown {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else {
            HStack(spacing: 8) {
                ForEach(parts.statuses, id: \.badge.icon) { s in
                    HStack(spacing: 2) {
                        StatusIconView(badge: s.badge, style: .callout)
                        Text("\(s.count)").monospacedDigit()
                    }
                    .help("\(badgeLabel(s.badge)) \(s.count)")
                }
                if let n = parts.myTurnTotal, n > 0 {
                    count("tray.full.fill", n).foregroundStyle(.orange).help("내 차례 \(n)")
                }
            }
            .scaledFont(.callout).foregroundStyle(TaskColor.sidebarGray).fixedSize().accessibilityHidden(true)
            }
        }
    }

    private func count(_ symbol: String, _ n: Int) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
            Text("\(n)").monospacedDigit()
        }
    }

    /// A filled shape and a number, with words when there is room, not color alone (T116).
    @ViewBuilder
    private func decisions(_ parts: TeamLineParts) -> some View {
        switch parts.decisionsForm {
        case .words:
            Label("사용자 결정 \(parts.decisions)", systemImage: "person.fill.questionmark")
                .scaledFont(.caption1, weight: .bold).monospacedDigit()
                .foregroundStyle(TaskColor.onRed)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(TaskColor.pink, in: .capsule)
        case .icon:
            count("person.fill.questionmark", parts.decisions).foregroundStyle(TaskColor.pink)
                .help("사용자 결정 \(parts.decisions)")
        }
    }
}

/// The sidebar's first line: the usage dashboard.
private struct DashboardRow: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "rectangle.3.group").scaledFont(.body)
            Text("대시보드").scaledFont(.body, weight: .semibold)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("대시보드")
    }
}

struct BotRowView: View {
    let name: String
    let status: BotStatus?
    @Environment(\.boardFontScale) private var scale

    var body: some View {
        let size = StatusIconView.size(.body, scale: scale)
        HStack(spacing: 6) {
            icon(size).frame(width: size, height: size)
            Text(name).scaledFont(.body).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 8)
            if let status { Text(status.words).scaledFont(.caption1).foregroundStyle(.secondaryText).fixedSize() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([name, status?.words].compactMap { $0 }.joined(separator: ", "))
    }

    @ViewBuilder private func icon(_ size: CGFloat) -> some View {
        switch status {
        case .failed: symbol("exclamationmark.triangle.fill", size).foregroundStyle(.red)
        case .waiting: symbol("checklist.unchecked", size).foregroundStyle(.orange)
        case .asking: StatusIconView(badge: .waitingForUser(minutes: nil), style: .body)
        case .running: StatusIconView(badge: .working, style: .body)
        case .newReport: symbol("doc.text.fill", size).foregroundStyle(.blue)
        case .paused: symbol("pause.circle", size).foregroundStyle(.secondaryText)
        case nil: symbol("clock.badge.checkmark", size).foregroundStyle(.secondaryText)
        }
    }

    private func symbol(_ name: String, _ size: CGFloat) -> some View { Image(systemName: name).font(.system(size: size)) }
}

struct LiveRowView: View {
    let row: LiveRow
    var change: RowChange?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            if let change { line(change) }
            line(nil)
        }
        .help(([badgeLabel(row.badge), row.path] + (change.map { [$0.words] } ?? [])).joined(separator: "\n"))
        .overlay { if let change { spokenWhetherDrawnOrNot(change) } }
    }

    private func spokenWhetherDrawnOrNot(_ change: RowChange) -> some View {
        Color.clear.accessibilityElement().accessibilityLabel(change.words).allowsHitTesting(false)
    }

    private func line(_ change: RowChange?) -> some View {
        HStack(spacing: 6) {
            StatusIconView(badge: row.badge, style: .body, drawn: row.drawnIcon != nil)
            Text(row.title).scaledFont(.body).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
            if row.isCodexSingle {
                Text(agentName(.codex)).scaledFont(.caption1).foregroundStyle(.secondaryText)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .overlay(Capsule().strokeBorder(.secondaryText, lineWidth: 0.5)).fixedSize()
            }
            if let folder = row.shownFolder {
                Text(folder).scaledFont(.callout).foregroundStyle(.secondaryText).lineLimit(1)
            }
            Spacer(minLength: 8)
            if let change {
                HStack(spacing: 4) {
                    if !change.sharers.isEmpty { Image(systemName: "folder") }
                    Text(change.added).foregroundStyle(.green)
                    Text(change.removed).foregroundStyle(.red)
                }
                .scaledFont(.caption1).monospacedDigit().foregroundStyle(.secondaryText).fixedSize()
                .accessibilityHidden(true)
            }
            if let cache = row.session.cache { CacheExpiredMark(cache: cache) }
            Text(row.badge.elapsed).scaledFont(.caption1).foregroundStyle(.secondaryText).fixedSize()
        }
    }
}

private struct HistoryRowView: View {
    let h: HistorySession
    let now: Date
    let home: String
    /// The row's run button, the same as a double click on it; nil leaves it out.
    var run: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(historyTitle(h)).scaledFont(.callout).foregroundStyle(.primary).lineLimit(1)
                Text(historySubtitle(h)).scaledFont(.caption1).foregroundStyle(.secondaryText).lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            Text(relativeTime(h.updatedAt, now: now)).scaledFont(.caption1).foregroundStyle(.secondaryText).fixedSize()
            if let run {
                RunButton(label: "세션 실행", action: run)
                    .help("실행: 앱 안의 터미널에서 이 세션을 resume합니다(더블 클릭과 같음)")
            }
        }
        .help(historyTooltip(h, home: home))
    }
}

/// ▶: starts what a history line stands for, a team run or a session. The words are its tooltip and label.
private struct RunButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill").scaledFont(.caption1)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }
}

/// A modifier of its own: one more `onChange` in the board's body is too much for the type checker.
private struct OnResumed: ViewModifier {
    let tower: Tower
    let follow: ([String: RowID]) -> Void
    let known: RowID?
    let followKnown: (RowID) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: tower.resumedRows, initial: true) { _, rows in
            guard !rows.isEmpty else { return }
            tower.resumedRows = [:]
            follow(rows)
        }
        .onChange(of: known) { _, row in if let row { followKnown(row) } }
    }
}

private struct DetailView: View {
    let board: Board
    let model: SidebarModel
    /// Every history entry: a selected row paged out of `model.history` keeps its detail.
    let history: [HistorySession]
    let selection: RowID
    /// Teams 실행 has started and the board does not see run yet.
    let starting: [String]
    let repick: Int
    /// Non-zero while the shown team screen's line was the one clicked; a new value gives its terminal the keyboard.
    let keyboard: Int
    let home: String
    let taskBoards: [String: TaskBoardState]
    /// The terminals of the history rows being resumed, by transcript path.
    let resumes: [String: AttachTarget]
    let bots: Bots
    let botTerminals: BotTerminals
    let actOnBot: (BotAction, BotLine) -> Void
    let ide: IdeState
    /// Opens the task's team's task board window on it.
    let openTask: (TaskRef) -> Void
    /// Opens the team's task board window.
    let openBoard: (String) -> Void
    /// Shows the screen of the worker whose pane F1 to F12 picked in a team's terminal.
    let openPane: (String) -> Void
    let dashboard: DashboardView
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                switch selection {
                case .team(let name):
                    if let team = board.teams.first(where: { $0.name == name }) { teamDetail(team) } else { gone }
                case .live:
                    if let row = model.liveRows.first(where: { $0.id == selection }) { live(row) } else { gone }
                case .history(let path):
                    if let h = (model.history + history).first(where: { $0.transcriptPath == path }) { past(h) } else { empty }
                case .bot(let id):
                    if let bot = bots.list.first(where: { $0.id == id }) {
                        BotScreen(bot: bot, bots: bots, terminals: botTerminals, repick: repick, keyboard: keyboard,
                                  act: { actOnBot($0, bot) }).id(id)
                    } else { gone }
                case .dashboard:
                    dashboard
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    private var empty: some View {
        Text("세션을 선택하세요").foregroundStyle(.secondaryText).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var gone: some View {
        Text(goneReason(selection, starting: starting) ?? "세션을 선택하세요").foregroundStyle(.secondaryText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A team's line: its head, and its whole tmux window under it with the folder tree of its orchestrator's folder
    /// on the right; a file picked there opens the editor in the terminal's place. A team with no worker in tmux has
    /// the tree all the same, beside the editor.
    private func teamDetail(_ team: Team) -> some View {
        let screen = ViewSwitch.team(team.name)
        let target = attachTarget(team: team)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(team.name).scaledFont(.title2, weight: .bold).lineLimit(1)
                Pill(text: "my-team")
                Text("워커 \(team.workers.count)").scaledFont(.caption1).foregroundStyle(.secondaryText)
                if let target { ActiveWorkerLabel(team: team, window: "\(target.groupName):\(target.window)") }
                Spacer(minLength: 8)
                if target != nil { TerminalEditorSwitch(state: ide, screen: screen) }
                if team.hasTaskBoard {
                    Button("작업판 열기", systemImage: "checklist") { openBoard(team.name) }
                }
            }
            if let target, let root = teamTreeRoot(team) {
                IdeArea(root: root, at: board.at, state: ide, screen: screen,
                        terminal: AnyView(TerminalArea(target: target, picked: openPane, repick: repick, keyboard: keyboard)))
            } else {
                TeamWithoutTerminal(team: team, at: board.at, ide: ide)
            }
        }
        .padding(16)
    }

    /// A team's worker in tmux: its own terminal, its pane zoomed in the team's window, under a line with only 터미널,
    /// 편집기 and 변경 보기 (the window's title names the worker), and the folder tree on the right. Any other live
    /// session: its head and the rest.
    @ViewBuilder private func live(_ row: LiveRow) -> some View {
        if let worker = workerScreen(of: row, in: board) {
            VStack(spacing: 8) {
                WorkerScreenBar(state: ide, screen: worker.screen, report: row.workerReport) {
                    openWindow(id: "diff", value: DiffTarget(workspace: row.session.cwd))
                }
                IdeArea(root: row.session.cwd, worker: row.worker?.workerName, at: board.at, state: ide, screen: worker.screen,
                        terminal: AnyView(TerminalArea(target: worker.target, picked: openPane, repick: repick, keyboard: keyboard)))
            }
            .padding(16)
        } else {
            sessionDetail(row)
        }
    }

    private func sessionDetail(_ row: LiveRow) -> some View {
        let s = row.session
        let team = row.teamName.flatMap { n in board.teams.first { $0.name == n } }
        let sharers = workspaceSharers(row, in: board)
        return detailBody(
            title: row.title,
            badges: {
                if let team, let role = row.worker?.role { Pill(text: "\(team.name) · \(role)") }
                else if let team { Pill(text: team.name) }
                HStack(spacing: 4) {
                    StatusIconView(badge: row.badge, style: .callout, drawn: row.drawnIcon != nil)
                    Text(badgeLabel(row.badge)).scaledFont(.caption1).foregroundStyle(.secondaryText)
                }
                if let cache = s.cache { CacheStateBadge(cache: cache) }
            },
            facts: [
                ("에이전트", agentName(s.agent)),
                ("워크스페이스", abbreviate(s.cwd, home: home)),
                ("branch", row.matched?.branch ?? ""),
                ("tmux", s.tmux.map { t in
                    "\(t.session) · pane \(t.pane)" + (team.map { $0.attached ? " · attached" : " · detached" } ?? "")
                } ?? ""),
                (row.workerReport?.name ?? "", row.workerReport?.text ?? ""),
                ("메일", row.worker.map { mailSummary([$0], at: board.at) } ?? ""),
                ("diff 범위", diffScopeLabel(scope: nil, sharers: sharers)),
            ],
            workspace: s.cwd,
            conversation: [("나", s.lastUser), ("에이전트", s.lastAssistant)],
            ide: s.tmux != nil,
            attach: attachTarget(loose: s),
            tasks: workerTaskLine(row, team: team), worker: row.worker?.workerName)
    }

    private func past(_ h: HistorySession) -> some View {
        let attach = resumes[h.transcriptPath]
        return detailBody(
            title: historyTitle(h),
            badges: { Text(attach != nil ? "여는 중" : h.live ? "실행 중" : "종료됨").scaledFont(.caption1).foregroundStyle(.secondaryText) },
            facts: [
                ("에이전트", agentName(h.agent)),
                ("워크스페이스", abbreviate(h.workspace, home: home)),
                ("branch", h.branch ?? ""),
                ("최근 활동", fullTime(h.updatedAt)),
            ],
            workspace: h.workspace,
            conversation: [("최근 프롬프트", h.lastPrompt ?? "")],
            ide: attach != nil,
            attach: attach,
            tasks: nil)
    }

    /// The worker's unfinished tasks on its team's board (design §1, pm decision 6); nil without a board or a read.
    private func workerTaskLine(_ row: LiveRow, team: Team?) -> WorkerTaskLine? {
        guard let team, team.hasTaskBoard, let name = row.worker?.workerName,
              let status = taskBoards[team.name]?.status else { return nil }
        return WorkerTaskLine(team: team.name, tasks: workerTasks(name, in: status))
    }

    /// `ide`: a session in a tmux pane has its head over the IDE area, its `attach` terminal in the editor's place
    /// until a file opens; another scrolls, its recent conversation under the head.
    private func detailBody(title: String, @ViewBuilder badges: () -> some View,
                            facts: [(String, String)], workspace: String, conversation: [(String, String)],
                            ide: Bool, attach: AttachTarget?, tasks: WorkerTaskLine?,
                            worker: String? = nil) -> some View {
        let head = VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(title).scaledFont(.title2, weight: .bold).lineLimit(1)
                badges()
                Spacer(minLength: 8)
                if let attach { TerminalEditorSwitch(state: self.ide, screen: ViewSwitch.session(attach)) }
                OpenDiffButton { openWindow(id: "diff", value: DiffTarget(workspace: workspace)) }
            }
            if let tasks {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("작업").foregroundStyle(.secondaryText)
                    WorkerTasksView(line: tasks) { openTask(TaskRef(team: tasks.team, task: $0)) }
                }
            }
            DetailInfoView(facts: facts.filter { !$0.1.isEmpty })
        }
        return Group {
            if ide {
                VStack(alignment: .leading, spacing: 12) {
                    head
                    IdeArea(root: workspace, worker: worker, at: board.at, state: self.ide,
                            screen: attach.map(ViewSwitch.session),
                            terminal: attach.map { AnyView(TerminalArea(target: $0, repick: repick, keyboard: keyboard)) })
                        .frame(maxHeight: .infinity)
                }
                .padding(16)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        head
                        let talk = conversation.filter { !$0.1.isEmpty }
                        if !talk.isEmpty {
                            Divider()
                            Text("최근 대화").scaledFont(.headline, weight: .semibold)
                            ForEach(talk, id: \.0) { who, text in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(who).scaledFont(.caption1).foregroundStyle(.secondaryText)
                                    Text(text).textSelection(.enabled)
                                }
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// The worker whose pane is active in the team's terminal, read every second: F1 to F12, a click and a worker's line
/// change it inside tmux, where nothing tells the app. Nothing under a dry run with no test tmux socket, which would
/// read the user's server.
private struct ActiveWorkerLabel: View {
    let team: Team
    let window: String
    @State private var pane: String?

    var body: some View {
        // a stack, not a Group: an empty Group is no view, and its task would never start the first read
        HStack(spacing: 0) {
            if let name = pane.flatMap({ activeWorkerName($0, in: team) }) {
                Label(name, systemImage: "person.fill").scaledFont(.callout, weight: .semibold)
                    .help("팀 터미널에서 지금 고른 워커입니다")
            }
        }
        .task(id: window) {
            guard attachDryRun() == nil else { return }
            while !Task.isCancelled {
                let w = window
                pane = await Task.detached { readActivePane(w) }.value
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// A tmux window under a detail's head. Its terminal stays while the selection moves within one group.
struct TerminalArea: View {
    let target: AttachTarget
    /// A team's or a worker's: the pane F1 to F12 picks, to show its worker's screen.
    var picked: ((String) -> Void)?
    var repick = 0
    var keyboard = 0
    @State private var link = AttachLink()

    var body: some View {
        // a new group is a new client in a new view: ending one client and starting the next in the same
        // SwiftTerm view let the old one's exit report for the new
        AttachTerminal(target: target, link: link, repick: repick, keyboard: keyboard).id(target.groupName)
            .onAppear { link.picked = picked }
            // picking a row again after the client ended attaches anew, in the same group too
            .onChange(of: target) { link.gone = nil }
    }
}

/// The detail's facts folded to one line, "정보" and their values; open, the facts as a table. Open or folded is
/// one choice for every session, kept across launches.
struct DetailInfoView: View {
    let facts: [(String, String)]
    @AppStorage(DetailInfo.storageKey) private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(facts, id: \.0) { k, v in
                    GridRow {
                        Text(k).foregroundStyle(.secondaryText).lineLimit(1).fixedSize()
                        // a line cap: unbounded, a value asked for its least size grows a line every few characters,
                        // and that height became the board window's least height (T80)
                        Text(v).textSelection(.enabled).lineLimit(2).truncationMode(.middle).help(v)
                            .scaledFont(.body, design: monoFacts.contains(k) ? .monospaced : .default)
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 8) {
                Text("정보")
                if let summary = DetailInfo.summary(facts, expanded: expanded) {
                    Text(summary).scaledFont(.callout).foregroundStyle(.secondaryText).lineLimit(1).truncationMode(.middle)
                }
            }
        }
    }
}

enum DetailInfo {
    static let storageKey = "detailInfoExpanded"

    /// Beside "정보" while folded: each fact's value, in order. Open, the table shows them instead.
    static func summary(_ facts: [(String, String)], expanded: Bool) -> String? {
        expanded ? nil : facts.map(\.1).filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private struct Pill: View {
    let text: String

    var body: some View {
        Text(text).scaledFont(.caption1)
            .padding(.horizontal, 8).padding(.vertical, 2)
            .background(Color(nsColor: .quaternaryLabelColor), in: .capsule)
    }
}

/// Detail facts that are paths or identifiers.
private let monoFacts: Set = ["워크스페이스", "branch", "tmux"]

private struct BoardWindowBehavior: View {
    var body: some View {
        if testInstanceWindows == nil { FullScreenCapable() } else { TestWindowPlacement() }
    }
}

/// 변경 보기: a workspace's diff, read in its own window, never on a selection (T72). The screens' heads and a
/// worker's line have the same button.
struct OpenDiffButton: View {
    let open: () -> Void

    var body: some View {
        Button("변경 보기 (⌘D)", systemImage: "plus.forwardslash.minus", action: open)
            .help("이 워크스페이스의 diff와 폴더 트리를 새 창에서 봅니다")
    }
}

/// The line over a worker's screen, which has no head: 터미널 and 편집기, then 변경 보기, in a head's order, the same
/// whichever of the two shows.
struct WorkerScreenBar: View {
    let state: IdeState
    let screen: String
    /// `LiveRow.workerReport`, cut to the room the buttons leave; whole in its tooltip.
    var report: WorkerReport?
    let openDiff: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let report {
                let text = "\(report.name): \(report.text)"
                Label(text, systemImage: "exclamationmark.triangle").scaledFont(.callout).foregroundStyle(.secondaryText)
                    .lineLimit(1).help(text).layoutPriority(-1)
            }
            Spacer(minLength: 0)
            TerminalEditorSwitch(state: state, screen: screen)
            OpenDiffButton(open: openDiff)
        }
    }
}

/// Lets the board window take its own Space in full screen (green button, ⌃⌘F). Left to AppKit's own
/// choice, the board window of this menu bar app (LSUIElement) did not go full screen.
struct FullScreenCapable: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { makeProbe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    func makeProbe() -> NSView { Probe() }

    private static func allow(_ window: NSWindow?) {
        guard let window else { return }
        // at most one of each group may be set; SwiftUI marks the accessory app's board .auxiliary
        var behavior = window.collectionBehavior
        behavior.subtract([.fullScreenNone, .fullScreenAuxiliary, .auxiliary, .canJoinAllApplications])
        behavior.insert([.fullScreenPrimary, .primary])
        if behavior != window.collectionBehavior { window.collectionBehavior = behavior }
    }

    /// Each write the probe sees, at debug level: kept off the disk unless `log stream --level debug` asks for it.
    private static let log = Logger(subsystem: "local.control-tower", category: "fullscreen")

    /// Whether the board was in full screen when it went away. Closing ends the full screen space, and macOS puts a
    /// reopened window on the space in view, over a full screen Ghostty; a board closed in full screen goes back.
    static var defaults = UserDefaults.standard
    static let fullScreenKey = "boardFullScreen"
    /// How long after leaving full screen the window must still be up for that to be the user's choice: closing a
    /// full screen window leaves full screen too, with the window gone.
    static var settle: Duration = .seconds(1)

    private final class Probe: NSView {
        /// SwiftUI writes its own behavior back after the board mounts (T38b log), so each write is undone.
        private var rewrite: NSKeyValueObservation?
        private var observers: [NSObjectProtocol] = []
        private var restored = false

        override func viewDidMoveToWindow() {
            FullScreenCapable.allow(window)
            rewrite = window?.observe(\.collectionBehavior) { [weak window] _, _ in
                MainActor.assumeIsolated {
                    FullScreenCapable.log.debug("behavior written: \(window?.collectionBehavior.rawValue ?? 0, privacy: .public)")
                    FullScreenCapable.allow(window)
                }
            }
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            restored = false
            guard let window else { return }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { _ in
                    MainActor.assumeIsolated { FullScreenCapable.defaults.set(true, forKey: FullScreenCapable.fullScreenKey) }
                },
                center.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.keepWindowedIfStillUp() }
                },
                center.addObserver(forName: NSWindow.didBecomeMainNotification, object: window, queue: .main) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window, !self.restored else { return }
                        self.restored = true
                        if FullScreenCapable.defaults.bool(forKey: FullScreenCapable.fullScreenKey),
                           !window.styleMask.contains(.fullScreen) {
                            window.toggleFullScreen(nil)
                        }
                    }
                },
            ]
        }

        /// Left full screen: the user's choice if the window is still up a moment later, a close otherwise.
        private func keepWindowedIfStillUp() {
            Task { [weak self] in
                try? await Task.sleep(for: FullScreenCapable.settle)
                if self?.window?.isVisible == true { FullScreenCapable.defaults.set(false, forKey: FullScreenCapable.fullScreenKey) }
            }
        }
    }
}

/// The board's search box: AppKit's search field, with its clear button. `.searchable` cannot take the keyboard
/// from a shortcut before macOS 15 (`searchFocused`), and the package supports 14.
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    /// A new value puts the keyboard in the field.
    let focusRequest: Int
    /// What Return and ↓ do in the field; false leaves the key to the field.
    var onReturn: () -> Bool = { false }
    var onDown: () -> Bool = { false }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.sendsSearchStringImmediately = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.placeholderString != prompt { field.placeholderString = prompt }
        context.coordinator.onReturn = onReturn
        context.coordinator.onDown = onDown
        if field.stringValue != text { field.stringValue = text }
        if context.coordinator.focused != focusRequest {
            context.coordinator.focused = focusRequest
            field.window?.makeFirstResponder(field)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, focused: focusRequest) }

    @MainActor final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var focused: Int
        var onReturn: () -> Bool = { false }
        var onDown: () -> Bool = { false }

        init(text: Binding<String>, focused: Int) {
            self.text = text
            self.focused = focused
        }

        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSSearchField { text.wrappedValue = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.insertNewline(_:)): onReturn()
            case #selector(NSResponder.moveDown(_:)): onDown()
            default: false
            }
        }
    }
}

/// 팀 종료's confirmation: 취소 is the default button, so Return never shuts a team down; only 팀 종료 does.
private struct ShutdownConfirmation: ViewModifier {
    let tower: Tower

    func body(content: Content) -> some View {
        // closing the dialog (the binding's set, before or after a button's action, or any other way) only hides it;
        // 팀 종료 still finds the team it was asked about, and 취소 forgets it (TeamShutdowns)
        content.alert("“\(tower.shutdowns.asking ?? "")” 팀을 종료할까요?",
                      isPresented: Binding { tower.shutdowns.asking != nil } set: { if !$0 { tower.closeShutdown() } },
                      presenting: tower.shutdowns.asking) { team in
            Button("취소", role: .cancel) { tower.cancelShutdown() }
                .keyboardShortcut(.defaultAction)
            Button("팀 종료", role: .destructive) { tower.confirmShutdown(team) }
        } message: { team in
            Text(shutdownMessage(workers: tower.board?.teams.first { $0.name == team }?.workers.count ?? 0))
        }
    }
}

/// One modifier for both: two are too much for the type checker in the board's body.
private struct Confirmations: ViewModifier {
    let tower: Tower
    let leaveBot: (String) -> Void

    func body(content: Content) -> some View {
        content.modifier(ShutdownConfirmation(tower: tower)).modifier(BotDialogs(tower: tower, leave: leaveBot))
    }
}

private struct BotDialogs: ViewModifier {
    @Bindable var tower: Tower
    /// Leaves the screen of the bot with this id.
    let leave: (String) -> Void

    func body(content: Content) -> some View {
        content.sheet(item: $tower.renamingBot) { bot in RenameBotSheet(name: bot.name) { try tower.renameBot(bot, to: $0) } }
            .alert("“\(tower.deletingBot?.name ?? "")” bot을 지울까요?",
                   isPresented: Binding { tower.deletingBot != nil } set: { if !$0 { tower.deletingBot = nil } },
                   presenting: tower.deletingBot) { bot in
                Button("취소", role: .cancel) {}.keyboardShortcut(.defaultAction)
                Button("bot 지우기", role: .destructive) {
                    leave(bot.id)
                    tower.deleteBot(bot)
                }
            } message: { _ in
                Text("정기 실행을 멈추고 폴더를 휴지통으로 옮깁니다. 도는 실행과 터미널의 대화는 바로 끝납니다. "
                    + "휴지통에서 폴더를 되돌리면 bot도 돌아오고, 계획을 다시 승인해야 정기 실행을 합니다.")
            }
    }
}

/// A team 실행 asked to start, at the top of the running teams until the board sees it run.
private struct LaunchingTeamLine: View {
    let team: String
    @Environment(\.boardFontScale) private var scale

    var body: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini).frame(width: 26 * scale, alignment: .leading)
            Text(team).scaledFont(.headline, weight: .semibold).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 8)
            Text("띄우는 중").scaledFont(.callout).foregroundStyle(.secondaryText)
        }
        .padding(.horizontal, 6).padding(.vertical, 3).padding(.leading, 6)
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(team), 띄우는 중")
    }
}

/// The folder a team's screen shows the tree of: its orchestrator's, or its first worker's. nil for a team of none.
func teamTreeRoot(_ team: Team) -> String? {
    (team.workers.first { $0.role == "orchestrator" } ?? team.workers.first)?.session.cwd
}

/// A team's screen under its head when none of its workers is in tmux: why there is no terminal, and the editor with
/// the folder tree all the same, with no terminal to put in the editor's place.
struct TeamWithoutTerminal: View {
    let team: Team
    let at: String
    let ide: IdeState

    var body: some View {
        Text("tmux 안에서 도는 워커가 없어 터미널을 붙일 수 없습니다.").foregroundStyle(.secondaryText).padding(.vertical, 8)
        if let root = teamTreeRoot(team) { IdeArea(root: root, at: at, state: ide) } else { Spacer(minLength: 0) }
    }
}

