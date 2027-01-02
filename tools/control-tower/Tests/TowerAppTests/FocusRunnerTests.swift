import Foundation
import os
import Testing
@testable import TowerApp
import TowerTestSupport

/// A child that writes more stderr than a pipe buffer (64 KB) must not stall the runner.
@Test(.timeLimit(.minutes(1))) func largeStderrDoesNotHang() async {
    do {
        try await FocusRunner.run([["perl", "-e", "print STDERR 'x' x 200000; exit 1"]])
        Issue.record("expected failure")
    } catch let e as CommandError {
        #expect(e.output.count == 200000)
    } catch {
        Issue.record("unexpected \(error)")
    }
}

/// A program that cannot launch throws instead of leaving the stderr drain waiting.
@Test(.timeLimit(.minutes(1))) func unlaunchableProgramThrows() async {
    await #expect(throws: (any Error).self) {
        try await FocusRunner.run([["no-such-program-control-tower"]])
    }
}

/// T223: the timeout fires while every GCD worker is blocked. A timer on a global queue waited for a worker to come back:
/// a 1 s timeout took 27 s on CI. The workers are let go after 20 s, so 20 s is what the old timer took here.
/// T228: the child's death is timed on a thread of its own, which lets the workers go at once. Timing `run`'s return
/// instead also timed the wait for a cooperative thread, and tests blocked on GCD held them all: 19 s on CI.
@Test(.enabled(if: gcdBlockingTestsOn, "blocks every GCD worker: CT_GCD_BLOCKING_TESTS=1"))
func theTimeoutFiresWhileEveryGCDWorkerIsBlocked() async throws {
    let pidFile = FileManager.default.temporaryDirectory.appending(path: "t228-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: pidFile) }
    let release = await blockEveryGCDWorker()
    defer { release() }
    let start = Date()
    let died = OSAllocatedUnfairLock<Date?>(initialState: nil), watched = DispatchSemaphore(value: 0)
    let returned = OSAllocatedUnfairLock(initialState: false)
    Thread {
        var pid: pid_t = 0
        // T44: `run` returns only once the child has ended: read once more after that, then stop looking
        while pid == 0, Date().timeIntervalSince(start) < 30 {
            let ended = returned.withLock { $0 }
            pid = (try? String(contentsOfFile: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
            if ended { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        while pid != 0, kill(pid, 0) == 0, Date().timeIntervalSince(start) < 30 { Thread.sleep(forTimeInterval: 0.01) }
        // no pid though `run` returned: the child was stopped before its first line ran (a loaded machine: 30 s here
        // before T44), so the timeout fired
        let at = pid == 0 && returned.withLock { $0 } ? start : Date()
        died.withLock { $0 = at }
        release()
        watched.signal()
    }.start()
    await #expect(throws: CommandError.self) {
        try await FocusRunner.run([["/bin/sh", "-c", "echo $$ > \(pidFile); exec /bin/sleep 300"]], timeout: 1, dryRun: nil)
    }
    returned.withLock { $0 = true }
    await withCheckedContinuation { c in Thread { watched.wait(); c.resume() }.start() }
    let took = died.withLock { $0 }.map { $0.timeIntervalSince(start) } ?? .infinity
    #expect(took < 10, "the child died after \(took) s")
}

@Test(.timeLimit(.minutes(testPatienceMinutes)))
func aCommandThatIgnoresSIGTERMIsKilledAndNotWaitedForThroughItsChild() async throws {
    let pidFile = FileManager.default.temporaryDirectory.appending(path: "tower-focus-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: pidFile) }
    let script = "trap '' TERM; echo $$ > '\(pidFile)'; /bin/sleep 60; exit 0"
    var error: CommandError?
    // a SIGTERM that comes before the trap is set ends the script: start it again
    repeat {
        error = await #expect(throws: CommandError.self) { try await FocusRunner.run([["/bin/sh", "-c", script]], timeout: 2, dryRun: nil) }
    } while !FileManager.default.fileExists(atPath: pidFile)
    #expect(error?.status == SIGKILL)
    let group = try #require(pid_t(try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(-group, SIGKILL) == 0, "its child still runs, and holds its stderr")
}

@Test(.timeLimit(.minutes(testPatienceMinutes)))
func aCommandGivenLongerToEndCleansUp() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "tower-focus-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: file) }
    let script = "trap '/bin/sleep 3; echo cleaned > \(file); exit 0' TERM; echo ready > \(file); while :; do /bin/sleep 0.1; done"
    // a SIGTERM that comes before the trap is set ends the script: start it again
    repeat {
        await #expect(throws: CommandError.self) { try await FocusRunner.run([["/bin/sh", "-c", script]], timeout: 2, grace: 60, dryRun: nil) }
    } while !FileManager.default.fileExists(atPath: file)
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "cleaned\n")
}

/// A focus plan's command gets a Hangul name letter for letter (a tmux session's, a team's).
@Test(.timeLimit(.minutes(1))) func aFocusCommandGetsItsArgumentsLetterForLetter() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "tower-focus-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: file) }
    try await FocusRunner.run([["/bin/sh", "-c", #"printf %s "$1" > "$2""#, "sh", "=한글 세션", file]], dryRun: nil)
    let got = try String(contentsOfFile: file, encoding: .utf8)
    #expect(Array(got.unicodeScalars) == Array("=한글 세션".unicodeScalars))
}

/// A focus command's input and output are /dev/null, as under `Process`: a program that writes a line or reads
/// its input does not fail on a closed descriptor.
@Test(.timeLimit(.minutes(1))) func aFocusCommandWritesToAndReadsFromDevNull() async throws {
    try await FocusRunner.run([["/bin/sh", "-c", "echo out && cat"]], dryRun: nil)
}

@Test(.timeLimit(.minutes(1))) func aFocusCommandThatCannotStartSaysWhy() async {
    do {
        try await FocusRunner.run([["/no/such/program"]], dryRun: nil)
        Issue.record("started")
    } catch {
        #expect(error.localizedDescription.contains("/no/such/program") && !error.localizedDescription.contains("error 1"), "\(error.localizedDescription)")
    }
}

/// A focus command's input and output are /dev/null itself, and its errors come back to the runner.
@Test(.timeLimit(.minutes(1))) func aFocusCommandsInputAndOutputAreDevNull() async throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "tower-focus-fds-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: file) }
    let script = #"r=; for n in 0 1 2; do if [ /dev/fd/$n -ef /dev/null ]; then r="$r y"; else r="$r n"; fi; done; printf %s "$r" > "$1""#
    try await FocusRunner.run([["/bin/sh", "-c", script, "sh", file]], dryRun: nil)
    #expect(try String(contentsOfFile: file, encoding: .utf8) == " y y n")
}
