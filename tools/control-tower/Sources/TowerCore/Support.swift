import Foundation
import os

// MARK: - Time, in the string forms `--once` JSON writes and reads

/// `new Date(ms).toISOString()`: UTC, always three fraction digits.
func isoString(ms: Int64) -> String {
    let secs = ms >= 0 ? ms / 1000 : (ms - 999) / 1000
    let base = Date(timeIntervalSince1970: TimeInterval(secs)).formatted(.iso8601)
    return base.dropLast() + String(format: ".%03lldZ", ms - secs * 1000)
}

func isoString(_ date: Date) -> String {
    isoString(ms: Int64((date.timeIntervalSince1970 * 1000).rounded(.down)))
}

/// `Date.parse` for the ISO strings this tool reads and writes, in milliseconds; nil where JS gives NaN.
public func parseISO(_ s: String?) -> Double? {
    guard let s else { return nil }
    let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(s))
        ?? (try? Date.ISO8601FormatStyle().parse(s))
    return date.map { $0.timeIntervalSince1970 * 1000 }
}

private let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

/// `Thu Oct 29 21:15:20 2026` (ps `lstart`, Claude `procStart`) read in `zone` → ISO.
func ctimeISO(month: some StringProtocol, day: some StringProtocol, hour: some StringProtocol, minute: some StringProtocol,
              second: some StringProtocol, year: some StringProtocol, zone: TimeZone) -> String? {
    guard let m = months.firstIndex(of: String(month)) else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = zone
    let parts = DateComponents(year: Int(year), month: m + 1, day: Int(day), hour: Int(hour), minute: Int(minute), second: Int(second))
    return cal.date(from: parts).map(isoString)
}

// MARK: - JS string semantics

extension String {
    /// JS `String.prototype.slice` over UTF-16 code units.
    func utf16Slice(_ from: Int, _ to: Int? = nil) -> String {
        let units = Array(utf16)
        let end = min(to ?? units.count, units.count)
        guard from < end else { return "" }
        return String(decoding: units[from..<end], as: UTF16.self)
    }

