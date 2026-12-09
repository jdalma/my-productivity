import Foundation

/// What the app attaches to: one tmux window, through a grouped session of its own.
public struct AttachTarget: Hashable, Sendable {
    /// The session to group with: `Team.sessionName`, or the loose session's `TmuxRef.session`.
    public var session: String
    /// The window id, `@N`.
    public var window: String
    /// A worker row: the pane to make active. A team row and a single session leave the window's own active pane.
    public var pane: String?
    /// Another client (Ghostty) is on `session`: `Team.attached`, or `Session.inTerminal` for a loose session.
    public var othersAttached: Bool

    public init(session: String, window: String, pane: String?, othersAttached: Bool) {
        self.session = session
        self.window = window
        self.pane = pane
        self.othersAttached = othersAttached
    }

    /// The app's own session in the group. tmux turns `.` and `:` in a name into `_` and reads them in a target as
    /// separators, so they are replaced here to keep the name the one the app asks for.
    public var groupName: String {
        "ct-" + String(session.map { ".:".contains($0) ? "_" : $0 })
    }
}

/// The team's whole window: nil when none of its workers is in tmux.
public func attachTarget(team: Team) -> AttachTarget? {
    team.workers.compactMap(\.session.tmux).first { !$0.window.isEmpty }
        .map { AttachTarget(session: team.sessionName, window: $0.window, pane: nil, othersAttached: team.attached) }
}

public func attachTarget(worker session: Session, team: Team) -> AttachTarget? {
    guard let t = session.tmux, !t.window.isEmpty else { return nil }
    return AttachTarget(session: t.session, window: t.window, pane: t.pane, othersAttached: team.attached)
}

public func attachTarget(loose session: Session) -> AttachTarget? {
    guard let t = session.tmux, !t.window.isEmpty else { return nil }
    return AttachTarget(session: t.session, window: t.window, pane: nil, othersAttached: session.inTerminal)
}

/// No shell parses this, so `;` is an argument of its own and a name with spaces or Hangul needs no quoting. `=`
/// asks for that session exactly: tmux would otherwise take another whose name starts with it. `has-session` goes
/// first because `new-session -t` with no such session makes a new group of that name and attaches to an empty shell.
/// With `othersAttached` the app's client keeps out of the window's size, so the other client's layout stays.
/// `set-option` without `-t` sets the session just made: the mouse is on for the app's session alone, and the user's
/// session and global options stay as they are.
public func attachCommand(_ t: AttachTarget, tmux: [String] = towerTmux) -> [String] {
    tmux + ["-u", "has-session", "-t", "=" + t.session, ";", "new-session", "-A"] + (t.othersAttached ? ["-f", "ignore-size"] : [])
        + ["-t", "=" + t.session, "-s", t.groupName, ";", "set-option", "destroy-unattached", "on",
           ";", "set-option", "mouse", "on", ";", "select-window", "-t", "\(t.groupName):\(t.window)"]
        + (t.pane.map { [";", "select-pane", "-t", $0] } ?? [])
}

public func selectPaneCommand(_ pane: String, tmux: [String] = towerTmux) -> [String] {
    tmux + ["select-pane", "-t", pane]
}

/// A worker screen's "터미널에서 보기": the team screen to open, and what runs before it. The team's terminal attaches
/// without choosing a pane, so the pane made active here is the one it shows.
public struct TerminalJump: Equatable, Sendable {
    public var team: String
    public var commands: [[String]]
}

/// nil: the worker is in no tmux pane, so the team's terminal has nothing of it to show.
public func terminalJump(worker session: Session, team: Team, tmux: [String] = towerTmux) -> TerminalJump? {
    guard let pane = session.tmux?.pane, !pane.isEmpty else { return nil }
    return TerminalJump(team: team.name, commands: [selectPaneCommand(pane, tmux: tmux)])
}

/// What moves an attached client from `old` to `new` without a new client: nil when `new` is another group's.
/// Two teams in one user session share a group, so a new window is selected as well as a new pane.
public func followCommands(from old: AttachTarget, to new: AttachTarget, tmux: [String] = towerTmux) -> [[String]]? {
    guard old.groupName == new.groupName else { return nil }
    return (new.window != old.window ? [tmux + ["select-window", "-t", "\(new.groupName):\(new.window)"]] : [])
        + (new.pane.flatMap { $0 != old.pane ? [selectPaneCommand($0, tmux: tmux)] : nil } ?? [])
}

public func sizeCommand(clientTTY: String, ignore: Bool, tmux: [String] = towerTmux) -> [String] {
    tmux + ["refresh-client", "-t", clientTTY, "-f", ignore ? "ignore-size" : "!ignore-size"]
}

/// Where the terminal's tmux commands are recorded instead of run. A test instance's terminal attaches to the
/// instance's own server (`TOWER_TMUX_SOCKET`), which is no one else's; without a socket it would reach the user's.
public func attachDryRun(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    env["TOWER_TMUX_SOCKET"].nonEmpty == nil ? dryRunLog(env) : nil
}

public let listGroupSessionsFormat = "#{session_name}\t#{session_attached}\t#{session_grouped}"

/// The app's sessions nobody is attached to, left by an app that did not get to clean up.
/// `output` is `list-sessions -F listGroupSessionsFormat`.
public func staleGroupSessions(_ output: String) -> [String] {
    output.split(whereSeparator: \.isNewline).compactMap { line in
        let f = line.split(separator: "\t", omittingEmptySubsequences: false)
        return f.count == 3 && f[0].hasPrefix("ct-") && f[1] == "0" && f[2] == "1" ? String(f[0]) : nil
    }
}

/// The tty of the app's own client on its grouped session, which `sizeCommand` names; nil when it is not attached.
public func appClientTTY(group: String, tmux: [String] = towerTmux) -> String? {
    guard let r = try? runCommand(tmux + ["list-clients", "-t", "=" + group, "-F", "#{client_tty}"], timeout: 5), r.status == 0 else { return nil }
    return r.stdout.split(whereSeparator: \.isNewline).first.map(String.init)
}

/// Reads the server's sessions and picks the stale ones; empty when there is no server.
public func readStaleGroupSessions(tmux: [String] = towerTmux) -> [String] {
    guard let r = try? runCommand(tmux + ["list-sessions", "-F", listGroupSessionsFormat], timeout: 5), r.status == 0 else { return [] }
    return staleGroupSessions(r.stdout)
}
