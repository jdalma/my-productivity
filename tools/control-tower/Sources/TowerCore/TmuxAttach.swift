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
    /// true: `pane` alone, zoomed (a team's worker); false: the whole window, unzoomed (a team); nil: the window's zoom
    /// as the user left it (a single session).
    public var zoom: Bool?

    public init(session: String, window: String, pane: String?, othersAttached: Bool, zoom: Bool? = nil) {
        self.session = session
        self.window = window
        self.pane = pane
        self.othersAttached = othersAttached
        self.zoom = zoom
    }

    /// The app's own session in the group. tmux turns `.` and `:` in a name into `_` and reads them in a target as
    /// separators, doubles a `\`, and reads a `#` in a new session's name as a format, so they are replaced here to keep
    /// the name the one the app asks for.
    /// It sorts after `session`, whatever that is: when a session's last window closes while a client is on another of its
    /// group that sorts before it, tmux 3.6a crashes, and every session on the server ends. `_` sorts after what it replaces.
    public var groupName: String {
        String(session.map { ".:\\#".contains($0) ? "_" : $0 }) + "-ct"
    }
}

/// The session option that says the app made a session. The name alone does not: the user may have given one the same.
let appMark = "@control-tower"

/// `mark` is `appMark` as a format reads it: that is the user's global option for a session without its own.
func isTheApps(_ session: String, mark: String?) -> Bool { mark?.isEmpty == false && session.hasSuffix("-ct") }

/// The session that one named `name` shows if a version of the app that named its own `ct-<session>` made it: that one
/// set no mark.
func sessionShownUnmarked(by name: String) -> String? {
    name.hasPrefix("ct-") ? String(name.dropFirst(3)) : nil
}

/// The team's whole window: nil when none of its workers is in tmux.
public func attachTarget(team: Team) -> AttachTarget? {
    team.workers.compactMap(\.session.tmux).first { !$0.window.isEmpty }
        .map { AttachTarget(session: team.sessionName, window: $0.window, pane: nil, othersAttached: team.attached, zoom: false) }
}

public func attachTarget(worker session: Session, team: Team) -> AttachTarget? {
    guard let t = session.tmux, !t.window.isEmpty else { return nil }
    return AttachTarget(session: t.session, window: t.window, pane: t.pane, othersAttached: team.attached, zoom: true)
}

public func attachTarget(loose session: Session) -> AttachTarget? {
    guard let t = session.tmux, !t.window.isEmpty else { return nil }
    return AttachTarget(session: t.session, window: t.window, pane: nil, othersAttached: session.inTerminal)
}