    /// JS `||` on strings: nil for ''.
    var nonEmpty: String? { isEmpty ? nil : self }

    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension Optional where Wrapped == String {
    var nonEmpty: String? { self?.nonEmpty }
}

// MARK: - External commands

struct CommandResult {
    var status: Int32
    var stdout: String
    var stderr: String
}

struct CommandError: Error, CustomStringConvertible, LocalizedError {
    var description: String
    /// What an alert of the app shows for it.
    var errorDescription: String? { description }
}

/// `PATH` plus the usual install dirs: a GUI app inherits launchd's PATH, which lacks Homebrew.
func searchDirs(_ path: String?) -> [String] {
    var seen = Set<String>()
    return ((path ?? "").split(separator: ":").map(String.init)
        + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"])
        .filter { !$0.isEmpty && seen.insert($0).inserted }
}

let searchPath = searchDirs(ProcessInfo.processInfo.environment["PATH"])

func resolveExecutable(_ name: String, in dirs: [String] = searchPath) -> String? {
    if name.contains("/") { return name }
    return dirs.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
}

/// What a child process runs with. Children get the same search dirs we use. Without any
/// locale (launchd gives none) tmux prints the tabs of a `-F` format as `_`, which breaks
/// every pane listing, so default to UTF-8.
func childEnvironment(base: [String: String], extra: [String: String]) -> [String: String] {
    var env = base
    env["PATH"] = searchDirs(base["PATH"]).joined(separator: ":")
    if ["LC_ALL", "LC_CTYPE", "LANG"].allSatisfy({ base[$0].nonEmpty == nil }) { env["LC_CTYPE"] = "UTF-8" }
    return env.merging(extra) { $1 }
}

/// The environment the app runs `my-team` with outside `runCommand` (T207 팀 종료): the search dirs and `~/.local/bin`
/// on PATH, since my-team is a `#!/usr/bin/env node` script, `my-team start` looks up each worker's `claude` there,
/// and launchd gives a GUI app neither; and none of a worker's variables, which would point my-team at that worker's team.
public func myTeamEnvironment(_ base: [String: String] = ProcessInfo.processInfo.environment,
                              home: String = homeDirectory()) -> [String: String] {
    var env = childEnvironment(base: base, extra: [:]).filter { !taskBoardUnset.contains($0.key) }
    env["PATH"] = pathWithClaude(env["PATH"] ?? "", home: home)
    return env
}

/// `json` with every letter outside ASCII written as `\uXXXX`: the same JSON, whatever starts the program. A
/// launcher that hands arguments over in the file system's form (Foundation's `Process`) takes Hangul apart into
/// jamo, and a program that compares what it got with its own text letter by letter (my-team, a choice with an
/// option's label) finds them different. `runCommand` passes arguments as they are; a runner given in its place may not.
func asciiJSON(_ json: String) -> String {
    var out = ""
    for unit in json.utf16 {
        if unit < 0x80 { out.unicodeScalars.append(Unicode.Scalar(UInt8(unit))) } else { out += String(format: "\\u%04x", unit) }
    }
    return out
}

/// Starts `exe` with `args` reaching it letter for letter, and no shell. Foundation's `Process` hands a child its
/// arguments in the file system's form, Hangul taken apart into jamo: a name in Hangul (a team's, a tmux session's)
/// is then another name to a program that compares it with its own. `posix_spawn` passes the bytes as they are.
/// The child reads `stdin`, writes `stdout` and `stderr` (descriptors the caller keeps and closes; nil is /dev/null)
/// and has no other descriptor of the app's; its signals are the defaults, none blocked, and it leads a process
/// group of its own, as a child of `Process` does. `exited` is called once, on a thread of its own, with what
/// `Process.terminationStatus` would give: the exit status, or the number of the signal that ended it.
/// `ending` is called just before, with the pid, while the ended child still holds it: until then the pid and its
/// group are no other process's, so what the child left in its group can be signalled.
/// Returns the pid. Throws when the program cannot be started.
public func startProgram(_ exe: String, _ args: [String], env: [String: String], cwd: String? = nil,
                         stdin: Int32?, stdout: Int32?, stderr: Int32?,
                         ending: (@Sendable (pid_t) -> Void)? = nil,
                         exited: @escaping @Sendable (Int32) -> Void) throws -> pid_t {
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    for (from, to) in [(stdin, Int32(0)), (stdout, 1), (stderr, 2)] {
        let set = from.map { posix_spawn_file_actions_adddup2(&actions, $0, to) }
            ?? posix_spawn_file_actions_addopen(&actions, to, "/dev/null", to == 0 ? O_RDONLY : O_WRONLY, 0)
        guard set == 0 else { throw CommandError(description: "\(exe): \(String(cString: strerror(set)))") }
    }
    if let cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd) }
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    var none = sigset_t(), all = sigset_t()
    sigemptyset(&none)
    sigfillset(&all)
    posix_spawnattr_setsigmask(&attr, &none)
    posix_spawnattr_setsigdefault(&attr, &all)
    posix_spawnattr_setpgroup(&attr, 0)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
    var argv = ([exe] + args).map { strdup($0) } + [nil]
    var envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (argv + envp).forEach { free($0) } }
    var pid: pid_t = 0
    let failed = posix_spawn(&pid, exe, &actions, &attr, &argv, &envp)
    guard failed == 0 else {
        // the folder is the likelier cause of "no such file" when the program is there
        let at = cwd.flatMap { FileManager.default.fileExists(atPath: $0) ? nil : " (폴더 없음: \($0))" } ?? ""
        throw CommandError(description: "\(exe): \(String(cString: strerror(failed)))\(at)")
    }
    let child = pid
    Thread {
        if let ending {
            var info = siginfo_t()
            while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
            ending(child)
        }
        var raw: Int32 = 0
        while waitpid(child, &raw, 0) == -1 && errno == EINTR {}
        let signal = raw & 0x7f
        exited(signal == 0 ? (raw >> 8) & 0xff : signal)
    }.start()
    return pid
}

/// What `work` returns, for work that blocks for as long as a child runs: it gets a thread of its own. Swift runs all
/// the app's tasks on as many threads as the Mac has cores, and with each of them blocked no task goes on.
public func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { c in Thread { c.resume(returning: work()) }.start() }
}

/// A pipe for a child's input or output, which only that child gets. SwiftTerm forks for a terminal, and its program
/// holds each descriptor not marked close-on-exec: a command's pipe taken so ends only with the terminal, and the
/// command's reader waits as long.
/// ponytail: a fork between the pipe's making and its marking still takes it (macOS has no pipe2); one lock around
/// both and the terminal's start if that shows.
public func childPipe() -> Pipe {
    let pipe = Pipe()
    for end in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { _ = fcntl(end.fileDescriptor, F_SETFD, FD_CLOEXEC) }
    return pipe
}

