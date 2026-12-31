import Foundation
import Testing
@testable import TowerCore

private let tmux = ["/t/tmux", "-S", "/t/sock"]

private func session(_ pane: String, window: String = "@5", in name: String = "my-team-x") -> Session {
    Session(handle: "pane:\(name):\(pane)", agent: .claude, pid: 1, cwd: "/w", startedAt: nil, status: .wait, myTurn: false,
            since: nil, permissionPrompt: false, title: "", tmux: TmuxRef(session: name, window: window, pane: pane),
            transcript: nil, lastUser: "", lastAssistant: "", termProgram: nil)
}

private func worker(_ s: Session) -> Worker {
    Worker(session: s, workerName: "w", role: nil, description: "", paneId: s.tmux?.pane ?? "", alive: true, spool: 0, inbox: 0,
           sentPending: 0, oldestPendingAt: nil, stateFile: nil)
}

private func team(_ workers: [Session], attached: Bool = true) -> Team {
    Team(name: "x", sessionName: "my-team-x", startedAt: nil, attached: attached, workers: workers.map(worker))
}

@Test func aTeamRowAttachesItsWholeWindowWithoutChoosingAPane() {
    let t = AttachTarget(session: "my-team-x", window: "@5", pane: nil, othersAttached: false)
    #expect(attachCommand(t, tmux: tmux) == tmux + [
        "-u", "has-session", "-t", "=my-team-x:@5", ";",
        "if-shell", "-F", "-t", "=my-team-x-ct:", "#{==:#{session_name},my-team-x-ct}", "",
        "'new-session' '-d' '-t' '=my-team-x' '-s' 'my-team-x-ct' ; 'set-option' '-t' '=my-team-x-ct:' '@control-tower' '1'", ";",
        "show-options", "-t", "=my-team-x-ct:", "@control-tower", ";",
        "attach-session", "-t", "=my-team-x-ct:@5", ";",
        "set-option", "destroy-unattached", "on", ";", "set-option", "mouse", "on", ";", "set-option", "status", "off", ";",
        "set-hook", "-u", "after-select-pane",
    ])
}

@Test func aWorkerRowAlsoMakesItsPaneActive() {
    let t = AttachTarget(session: "my-team-x", window: "@5", pane: "%7", othersAttached: false)
    #expect(attachCommand(t, tmux: tmux).suffix(4) == [";", "select-pane", "-t", "%7"])
    #expect(attachCommand(t, tmux: tmux).dropFirst(tmux.count + 5).prefix(3) == ["has-session", "-t", "%7"], "asked for before the client attaches")
}

@Test func aSingleSessionAttachesItsWindow() throws {
    let t = try #require(attachTarget(loose: session("%3", window: "@2", in: "solo")))
    #expect(t == AttachTarget(session: "solo", window: "@2", pane: nil, othersAttached: true))
    #expect(attachCommand(t, tmux: tmux).contains("=solo-ct:@2"))
}

@Test func theAppKeepsOutOfTheWindowSizeOnlyWhileAnotherClientIsAttached() {
    func argv(_ others: Bool) -> [String] {
        attachCommand(AttachTarget(session: "s", window: "@1", pane: nil, othersAttached: others), tmux: tmux)
    }
    #expect(argv(true).contains("ignore-size"))
    #expect(argv(true).firstIndex(of: "-f") == argv(true).firstIndex(of: "attach-session").map { $0 + 1 })
    #expect(!argv(false).contains("-f") && !argv(false).contains("ignore-size"))
}

@Test func aNameWithSeparatorsSpacesOrHangulStaysOneArgument() {
    let t = AttachTarget(session: "a.b:c 한글", window: "@1", pane: "%2", othersAttached: false)
    #expect(t.groupName == "a_b_c 한글-ct")
    for name in ["a.b", "a:b", "a#b", "a\\b", "a}b", "~"] {
        let group = AttachTarget(session: name, window: "@1", pane: nil, othersAttached: false).groupName
        #expect(name.utf8.lexicographicallyPrecedes(group.utf8), "\(group) sorts before \(name): tmux 3.6a would crash")
    }
    let argv = attachCommand(t, tmux: tmux)
    #expect(argv.contains("=a.b:c 한글:@1") && argv.contains("=a_b_c 한글-ct:@1"))
    #expect(argv.contains("'new-session' '-d' '-t' '=a.b:c 한글' '-s' 'a_b_c 한글-ct' ; 'set-option' '-t' '=a_b_c 한글-ct:' '@control-tower' '1'"),
            "tmux reads this one as a command line")
    #expect(argv.filter { $0 == ";" }.count == 9)
}