/// No shell parses this, so `;` is an argument of its own and a name with spaces or Hangul needs no quoting. `=`
/// asks for that session exactly: tmux would otherwise take another whose name starts with it. `has-session` goes
/// first because `new-session -t` with no such session makes a new group of that name and attaches to an empty shell,
/// and asks for the window in it and the pane too: with the pane gone, tmux would attach all the same and show another
/// one, and a session just made for a window that is not there would stay.
/// Not `new-session -A`: a session of the user's may have the app's name, and `destroy-unattached` would end it.
/// `show-options` fails on one without the app's mark, before anything is done to it; what it prints of the app's own
/// does not reach the terminal of a client that attaches. With no session of that name `if-shell` reads the format from
/// the session of another client, so it compares the name.
/// With `othersAttached` the app's client keeps out of the window's size, so the other client's layout stays.
/// `set-option` and `set-hook` without `-t` set the session just attached to: the mouse is on and the status bar off for the
/// app's session alone; the user's session and global options and hooks stay as they are. A pane the user clicks is
/// selected and takes the keys, and the window's layout stays: the app's session has no `after-select-pane` hook.
/// `set-hook -u` takes away the one an app that zoomed a clicked pane set on a session still attached to.
public func attachCommand(_ t: AttachTarget, tmux: [String] = towerTmux) -> [String] {
    let own = "=\(t.groupName):", name = t.groupName.replacing(#/[,}]/#) { "#\($0.output)" }
    let make = [["new-session", "-d", "-t", "=" + t.session, "-s", t.groupName], ["set-option", "-t", own, appMark, "1"]]
        .map(shellCommandLine).joined(separator: " ; ")
    return tmux + ["-u", "has-session", "-t", "=\(t.session):\(t.window)", ";"] + (t.pane.map { ["has-session", "-t", $0, ";"] } ?? [])
        + ["if-shell", "-F", "-t", own, "#{==:#{session_name},\(name)}", "", make, ";",
           "show-options", "-t", own, appMark, ";", "attach-session"]
        + (t.othersAttached ? ["-f", "ignore-size"] : [])
        + ["-t", own + t.window, ";", "set-option", "destroy-unattached", "on",
           ";", "set-option", "mouse", "on", ";", "set-option", "status", "off", ";", "set-hook", "-u", "after-select-pane"]
        + (t.pane.map { [";", "select-pane", "-t", $0] } ?? [])
        + zoomArguments(t)
}

/// The zoom `t` asks for, after its pane is selected, as `;`-joined arguments of one tmux command line.
private func zoomArguments(_ t: AttachTarget) -> [String] {
    switch (t.zoom, t.pane) {
    case (true, let pane?): [";"] + Array(zoomPaneCommand(pane, tmux: []).drop { $0 != "if-shell" })
    case (false, _): [";"] + unzoomCommand("\(t.groupName):\(t.window)", tmux: [])
    default: []
    }
}

/// The zoom `t` asks for, as commands on their own: what a line picked again sends, its screen being shown already.
public func zoomCommands(_ t: AttachTarget, tmux: [String] = towerTmux) -> [[String]] {
    switch (t.zoom, t.pane) {
    case (true, let pane?): [zoomPaneCommand(pane, tmux: tmux)]
    case (false, _): [unzoomCommand(t.window, tmux: tmux)]
    default: []
    }
}

/// Shows every pane of `window` again: undoes a zoom, and does nothing to a window that is not zoomed. On its own it
/// takes the window's id alone, which needs no session of the app's.
public func unzoomCommand(_ window: String, tmux: [String] = towerTmux) -> [String] {
    tmux + ["if-shell", "-F", "-t", window, "#{window_zoomed_flag}", "resize-pane -Z -t \(window)"]
}

/// The active pane of `window` (the app's grouped session's `<session>-ct:@N`), which F1 to F12, a click and a worker's
/// line change.
public func activePaneCommand(_ window: String, tmux: [String] = towerTmux) -> [String] {
    tmux + ["display-message", "-p", "-t", window, "#{pane_id}"]
}

/// Reads the active pane of `window`; nil when tmux does not answer.
public func readActivePane(_ window: String, tmux: [String] = towerTmux) -> String? {
    guard let r = try? runCommand(activePaneCommand(window, tmux: tmux), timeout: 5), r.status == 0 else { return nil }
    return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
}

/// The worker of `team` whose pane is `pane`; nil for one of no worker (my-team's monitor).
public func activeWorkerName(_ pane: String, in team: Team) -> String? {
    team.workers.first { $0.session.tmux?.pane == pane || $0.paneId == pane }?.workerName
}

public func selectPaneCommand(_ pane: String, tmux: [String] = towerTmux) -> [String] {
    tmux + ["select-pane", "-t", pane]
}

/// What moves an attached client from `old` to `new` without a new client: nil when `new` is another group's.
/// Two teams in one user session share a group, so a new window is selected as well as a new pane.
public func followCommands(from old: AttachTarget, to new: AttachTarget, tmux: [String] = towerTmux) -> [[String]]? {
    guard old.groupName == new.groupName else { return nil }
    let window = new.window != old.window ? [tmux + ["select-window", "-t", "\(new.groupName):\(new.window)"]] : []
    switch (new.zoom, new.pane) {
    case (true, let pane?) where pane != old.pane || old.zoom != true: return window + [zoomPaneCommand(pane, tmux: tmux)]
    case (false, _) where old.zoom != false || new.window != old.window:
        return window + [unzoomCommand(new.window, tmux: tmux)]
    default: return window + (new.pane.flatMap { $0 != old.pane ? [selectPaneCommand($0, tmux: tmux)] : nil } ?? [])
    }
}

/// Selects `pane` and zooms it. A zoomed window stays zoomed when another pane is selected, so it is not zoomed again:
/// `resize-pane -Z` would undo it.
public func zoomPaneCommand(_ pane: String, tmux: [String] = towerTmux) -> [String] {
    tmux + ["select-pane", "-t", pane, ";", "if-shell", "-F", "-t", pane, "#{window_zoomed_flag}", "", "resize-pane -Z -t \(pane)"]
}

public let numberedPanesFormat = "#{pane_id}\t#{@worker_name}\t#{window_layout}"

/// The window's worker panes in reading order, top to bottom then left to right, the first twelve: F1 to F12.
/// A pane with no `@worker_name` (my-team's monitor) is left out. Where a pane is comes from `window_layout`, which
/// keeps the layout a zoomed window goes back to; `pane_top` and `pane_left` give a zoomed pane 0,0.
/// `output` is `list-panes -F numberedPanesFormat`.
public func numberedPanes(_ output: String) -> [String] {
    let lines = output.split(whereSeparator: \.isNewline).map { $0.split(separator: "\t", omittingEmptySubsequences: false) }
    let workers = Set(lines.filter { $0.count == 3 && !$0[1].isEmpty }.map { String($0[0]) })
    guard let layout = lines.first.flatMap({ $0.count == 3 ? String($0[2]) : nil }) else { return [] }
    return Array(panesInReadingOrder(layout: layout).filter(workers.contains).prefix(12))
}

/// The panes of a `window_layout` (`%N`), top to bottom then left to right. tmux 3.8 writes the layout as JSON
/// (`{"V":2,"L":…}`, a pane a node with `"t":"p"`); older ones as text.
public func panesInReadingOrder(layout: String) -> [String] {
    let places = layout.hasPrefix("{") ? jsonLayoutPanes(layout) : textLayoutPanes(layout)
    return places.sorted { ($0.top, $0.left) < ($1.top, $1.left) }.map(\.pane)
}

private typealias PanePlace = (top: Int, left: Int, pane: String)

private func textLayoutPanes(_ layout: String) -> [PanePlace] {
    // a pane is WIDTHxHEIGHT,LEFT,TOP,ID; a cell that splits further has no ID and is followed by { or [
    layout.matches(of: #/\d+x\d+,(\d+),(\d+),(\d+)(?![\dx])/#)
        .map { m in (top: Int(m.2)!, left: Int(m.1)!, pane: "%" + m.3) }
}

private func jsonLayoutPanes(_ layout: String) -> [PanePlace] {
    guard let root = (try? JSONSerialization.jsonObject(with: Data(layout.utf8))) as? [String: Any],
          let top = root["L"] as? [String: Any] else { return [] }
    func panes(_ node: [String: Any]) -> [PanePlace] {
        if node["t"] as? String == "p" {
            guard let x = node["x"] as? Int, let y = node["y"] as? Int, let id = node["I"] as? String else { return [] }
            return [(top: y, left: x, pane: id)]
        }
        return (node["c"] as? [[String: Any]] ?? []).flatMap(panes)
    }
    return panes(top)
}

public func sizeCommand(clientTTY: String, ignore: Bool, tmux: [String] = towerTmux) -> [String] {
    tmux + ["refresh-client", "-t", clientTTY, "-f", ignore ? "ignore-size" : "!ignore-size"]
}

/// Where the terminal's tmux commands are recorded instead of run. A test instance's terminal attaches to the
/// instance's own server (`TOWER_TMUX_SOCKET`), which is no one else's; without a socket it would reach the user's.
public func attachDryRun(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
    env["TOWER_TMUX_SOCKET"].nonEmpty == nil ? dryRunLog(env) : nil
}

public let listGroupSessionsFormat = "#{session_name}\t#{session_attached}\t#{session_group}\t#{\(appMark)}"

/// The app's sessions nobody is attached to, left by an app that did not get to clean up.
/// `output` is `list-sessions -F listGroupSessionsFormat`.
public func staleGroupSessions(_ output: String) -> [String] {
    let sessions = output.split(whereSeparator: \.isNewline).map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
        .filter { $0.count == 4 }
    let groups = Dictionary(sessions.map { ($0[0], $0[2]) }, uniquingKeysWith: { $1 })
    return sessions.filter { s in
        guard s[1] == "0", !s[2].isEmpty else { return false }
        return isTheApps(s[0], mark: s[3]) || sessionShownUnmarked(by: s[0]).map { $0 == s[2] || groups[$0] == s[2] } == true
    }.map { $0[0] }
}

/// The tty of the app's own client on its grouped session, which `sizeCommand` names; nil when it is not attached.
public func appClientTTY(group: String, tmux: [String] = towerTmux) -> String? {
    guard let r = try? runCommand(tmux + ["list-clients", "-t", "=" + group, "-F", "#{client_tty}"], timeout: 5), r.status == 0 else { return nil }
    return r.stdout.split(whereSeparator: \.isNewline).first.map(String.init)
}

/// The numbered panes of `window` (`@N`); nil when tmux does not answer.
public func readNumberedPanes(window: String, tmux: [String] = towerTmux) -> [String]? {
    guard let r = try? runCommand(tmux + ["list-panes", "-t", window, "-F", numberedPanesFormat], timeout: 5), r.status == 0 else { return nil }
    return numberedPanes(r.stdout)
}

/// Reads the server's sessions and picks the stale ones; empty when there is no server.
public func readStaleGroupSessions(tmux: [String] = towerTmux) -> [String] {
    guard let r = try? runCommand(tmux + ["list-sessions", "-F", listGroupSessionsFormat], timeout: 5), r.status == 0 else { return [] }
    return staleGroupSessions(r.stdout)
}