/// Runs `argv` directly, never through a shell. A non-zero exit is a result, not a
/// throw; the caller decides what to do with the output. Throws only when
/// the program cannot be found or started. A child stopped by `timeout` never has the status 0: one that
/// ends with it at the SIGTERM, as a tmux client does, has SIGTERM.
/// `unset` names variables the child must not inherit.
/// `input` is what the child reads as its standard input, nothing without it; `cwd` is the folder it runs in.
/// `maxOutput` stops reading once that many bytes of output are in (a few more may come with the last read): the
/// output is then closed, the child's next write fails and it ends by itself, with whatever status that gives.
/// `startKiller` starts the timeout's killer and `signal` sends its signals; tests start it late and record them.
/// `base` is the environment `env` and `unset` change: the app's own; tests give theirs instead of setenv, which races
/// with the other tests' reads of the process environment.
func runCommand(_ argv: [String], timeout: TimeInterval, base: [String: String] = ProcessInfo.processInfo.environment,
                env: [String: String] = [:], unset: Set<String> = [],
                input: Data? = nil, cwd: String? = nil, maxOutput: Int? = nil,
                startKiller: (@escaping @Sendable () -> Void) -> Void = { Thread(block: $0).start() },
                signal: @escaping @Sendable (pid_t, Int32) -> Void = { _ = kill($0, $1) }) throws -> CommandResult {
    guard let exe = resolveExecutable(argv[0]) else { throw CommandError(description: "\(argv[0]): not found") }
    let environment = childEnvironment(base: base, extra: env).filter { !unset.contains($0.key) }
    // stderr goes to a file so a chatty child can never fill a second pipe while we drain stdout
    let errURL = FileManager.default.temporaryDirectory.appending(path: "tower-\(UUID().uuidString).err")
    FileManager.default.createFile(atPath: errURL.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: errURL) }
    let errFile = try FileHandle(forWritingTo: errURL)
    let out = childPipe()
    // from a file, like stderr: a pipe would need a writer beside the reader of stdout
    let inURL = FileManager.default.temporaryDirectory.appending(path: "tower-\(UUID().uuidString).in")
    defer { try? FileManager.default.removeItem(at: inURL) }
    var stdin: FileHandle?
    if let input {
        try input.write(to: inURL)
        stdin = try FileHandle(forReadingFrom: inURL)
    }
    defer { try? stdin?.close() }
    let exited = DispatchSemaphore(value: 0), ended = DispatchSemaphore(value: 0)
    let state = OSAllocatedUnfairLock(initialState: (status: Int32?.none, timedOut: false))
    let pid: pid_t
    do {
        pid = try startProgram(exe, Array(argv.dropFirst()), env: environment, cwd: cwd, stdin: stdin?.fileDescriptor,
                               stdout: out.fileHandleForWriting.fileDescriptor, stderr: errFile.fileDescriptor) { code in
            state.withLock { $0.status = code }
            exited.signal()
            ended.signal()
        }
    } catch {
        try? errFile.close()
        try? out.fileHandleForWriting.close()
        throw error
    }
    try? errFile.close()
    // the child has its own copy: with ours open the read below would never see the end
    try? out.fileHandleForWriting.close()
    // The timeout waits on a thread of its own, not a GCD worker: with every worker blocked in a command (about
    // 64), a killer scheduled on a global queue ran only when one of them returned (T130: 0.5 s became 7 s).
    // The deadline is taken here, not in the thread: a thread that starts late must not lengthen it (R51 L1). A child
    // that ignores SIGTERM gets SIGKILL a second later, or this call would never return (R51 L3). Both waits are for
    // the child's own exit, not for its output to close: a grandchild may hold the output on after the child ended,
    // and a signal then would go to a pid that may be another process's by now (R55 L1).
    let deadline = DispatchTime.now() + timeout
    startKiller {
        guard ended.wait(timeout: deadline) == .timedOut else { return }
        state.withLock { $0.timedOut = true }
        signal(pid, SIGTERM)
        if ended.wait(timeout: .now() + killGrace) == .timedOut { signal(pid, SIGKILL) }
    }
    let reader = out.fileHandleForReading
    var data = Data()
    while data.count < maxOutput ?? .max {
        var output = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
        guard poll(&output, 1, 100) > 0 else {
            // A tmux client hands its output to the server, and a server that does not answer holds it open after the
            // client ended.
            if state.withLock({ $0.timedOut && $0.status != nil }) { break }
            continue
        }
        let chunk = reader.availableData
        if chunk.isEmpty { break }
        data.append(chunk)
    }
    // no signal here: the child may have ended, and its pid may be another process's by now (R55 L1)
    try? reader.close()
    exited.wait()
    let err = (try? Data(contentsOf: errURL)) ?? Data()
    let (status, timedOut) = state.withLock { ($0.status ?? 0, $0.timedOut) }
    return CommandResult(status: timedOut && status == 0 ? SIGTERM : status,
                         stdout: String(decoding: data, as: UTF8.self),
                         stderr: String(decoding: err, as: UTF8.self))
}

/// How long a child has to end after SIGTERM before SIGKILL.
public let killGrace: TimeInterval = 1

func warn(_ message: String) {
    FileHandle.standardError.write(Data("control-tower: \(message)\n".utf8))
}