@Test func theCommandsAfterAttachingAreArgvToo() {
    #expect(selectPaneCommand("%4", tmux: tmux) == tmux + ["select-pane", "-t", "%4"])
    #expect(sizeCommand(clientTTY: "/dev/ttys009", ignore: true, tmux: tmux)
        == tmux + ["refresh-client", "-t", "/dev/ttys009", "-f", "ignore-size"])
    #expect(sizeCommand(clientTTY: "/dev/ttys009", ignore: false, tmux: tmux)
        == tmux + ["refresh-client", "-t", "/dev/ttys009", "-f", "!ignore-size"])
}

@Test func onlyTheAppsOwnGroupedSessionsNobodyIsOnAreStale() {
    let stale = ["a-ct\t0\ta\t1", "두 번째-ct\t0\tteam\t1", "ct-한글 e\t0\t한글 e\t"]
    let inUse = ["b-ct\t1\tb\t1"], shown = ["team\t0\tteam\t", "두 번째\t0\tteam\t"]
    #expect(staleGroupSessions((shown + stale + inUse + ["garbage"]).joined(separator: "\n")) == ["a-ct", "두 번째-ct", "ct-한글 e"])
    #expect(staleGroupSessions("").isEmpty)
}

@Test func aSessionTheUserNamedLikeTheAppsIsNotStale() {
    let alone = ["mine\t0\t\t", "ct-mine\t0\t\t"], inAnotherGroup = ["team\t0\tteam\t", "ct-mine\t0\tteam\t", "my-ct-d\t0\tteam\t"]
    #expect(staleGroupSessions(alone.joined(separator: "\n")).isEmpty)
    #expect(staleGroupSessions((["mine\t0\t\t"] + inAnotherGroup).joined(separator: "\n")).isEmpty)
    #expect(staleGroupSessions("mine\t0\tmine\t\nmine-ct\t0\tmine\t").isEmpty, "in the same group, without the app's mark")
}

@Test func aTeamAttachesTheWindowOfAWorkerThatIsInTmux() throws {
    var outside = session("%1")
    outside.tmux = nil
    let t = team([outside, session("%2", window: "@8"), session("%3", window: "@8")], attached: false)
    #expect(attachTarget(team: t) == AttachTarget(session: "my-team-x", window: "@8", pane: nil, othersAttached: false, zoom: false))
    #expect(attachTarget(team: team([outside])) == nil)
    #expect(attachTarget(team: team([])) == nil)
}

@Test func aWorkerRowNamesItsOwnPaneAndTheTeamsClients() throws {
    let w = session("%3", window: "@8")
    #expect(attachTarget(worker: w, team: team([w], attached: true))
        == AttachTarget(session: "my-team-x", window: "@8", pane: "%3", othersAttached: true, zoom: true))
    var outside = w
    outside.tmux = nil
    #expect(attachTarget(worker: outside, team: team([w])) == nil)
    #expect(attachTarget(loose: outside) == nil)
}

@Test func followingAnotherWindowOfTheSameGroupSelectsItWithoutReattaching() {
    let tmux = ["tmux"]
    let a = AttachTarget(session: "user", window: "@1", pane: nil, othersAttached: true)
    let b = AttachTarget(session: "user", window: "@2", pane: nil, othersAttached: true)
    #expect(followCommands(from: a, to: b, tmux: tmux) == [["tmux", "select-window", "-t", "user-ct:@2"]])
}

@Test func followingAnotherPaneOfTheSameWindowSelectsOnlyThePane() {
    let a = AttachTarget(session: "team", window: "@1", pane: "%1", othersAttached: false)
    var b = a
    b.pane = "%2"
    #expect(followCommands(from: a, to: b, tmux: ["tmux"]) == [["tmux", "select-pane", "-t", "%2"]])
    b.pane = nil
    #expect(followCommands(from: a, to: b, tmux: ["tmux"]) == [])
}

@Test func followingAnotherGroupNeedsANewClient() {
    let a = AttachTarget(session: "team-a", window: "@1", pane: nil, othersAttached: false)
    let b = AttachTarget(session: "team-b", window: "@1", pane: nil, othersAttached: false)
    #expect(followCommands(from: a, to: b, tmux: ["tmux"]) == nil)
}

