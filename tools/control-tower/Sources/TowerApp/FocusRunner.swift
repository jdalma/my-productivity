import Foundation
import os
import TowerCore

struct CommandError: LocalizedError {
    let argv: [String]
    let output: String
    var status: Int32 = 0
    var errorDescription: String? { "\(argv.joined(separator: " ")) failed: \(output)" }
}

/// Runs a focus plan's argv arrays in order, without a shell. Stops at the
/// first failing command. Focus is the only thing the app ever does to a pane.
enum FocusRunner {
    /// Under `TOWER_DRY_RUN` each command is written to that file instead of run, and counts as done (T96).
    /// `env` replaces the app's environment for the commands (my-team's, `myTeamEnvironment`); nil keeps it.
    /// A command still running after `timeout` seconds is sent SIGTERM, then SIGKILL if it still runs `grace` seconds
    /// later, and counts as failed.
    static func run(_ commands: [[String]], env: [String: String]? = nil, cwd: String? = nil, timeout: TimeInterval? = nil,
                    grace: TimeInterval = killGrace, dryRun: String? = towerDryRun) async throws {
        for argv in commands {
            let argv = resolved(argv)
            if let dryRun {
                recordDryRun((cwd.map { "cd \(shellCommandLine([$0])) && " } ?? "") + shellCommandLine(argv), to: dryRun)
            } else {
                try await exec(argv, env: env, cwd: cwd, timeout: timeout, grace: grace)
            }
        }
    }

    /// No shell parses anything. A GUI app's PATH lacks Homebrew, so `tmux` is TowerCore's resolved path with the
    /// test instance's socket, if any; `open` lives in /usr/bin; an absolute path (my-team's) is run as it is.
    static func resolved(_ argv: [String], tmux: [String] = towerTmux) -> [String] {
        if argv[0].hasPrefix("/") { return argv }
        return argv[0] == "tmux" ? tmux + argv.dropFirst() : ["/usr/bin/\(argv[0])"] + argv.dropFirst()
    }

    private static func exec(_ argv: [String], env: [String: String]?, cwd: String?, timeout: TimeInterval?,
                             grace: TimeInterval) async throws {
        let err = childPipe()
        // Drain stderr while the child runs: a full pipe (64 KB) would block it from exiting.
        let drained = Task.detached { await onOwnThread { err.fileHandleForReading.readDataToEndOfFile() } }
        let status: Int32
        // the pid, not the Process, goes to the timer; `ended` under the lock keeps it from signalling a reused pid
        let state = OSAllocatedUnfairLock(initialState: (ended: false, timedOut: false))
        let exited = DispatchSemaphore(value: 0)
        do {
            status = try await withCheckedThrowingContinuation { c in
                let pid: pid_t
                do {
                    // not Foundation's Process: a Hangul name (a tmux session's, a team's) reaches the program as it is
                    pid = try startProgram(argv[0], Array(argv.dropFirst()), env: env ?? ProcessInfo.processInfo.environment, cwd: cwd,
                                           stdin: nil, stdout: nil, stderr: err.fileHandleForWriting.fileDescriptor) { code in
                        state.withLock { $0.ended = true }
                        exited.signal()
                        c.resume(returning: code)
                    }
                } catch { c.resume(throwing: error); return }
                // the child has its own copy: with ours open the drain would never end
                try? err.fileHandleForWriting.close()
                guard let timeout else { return }
                // On a thread of its own, as runCommand's (T130): a timer on a global queue fired only once a GCD
                // worker came back, so with all of them blocked a 1 s timeout took 27 s (T223).
                let deadline = DispatchTime.now() + timeout
                Thread {
                    func end(_ signal: Int32) {
                        state.withLock { s in
                            guard !s.ended else { return }
                            s.timedOut = true
                            kill(pid, signal)
                        }
                    }
                    guard exited.wait(timeout: deadline) == .timedOut else { return }
                    end(SIGTERM)
                    // a tmux client does not get to its SIGTERM while it has more to send than a stopped server takes in
                    if exited.wait(timeout: .now() + grace) == .timedOut { end(SIGKILL) }
                }.start()
            }
        } catch {
            try? err.fileHandleForWriting.close()  // never launched: end the drain
            throw error
        }
        // before the drain: a child the command leaves running keeps its stderr open
        if let timeout, state.withLock({ $0.timedOut }) {
            throw CommandError(argv: argv, output: "\(Int(timeout))초 안에 끝나지 않아 멈췄습니다.", status: status)
        }
        let text = String(decoding: await drained.value, as: UTF8.self)
        guard status == 0 else {
            throw CommandError(argv: argv, output: text.trimmingCharacters(in: .whitespacesAndNewlines), status: status)
        }
    }
}
