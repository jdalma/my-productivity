import Foundation

// Read-only tmux access. Nothing here may select, send keys to, or kill anything.

let paneFormat = [
    "#{session_name}", "#{window_id}", "#{pane_id}", "#{pane_pid}", "#{pane_dead}", "#{window_index}", "#{window_layout}",
    "#{@worker_name}", "#{\(appMark)}", "#{pane_title}", "#{pane_current_path}",
].joined(separator: "\t")

let clientFormat = "#{client_session}\t#{client_pid}\t#{client_tty}"

struct Pane: Decodable, Hashable {
    var session: String
    var window: String
    var pane: String
    var pid: Int
    var dead: Bool
    /// Where the pane is drawn, for the sidebar's order: its window's place in the session and the window's layout.
    var windowIndex: Int?
    var layout: String?
    var workerName: String?
    var appMark: String?
    var title: String
    var cwd: String
}

/// An attached tmux client; a session with one is focused in place instead of opening a new window.
public struct TmuxClient: Codable, Hashable, Sendable {
    public var session: String
    public var pid: Int
    public var tty: String

    public init(session: String, pid: Int, tty: String) {
        self.session = session
        self.pid = pid
        self.tty = tty
    }
}

private func fields(_ text: String) -> [[String]] {
    text.split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
}

func parsePanes(_ text: String) -> [Pane] {
    fields(text).map { f in
        let at = { (i: Int) in i < f.count ? f[i] : "" }
        return Pane(
            session: at(0), window: at(1), pane: at(2), pid: Int(at(3)) ?? 0, dead: at(4) == "1",
            windowIndex: Int(at(5)), layout: at(6).nonEmpty, workerName: at(7).nonEmpty, appMark: at(8).nonEmpty,
            // title is the only free-text field; rejoin in case it contains a tab
            title: f.count > 10 ? f[9..<(f.count - 1)].joined(separator: "\t") : "",
            cwd: f.last ?? ""
        )
    }
}

func parseClients(_ text: String) -> [TmuxClient] {
    fields(text).map { f in
        TmuxClient(session: f[0], pid: f.count > 1 ? Int(f[1]) ?? 0 : 0, tty: f.count > 2 ? f[2] : "")
    }
}

/// '' when there is no tmux binary, no server, or the command fails.
private func tmux(_ args: [String], prefix: [String] = towerTmux) -> String {
    guard let r = try? runCommand(prefix + args, timeout: 2), r.status == 0 else { return "" }
    return r.stdout
}

/// Every pane; [] with no tmux, no server, or a server with no session left ("no current target", as my-team's
/// team-liveness.js reads it); nil when tmux did not answer (its 2 s timeout, any other failure). A timeout is not
/// "no panes": every team would leave the board and its terminal close for one read (T157).
func listPanes(tmux prefix: [String] = towerTmux,
               run: ([String]) throws -> CommandResult = { try runCommand($0, timeout: 2) }) -> [Pane]? {
    guard let r = try? run(prefix + ["list-panes", "-a", "-F", paneFormat]) else { return [] }
    if r.status == 0 { return withoutAppGroups(parsePanes(r.stdout)) }
    let noPanes = ["no server running", "error connecting to", "no current target"]
    return noPanes.contains { r.stderr.contains($0) } ? [] : nil
}

/// The app's terminal session (`AttachTarget.groupName`) shares its group's panes, so tmux lists each of them twice. It is
/// the only one that lists them once the user's session is killed.
func withoutAppGroups(_ panes: [Pane]) -> [Pane] {
    let users = Dictionary(grouping: panes.filter { !isTheApps($0.session, mark: $0.appMark) }, by: \.pane).mapValues { Set($0.map(\.session)) }
    return panes.filter {
        guard let users = users[$0.pane] else { return true }
        return !isTheApps($0.session, mark: $0.appMark) && !(sessionShownUnmarked(by: $0.session).map(users.contains) ?? false)
    }
}

public func listClients() -> [TmuxClient] {
    parseClients(tmux(["list-clients", "-F", clientFormat]))
}

func capturePane(_ pane: String, lines: Int = 40) -> String {
    tmux(["capture-pane", "-p", "-S", "-\(lines)", "-t", pane])
}