@Test func theTestInstanceTerminalAttachesToItsOwnServerAndIsOnlyRecordedWithoutOne() {
    #expect(attachDryRun(["TOWER_DRY_RUN": "/t/actions.log", "TOWER_TMUX_SOCKET": "/t/tmux.sock"]) == nil)
    #expect(attachDryRun(["TOWER_DRY_RUN": "/t/actions.log"]) == "/t/actions.log")
    #expect(attachDryRun([:]) == nil)
}

@Test func thePanesOfTheAppsGroupedSessionAreReadUnderTheUsersSessionOnly() {
    // tmux lists a grouped session's panes again; "0" sorts before "0-ct", so a join keeping the last would read 0-ct
    let text = [("0\t@0\t%0", ""), ("0-ct\t@0\t%0", "1"), ("ct-0\t@0\t%0", ""), ("ct-mine\t@1\t%1", ""), ("mine-ct\t@2\t%2", ""),
                ("mine-ct-ct\t@2\t%2", "1"), ("both\t@3\t%3", ""), ("both-ct\t@3\t%3", ""), ("gone-ct\t@4\t%4", "1")]
        .map { "\($0)\t11\t0\t0\tL\t\t\($1)\tzsh\t/tmp" }.joined(separator: "\n")
    let panes = withoutAppGroups(parsePanes(text))
    #expect(panes.map(\.session) == ["0", "ct-mine", "mine-ct", "both", "both-ct", "gone-ct"],
            "a session the user named so stays, and the app's own when no other has the pane")
}

// A my-team window as `list-panes -F numberedPanesFormat` gives it: a monitor pane %0 with no worker name on the
// left, then three rows of workers. Every line carries the same window layout.
private let teamLayout = "fad3,294x70,0,0[294x48,0,0{26x48,0,0,0,127x48,27,0,1,139x48,155,0,33},294x4,0,49{97x4,0,49,32,"
    + "31x4,98,49,31,164x4,130,49,2},294x16,0,54{97x16,0,54,3,196x16,98,54,4}]"

private func listPanes(_ names: [(String, String)], layout: String = teamLayout) -> String {
    names.map { "\($0.0)\t\($0.1)\t\(layout)" }.joined(separator: "\n")
}

@Test func workerPanesAreNumberedTopToBottomThenLeftToRightWithoutTheMonitor() {
    let out = listPanes([("%0", ""), ("%1", "pm"), ("%33", "dev-tmux"), ("%32", "dev-myteam"), ("%31", "dev-ui"),
                         ("%2", "analyst"), ("%3", "reviewer"), ("%4", "dev-tower")])
    #expect(numberedPanes(out) == ["%1", "%33", "%32", "%31", "%2", "%3", "%4"])
}

@Test func theNumbersComeFromTheLayoutBeforeZoomNotFromWhereAZoomedPaneIsDrawn() {
    // zoomed, tmux lists the zoomed pane at 0,0; window_layout keeps the layout it goes back to
    let out = listPanes([("%4", "dev-tower"), ("%1", "pm"), ("%3", "reviewer")])
    #expect(numberedPanes(out) == ["%1", "%3", "%4"])
}

@Test func onlyTwelvePanesGetANumber() {
    let leaves = (0..<14).map { "1x1,\($0 * 2),0,\($0)" }.joined(separator: ",")
    let out = listPanes((0..<14).map { ("%\($0)", "w\($0)") }, layout: "abcd,28x1,0,0{\(leaves)}")
    #expect(numberedPanes(out) == (0..<12).map { "%\($0)" })
    #expect(numberedPanes("").isEmpty)
}

@Test func aNumberedPaneIsSelectedAndZoomedUnlessTheWindowIsAlreadyZoomed() {
    #expect(zoomPaneCommand("%4", tmux: tmux) == tmux + [
        "select-pane", "-t", "%4", ";", "if-shell", "-F", "-t", "%4", "#{window_zoomed_flag}", "", "resize-pane -Z -t %4",
    ])
}

@Test func tmux38sLayoutIsJSONAndReadsInTheSameOrder() {
    // tmux 3.8's window_layout, zoomed on %0: the layout the window goes back to, as the older text form keeps it
    let json = #"{"V":2,"L":{"t":"h","w":120,"h":40,"x":0,"y":0,"c":[{"t":"p","w":60,"h":40,"x":0,"y":0,"a":true,"i":0,"I":"%0"},"#
        + #"{"t":"v","w":59,"h":40,"x":61,"y":0,"c":[{"t":"p","w":59,"h":20,"x":61,"y":0,"l":1,"i":1,"I":"%1"},"#
        + #"{"t":"p","w":59,"h":19,"x":61,"y":21,"l":0,"i":2,"I":"%2"}]}]}}"#
    #expect(panesInReadingOrder(layout: json) == ["%0", "%1", "%2"])
    #expect(numberedPanes(["%0\t\t\(json)", "%1\tw1\t\(json)", "%2\tw2\t\(json)"].joined(separator: "\n")) == ["%1", "%2"])
    #expect(panesInReadingOrder(layout: "{not json").isEmpty)
}

