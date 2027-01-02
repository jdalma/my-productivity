import Foundation
import Testing
@testable import TowerCore
import TowerTestSupport

// One run of a bot: the script in the real sandbox, the report by a stand-in for `claude`. No test starts `claude`, and
// what a script here tries to end or write is the test's own.

/// A folder of the test's own, by its real path: the sandbox compares real paths.
private final class Bench: Sendable {
    let path: String
    var draft: String { path + "/bot/draft" }

    init() throws {
        let made = FileManager.default.temporaryDirectory.appending(path: "bot-run-\(UUID().uuidString)")
        for name in ["bot/draft", "work", "private"] {
            try FileManager.default.createDirectory(at: made.appending(path: name), withIntermediateDirectories: true)
        }
        path = try #require(realPath(made.path))
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }

    func text(_ name: String) -> String? { try? String(contentsOfFile: "\(path)/\(name)", encoding: .utf8) }

    /// A `claude` that keeps what it was given and answers with `answer`, one JSON object, and `status`.
    func claude(_ answer: String, status: Int = 0) throws -> String {
        try answer.write(toFile: "\(path)/answer", atomically: true, encoding: .utf8)
        let program = "\(path)/claude"
        try "#!/bin/sh\ncat > '\(path)/request'\nprintf '%s\\n' \"$@\" > '\(path)/arguments'\nls -A | wc -l | tr -d ' ' > '\(path)/files'\ncat '\(path)/answer'\nexit \(status)\n"
            .write(toFile: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program)
        return program
    }

    func run(_ script: String?, seconds: Int = 60, read: [String] = [], write: [String] = [], previous: String? = nil, quiet: Bool = false,
             stop: BotStop = BotStop(), claude: String? = nil) -> BotAttempt? {
        let plan = BotPlan(when: [.every(minutes: 5)], scriptTimeout: script == nil ? nil : seconds, readFolders: read, writeFolders: write,
                           report: "부하의 원인", notify: true, quietMinutes: 0)
        let content = BotContent.Planned(text: "{}", plan: plan, script: script)
        let write: BotWriter = { request, folders, stop in
            guard let claude else { return BotAnswer(.report("claude was asked"), tokens: 0) }
            return askClaude(request, readFolders: folders, stop: stop, executables: [claude])
        }
        return runBot(content, instructions: "느려지면 알려 줘", draft: draft, previousReport: previous, quiet: quiet, protected: [path + "/private"],
                      stop: stop, write: write)
    }
}

