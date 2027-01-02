import Foundation

// Which screens and actions get used: one line for each thing the user did, none for a screen the app drew by
// itself, in a file on this Mac. A line holds the time, a screen and an action, each name from the lists below, so
// it can never carry a path, a team, a worker or a task.

public enum ActionScreen: String, CaseIterable, Sendable {
    case board, taskBoard, diff, settings, dashboard, worker, session, bot, history, terminal, detail, editor, search
}

public enum ActionName: String, CaseIterable, Sendable {
    case open, period, advice, focus, resume, report, ticket, decision, file, link, save, files, text, pick
}

public enum ActionEvent: CaseIterable, Sendable {
    case boardOpened, taskBoardOpened, diffOpened, settingsOpened
    /// A screen of the board window picked: a team's worker, a session of no team, a bot, an ended session.
    case workerOpened, sessionOpened, botOpened, historyOpened
    case dashboardOpened, dashboardPeriodPicked, dashboardAdviceOpened
    case terminalFocused, terminalResumed
    /// The `아주 자세히` button, by what it writes again.
    case reportDetailAsked, ticketDetailAsked, decisionDetailAsked
    case editorFileOpened, editorLinkOpened, editorSaved
    case searchFilesOpened, searchTextOpened, searchResultPicked

    public var screen: ActionScreen {
        switch self {
        case .boardOpened: .board
        case .taskBoardOpened: .taskBoard
        case .diffOpened: .diff
        case .settingsOpened: .settings
        case .workerOpened: .worker
        case .sessionOpened: .session
        case .botOpened: .bot
        case .historyOpened: .history
        case .dashboardOpened, .dashboardPeriodPicked, .dashboardAdviceOpened: .dashboard
        case .terminalFocused, .terminalResumed: .terminal
        case .reportDetailAsked, .ticketDetailAsked, .decisionDetailAsked: .detail
        case .editorFileOpened, .editorLinkOpened, .editorSaved: .editor
        case .searchFilesOpened, .searchTextOpened, .searchResultPicked: .search
        }
    }

    public var action: ActionName {
        switch self {
        case .boardOpened, .taskBoardOpened, .diffOpened, .settingsOpened, .workerOpened, .sessionOpened, .botOpened, .historyOpened,
             .dashboardOpened: .open
        case .dashboardPeriodPicked: .period
        case .dashboardAdviceOpened: .advice
        case .terminalFocused: .focus
        case .terminalResumed: .resume
        case .reportDetailAsked: .report
        case .ticketDetailAsked: .ticket
        case .decisionDetailAsked: .decision
        case .editorFileOpened: .file
        case .editorLinkOpened: .link
        case .editorSaved: .save
        case .searchFilesOpened: .files
        case .searchTextOpened: .text
        case .searchResultPicked: .pick
        }
    }
}

public enum ActionLogPlace: Equatable, Sendable {
    case file(String)
    /// The test instance's dry run file: its actions never reach the user's log.
    case dryRun(String)
}

/// Beside the token sums' `usage/v1`, in a folder of its own.
public func actionLogPlace(_ env: [String: String] = ProcessInfo.processInfo.environment) -> ActionLogPlace {
    dryRunLog(env).map(ActionLogPlace.dryRun)
        ?? .file(homeDirectory(env) + "/Library/Application Support/ControlTower/actions/v1.log")
}

/// Appends `<ISO 8601 UTC time>\t<screen>\t<action>`. A line that cannot be written is dropped: the log never stops
/// what the user was doing.
public func recordAction(_ event: ActionEvent, at: Date = Date(), to place: ActionLogPlace) {
    let line = "\(at.formatted(.iso8601))\t\(event.screen.rawValue)\t\(event.action.rawValue)"
    switch place {
    case .file(let path):
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        recordDryRun(line, to: path)
    case .dryRun(let path):
        recordDryRun("action-log: " + line, to: path)
    }
}