@Test func aWorkerShowsItsPaneZoomedAndTheTeamItsWholeWindow() throws {
    let w = session("%7", window: "@5")
    let t = team([session("%6"), w])
    let worker = try #require(attachTarget(worker: w, team: t))
    #expect(worker.zoom == true)
    #expect(attachCommand(worker, tmux: tmux).suffix(12) == [";", "select-pane", "-t", "%7", ";",
        "if-shell", "-F", "-t", "%7", "#{window_zoomed_flag}", "", "resize-pane -Z -t %7"])
    let whole = try #require(attachTarget(team: t))
    #expect(whole.zoom == false)
    #expect(attachCommand(whole, tmux: tmux).suffix(7) == [";", "if-shell", "-F", "-t", "my-team-x-ct:@5", "#{window_zoomed_flag}",
                                                         "resize-pane -Z -t my-team-x-ct:@5"])
    let solo = try #require(attachTarget(loose: session("%3", window: "@2", in: "solo")))
    #expect(solo.zoom == nil)
    #expect(!attachCommand(solo, tmux: tmux).contains("#{window_zoomed_flag}"), "a single session's zoom is the user's")
}

@Test func movingBetweenAWorkerAndItsTeamZoomsAndUnzooms() {
    let team = AttachTarget(session: "s", window: "@1", pane: nil, othersAttached: false, zoom: false)
    let a = AttachTarget(session: "s", window: "@1", pane: "%1", othersAttached: false, zoom: true)
    let b = AttachTarget(session: "s", window: "@1", pane: "%2", othersAttached: false, zoom: true)
    #expect(followCommands(from: team, to: a, tmux: ["tmux"]) == [zoomPaneCommand("%1", tmux: ["tmux"])])
    #expect(followCommands(from: a, to: b, tmux: ["tmux"]) == [zoomPaneCommand("%2", tmux: ["tmux"])])
    #expect(followCommands(from: b, to: team, tmux: ["tmux"]) == [unzoomCommand("@1", tmux: ["tmux"])])
    #expect(unzoomCommand("s-ct:@1", tmux: ["tmux"]) == ["tmux", "if-shell", "-F", "-t", "s-ct:@1", "#{window_zoomed_flag}",
                                                         "resize-pane -Z -t s-ct:@1"])
}

@Test func theTeamScreenNamesTheWorkerWhosePaneIsActive() {
    let t = team([session("%6"), session("%7")])
    #expect(activeWorkerName("%7", in: t) == "w")
    #expect(activeWorkerName("%9", in: t) == nil, "a pane of no worker, my-team's monitor")
    #expect(activePaneCommand("x-ct:@5", tmux: tmux) == tmux + ["display-message", "-p", "-t", "x-ct:@5", "#{pane_id}"])
}

/// Two teams in one user session share a group: the other team's window shows every pane too.
@Test func anotherTeamsScreenInTheSameGroupShowsEveryPaneToo() {
    let a = AttachTarget(session: "s", window: "@1", pane: nil, othersAttached: false, zoom: false)
    let b = AttachTarget(session: "s", window: "@2", pane: nil, othersAttached: false, zoom: false)
    #expect(followCommands(from: a, to: b, tmux: ["tmux"])
        == [["tmux", "select-window", "-t", "s-ct:@2"], unzoomCommand("@2", tmux: ["tmux"])])
}

/// The line of the screen shown, picked again, asks for its zoom again: a pane zoomed with the mouse since is undone.
@Test func aScreenAsksForItsZoomAgainWhenItsLineIsPickedAgain() {
    let team = AttachTarget(session: "s", window: "@1", pane: nil, othersAttached: false, zoom: false)
    let worker = AttachTarget(session: "s", window: "@1", pane: "%2", othersAttached: false, zoom: true)
    let loose = AttachTarget(session: "solo", window: "@3", pane: nil, othersAttached: true)
    #expect(zoomCommands(team, tmux: ["tmux"]) == [unzoomCommand("@1", tmux: ["tmux"])])
    #expect(zoomCommands(worker, tmux: ["tmux"]) == [zoomPaneCommand("%2", tmux: ["tmux"])])
    #expect(zoomCommands(loose, tmux: ["tmux"]).isEmpty)
}