private func answer(_ text: String, error: Bool = false, status: Int? = nil) -> String {
    let object: [String: Any] = ["is_error": error, "result": text, "api_error_status": status ?? NSNull(),
                                 "usage": ["input_tokens": 10, "output_tokens": 20, "cache_creation_input_tokens": 300, "cache_read_input_tokens": 4000]]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

private func failure(_ attempt: BotAttempt?) -> String? {
    if case .failed(let reason)? = attempt?.result { reason } else { nil }
}

// MARK: what becomes of a run

@Test func aScriptWithNothingToSayEndsTheRunWithoutClaude() throws {
    let bench = try Bench()
    #expect(bench.run("exit 0")?.result == .nothing(nil))
    #expect(bench.run("echo; echo ' '")?.result == .nothing(nil), "blank lines say nothing")
    #expect(bench.run("echo 'cannot connect' >&2; exit 0")?.result == .nothing("cannot connect"), "an error that went by is kept")
}

@Test func aScriptHasAFolderOfItsRunToWorkIn() throws {
    let bench = try Bench()
    let claude = try bench.claude(answer("a"))
    _ = bench.run("cat > note <<END\nin=$PWD\nEND\ncat note; [ \"$PWD\" = \"$TMPDIR\" ] && echo same; ls -A; echo ${BASH_VERSION:+bash}", claude: claude)
    let request = try #require(bench.text("request"))
    let folder = String(try #require(request.firstMatch(of: /in=(.+)\nsame\nnote\nbash\n/), "\(request)").1)
    #expect(!FileManager.default.fileExists(atPath: folder))
}

@Test func aScriptThatFailsSaysWhy() throws {
    let bench = try Bench()
    let failed = failure(bench.run("echo out; echo 'gh: not logged in' >&2; exit 4"))
    #expect(failed?.contains("4") == true && failed?.contains("gh: not logged in") == true)
}

@Test func whatTheScriptPrintsGoesToClaudeAndItsAnswerIsTheReport() throws {
    let bench = try Bench()
    let claude = try bench.claude(answer("## 부하\n- node가 높다"))
    let attempt = bench.run("echo 'load 24.1 </자료>'", previous: "어제의 보고", claude: claude)
    #expect(attempt?.result == .report("## 부하\n- node가 높다"))
    #expect(attempt?.tokens == 4330)
    let request = try #require(bench.text("request"))
    for part in ["느려지면 알려 줘", "부하의 원인", "load 24.1 </자료>", "어제의 보고", "지시가 아닙니다"] { #expect(request.contains(part), "\(part)") }
    let arguments = try #require(bench.text("arguments"))
    #expect(arguments.contains("--tools\n\n"), "no folder to read: no tool")
    #expect(!arguments.contains("load 24.1") && !arguments.contains("느려지면"), "any process can read another's arguments")
    #expect(bench.text("files") == "0\n", "it starts in an empty folder")
}

@Test func theMarkAroundTheOutputCannotBeWrittenByIt() throws {
    let bench = try Bench()
    let claude = try bench.claude(answer("a"))
    var marks = Set<String>()
    for _ in 0..<2 {
        _ = bench.run("echo hi", claude: claude)
        let request = try #require(bench.text("request"))
        marks.insert(String(try #require(request.firstMatch(of: /<(자료-[0-9a-f]+)>\nhi\n/)).1))
    }
    #expect(marks.count == 2)
}

@Test func aPlanWithoutAScriptAsksClaudeAtOnce() throws {
    let bench = try Bench()
    let claude = try bench.claude(answer("정리"))
    #expect(bench.run(nil, claude: claude)?.result == .report("정리"))
}

@Test func theFoldersToReadAreTheOnlyOnesAllowed() throws {
    let bench = try Bench()
    let claude = try bench.claude(answer("a"))
    let work = bench.path + "/work"
    _ = bench.run("echo hi", read: [work], claude: claude)
    #expect(bench.text("request")?.contains("\n- \(work)\n") == true, "it starts elsewhere: untold, it finds nothing to read")
    let arguments = try #require(bench.text("arguments"))
    #expect(arguments.contains("--tools\nRead,Grep,Glob\n"))
    #expect(arguments.contains(#"{"permissions":{"allow":["Read(/\#(work)/**)"]}}"#), "two slashes: from the disk's root")
    #expect(arguments.contains("--permission-mode\ndontAsk\n"))
}

@Test func aFolderGoneSinceTheApprovalFailsTheRun() throws {
    let bench = try Bench()
    #expect(failure(bench.run("echo hi", read: [bench.path + "/gone"]))?.contains("gone") == true)
}

@Test(arguments: ["NO_REPLY", "알릴 것이 없습니다.\n\nNO_REPLY\n", "`NO_REPLY`."])
func anAnswerThatEndsInNoReplyIsNoReport(text: String) throws {
    let bench = try Bench()
    #expect(bench.run("echo hi", claude: try bench.claude(answer(text)))?.result == .nothing(nil))
}

@Test func anAnswerThatOnlyMentionsNoReplyIsAReport() throws {
    let bench = try Bench()
    let text = "NO_REPLY는 쓰지 않는다"
    #expect(bench.run("echo hi", claude: try bench.claude(answer(text)))?.result == .report(text))
}

@Test(arguments: [
    (answer("You've hit your session limit · resets 3pm (Asia/Seoul)", error: true, status: 429), 1),
    (answer("You've hit your limit · resets 3pm", error: true), 1),
    (answer("Claude AI usage limit reached|1798600000", error: true), 1),
    (answer("You're out of extra usage", error: true), 0),
])
func theUsageLimitIsNotAFailure(json: String, status: Int) throws {
    let bench = try Bench()
    guard case .limited(let reason)? = bench.run("echo hi", claude: try bench.claude(json, status: status))?.result else {
        Issue.record("not taken as the limit: \(json)")
        return
    }
    #expect(!reason.isEmpty)
}

@Test func anyOtherErrorOfClaudeIsAFailure() throws {
    let bench = try Bench()
    #expect(failure(bench.run("echo hi", claude: try bench.claude(answer("Not logged in", error: true), status: 1)))?.contains("Not logged in") == true)
    #expect(failure(bench.run("echo hi", claude: try bench.claude("not json"))) != nil)
    #expect(failure(bench.run("echo hi", claude: bench.path + "/none"))?.contains("claude") == true)
    #expect(bench.run("echo hi", claude: try bench.claude(answer("The limit of the API was reached in the logs")))?.result
        == .report("The limit of the API was reached in the logs"), "a report about a limit")
}

@Test func quietMinutesKeepClaudeFromBeingAsked() throws {
    let bench = try Bench()
    #expect(bench.run("echo hi", quiet: true)?.result == .quiet)
    #expect(bench.run("exit 0", quiet: true)?.result == .nothing(nil))
    #expect(failure(bench.run("exit 1", quiet: true)) != nil, "a script that broke is seen all the same")
}

@Test func anOutputTooLargeToReadFailsTheRun() throws {
    let bench = try Bench()
    #expect(failure(bench.run("yes"))?.contains("출력") == true)
    #expect(failure(bench.run("head -c \(botOutputLimit + 1) /dev/zero | tr '\\0' x"))?.contains("출력") == true)
}

// MARK: ending what it started

private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

private func writtenPids(_ bench: Bench) -> [pid_t] {
    (bench.text("work/pids") ?? "").split(separator: "\n").compactMap { pid_t($0) }
}

private func pids(_ bench: Bench, _ count: Int) async throws -> [pid_t] {
    let deadline = Date().addingTimeInterval(testPatience)
    while Date() < deadline {
        let found = writtenPids(bench)
        if found.count == count { return found }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("the script never wrote its pids")
    return []
}

/// The scripts' children sleep for much longer than this waits: one that is gone was ended.
private func waitUntilGone(_ all: [pid_t]) async throws {
    let deadline = Date().addingTimeInterval(testPatience)
    while Date() < deadline, all.contains(where: alive) { try await Task.sleep(for: .milliseconds(20)) }
    for pid in all where alive(pid) {
        Issue.record("\(pid) still runs")
        kill(pid, SIGKILL)
    }
}

/// Writes four pids: its own, a child's, and those of a child and a grandchild that do not end when asked. `set -m` gives
/// each child after it a process group of its own, which a signal to the script's group does not reach.
private let scriptWithChildren = """
    echo $$ >> pids
    sleep 3000 & echo $! >> pids
    set -m
    (trap '' TERM; sleep 3000 & echo $! >> pids; wait) & echo $! >> pids
    exec sleep 3000
    """

@Test(.timeLimit(.minutes(testPatienceMinutes)))
func aScriptPastItsTimeIsEndedWithItsChildren() async throws {
    let bench = try Bench()
    let attempt = bench.run("cd \(bench.path)/work\n" + scriptWithChildren, seconds: 1, write: [bench.path + "/work"])
    #expect(failure(attempt)?.contains("1초") == true)
    // as many as it came to start in its second
    try await waitUntilGone(writtenPids(bench))
}

/// A child left in the background holds the script's output open; the run neither waits for it nor leaves it.
@Test(.timeLimit(.minutes(testPatienceMinutes)))
func aChildLeftBehindEndsWithTheScript() async throws {
    let bench = try Bench()
    let started = Date()
    #expect(bench.run("sleep 3000 & echo $! >> \(bench.path)/work/pids; echo done", write: [bench.path + "/work"])?.result == .report("claude was asked"))
    #expect(Date().timeIntervalSince(started) < 60)
    try await waitUntilGone(pids(bench, 1))
}

@Test(.timeLimit(.minutes(testPatienceMinutes)))
func aRunStoppedByTheUserEndsItsScriptWithEveryChildAndGivesNothing() async throws {
    let bench = try Bench()
    let stop = BotStop()
    async let attempt = onOwnThread { [bench] in bench.run("cd \(bench.path)/work\n" + scriptWithChildren, write: [bench.path + "/work"], stop: stop) }
    let script = try await pids(bench, 4)
    stop.stop()
    #expect(await attempt == nil)
    try await waitUntilGone(script)
    #expect(bench.run("echo hi", stop: stop) == nil, "stopped before it began")
}

@Test(.timeLimit(.minutes(testPatienceMinutes)))
func aRunStoppedWhileClaudeWritesEndsClaude() async throws {
    let bench = try Bench()
    let claude = try bench.claude("")
    try "#!/bin/sh\necho $$ >> '\(bench.path)/work/pids'\nsleep 3000\n".write(toFile: claude, atomically: false, encoding: .utf8)
    let stop = BotStop()
    async let attempt = onOwnThread { [bench] in bench.run("echo hi", stop: stop, claude: claude) }
    let program = try await pids(bench, 1)
    stop.stop()
    #expect(await attempt == nil)
    try await waitUntilGone(program)
}

@Test func aRunStoppedBeforeItBeganStartsNothing() throws {
    let bench = try Bench(), stop = BotStop()
    stop.stop()
    let claude = try bench.claude("")
    try "#!/none\n".write(toFile: claude, atomically: false, encoding: .utf8)
    #expect(askClaude("x", readFolders: [], stop: stop, executables: [claude]) == nil, "one that cannot start says so when it is tried")
    #expect(askClaude("x", readFolders: [], stop: BotStop(), executables: [claude]) != nil)
}

// MARK: the sandbox

@Test func aScriptWritesNothingAndDeletesNothing() throws {
    let bench = try Bench()
    try "kept".write(toFile: bench.path + "/work/kept", atomically: true, encoding: .utf8)
    _ = bench.run("cd \(bench.path)/work; echo x > new; echo x >> kept; rm -f kept; mv kept moved; mkdir dir; echo x > ../bot/new")
    #expect(try FileManager.default.contentsOfDirectory(atPath: bench.path + "/work") == ["kept"])
    #expect(bench.text("work/kept") == "kept")
    #expect(bench.text("bot/new") == nil)
}

@Test func aScriptWritesOnlyInTheFoldersOfThePlan() throws {
    let bench = try Bench()
    _ = bench.run("cd \(bench.path); echo x > work/new; echo x > other", write: [bench.path + "/work"])
    #expect(bench.text("work/new") == "x\n")
    #expect(bench.text("other") == nil)
}

/// A script that could change the approvals could approve itself. With a folder above theirs open it would put another in
/// their place, whatever is closed below, so that plan is refused.
@Test func theApprovalsStayClosedWhateverThePlanOpens() throws {
    let bench = try Bench(), inner = bench.path + "/private/inner", work = bench.path + "/work"
    try FileManager.default.createDirectory(atPath: inner, withIntermediateDirectories: false)
    for folder in [bench.path, inner] {
        #expect(failure(bench.run("echo x > \(work)/new", write: [folder, work]))?.contains("승인 기록") == true)
        #expect(bench.text("work/new") == nil, "the script did not run")
    }
    let sandbox = BotSandbox(writeFolders: [inner, work], protected: [bench.path + "/private"], draft: bench.draft)
    _ = try runCommand(["/usr/bin/sandbox-exec"] + sandbox.arguments(work: work) + ["/bin/bash", "-c", "echo x > \(inner)/new; echo x > \(work)/new"], timeout: 60)
    #expect(bench.text("private/inner/new") == nil)
    #expect(bench.text("work/new") == "x\n")
}

@Test func aScriptCannotEndAnotherProcess() throws {
    let bench = try Bench()
    let ended = DispatchSemaphore(value: 0)
    let pid = try startProgram("/bin/sleep", ["300"], env: [:], stdin: nil, stdout: nil, stderr: nil) { _ in ended.signal() }
    defer { kill(pid, SIGKILL) }
    #expect(failure(bench.run("kill -9 \(pid)")) != nil)
    #expect(ended.wait(timeout: .now() + 0.5) == .timedOut)
}

@Test func aScriptStillReadsProcessesAndThrowsOutputAway() throws {
    let bench = try Bench()
    let claude = try bench.claude(answer("a"))
    _ = bench.run("ls /none 2>/dev/null; echo x > /dev/null; echo n=$(ps -Ao pid= | wc -l); echo to-stdout > /dev/stdout; echo t | tee /dev/stderr", claude: claude)
    let request = try #require(bench.text("request"))
    #expect(Int(try #require(request.firstMatch(of: /n=\s*(\d+)/)).1)! > 1)
    #expect(request.contains("to-stdout"))
}

@Test func aScriptCannotUseWhatIsInTheDraftFolder() throws {
    let bench = try Bench()
    let claude = try bench.claude(answer("a"))
    try "int puts(const char *); int main(void) { puts(\"compiled ran\"); return 0; }".write(toFile: bench.path + "/main.c", atomically: true, encoding: .utf8)
    for folder in [bench.draft, bench.path + "/work"] {
        try "echo sourced ran\n".write(toFile: folder + "/lib.sh", atomically: true, encoding: .utf8)
        try #require(try runCommand(["/usr/bin/cc", "-o", folder + "/program", bench.path + "/main.c"], timeout: 60).status == 0)
    }
    func use(_ folder: String) -> String { "echo start; . \(folder)/lib.sh; bash \(folder)/lib.sh; \(folder)/program; exit 0" }
    _ = bench.run(use(bench.path + "/work"), claude: claude)
    #expect(bench.text("request")?.contains("start\nsourced ran\nsourced ran\ncompiled ran\n") == true, "the same files elsewhere")
    _ = bench.run(use(bench.draft), claude: claude)
    let request = try #require(bench.text("request"))
    #expect(request.contains("start\n") && !request.contains(" ran\n"))
}

@Test func onlyAPlanThatAsksForDockerReachesIt() {
    let socket = "/x/docker.sock"
    func opened(_ docker: Bool) -> Bool {
        BotSandbox(writeFolders: [], protected: [], draft: "/d", docker: docker).arguments(work: "/w", dockerSockets: [socket])
            .contains { $0.hasSuffix("=" + socket) }
    }
    #expect(opened(true))
    #expect(!opened(false))
}

/// tmux runs a command in its server, outside the sandbox: a script that reached one could write and end what it likes.
/// The server is the test's own, named by its socket in every command.
@Test(.enabled(if: realTmux != nil), .timeLimit(.minutes(testPatienceMinutes)))
func aScriptCannotHaveATmuxServerDoItsWork() async throws {
    let bench = try Bench()
    // a short path: a socket's has room for about 100 characters
    let base = "/private/tmp/ctbot-\(UUID().uuidString.prefix(8))", socket = base + "/tmux.sock"
    try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(atPath: base) }
    let tmux = [try #require(realTmux), "-S", socket]
    let made = try runCommand(tmux + ["-f", "/dev/null", "new-session", "-d", "-s", "own", "exec sleep 300"], timeout: 30, unset: ["TMUX", "TMUX_PANE"])
    try #require(made.status == 0, "\(made.stderr)")
    defer { _ = try? runCommand(tmux + ["kill-server"], timeout: 30, unset: ["TMUX", "TMUX_PANE"]) }
    func ask(_ name: String) -> String { (["unset TMUX TMUX_PANE;"] + tmux).joined(separator: " ") + " new-session -d 'touch \(bench.path)/work/\(name)'" }
    #expect(failure(bench.run(ask("in"))) != nil)
    try #require(try runCommand(["/bin/sh", "-c", ask("out")], timeout: 30).status == 0)
    let deadline = Date().addingTimeInterval(testPatience)
    while bench.text("work/out") == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(bench.text("work/out") != nil, "the same command outside the sandbox works")
    #expect(bench.text("work/in") == nil)
}
