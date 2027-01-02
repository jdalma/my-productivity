import Foundation
import Testing
@testable import TowerCore
import TowerTestSupport

/// A stall (a full stderr pipe nobody drains) would hold the child until the timeout kills it: status 0 is the check.
@Test func aLargeOutputIsReadWholeWithoutStalling() throws {
    let r = try runCommand(["/bin/sh", "-c", "head -c 8000000 /dev/zero | tr '\\0' x; head -c 300000 /dev/zero | tr '\\0' e >&2"],
                           timeout: 120)
    #expect(r.status == 0)
    #expect(r.stdout.utf8.count == 8_000_000)
    #expect(r.stderr.utf8.count == 300_000)
}

/// Killed by the timeout's SIGTERM, and back long before the child would have ended (T130: the wall bound allows a
/// loaded run's slow start; the status says it was our kill).
@Test func aChildPastItsTimeoutIsKilledAndReturns() throws {
    let start = Date()
    let r = try runCommand(["/bin/sleep", "300"], timeout: 0.5)
    #expect(r.status == SIGTERM)
    #expect(Date().timeIntervalSince(start) < 30)
}

/// Both block every GCD worker, so they must not overlap: run side by side, one's workers held the other's job past
/// 30 s on a 3-core CI runner. `blockEveryGCDWorker` also keeps them off TowerAppTests' (T223).
@Suite(.serialized, .enabled(if: gcdBlockingTestsOn, "blocks every GCD worker: CT_GCD_BLOCKING_TESTS=1"))
struct EveryGCDWorkerBlocked {
    /// The timeout fires while every GCD worker is blocked (T130): it waits on a thread of its own. Here the workers are
    /// let go after 20 s; a killer on a global queue would have waited for that.
    @Test func theTimeoutFiresWhileEveryGCDWorkerIsBlocked() async throws {
        // timed once the workers are held: the wait for the holder is another test's (T48)
        let (r, took) = try await Self.withEveryGCDWorkerBlocked {
            let start = Date()
            return (try runCommand(["/bin/sleep", "300"], timeout: 0.5), Date().timeIntervalSince(start))
        }
        #expect(r.status == SIGTERM)
        #expect(took < 10, "returned after \(took) s")
    }

    /// Every GCD worker held while `body` runs, and let go when it returns or throws (R51 L2); after 20 s regardless.
    private static func withEveryGCDWorkerBlocked<T>(_ body: () throws -> T) async rethrows -> T {
        let release = await blockEveryGCDWorker()
        defer { release() }
        return try body()
    }

    /// R51 L2: a body that throws still lets the workers go: a job on a global queue runs soon after, not 20 s later.
    @Test func blockedWorkersAreLetGoWhenTheBodyThrows() async throws {
        struct Thrown: Error {}
        let start = Date()
        await #expect(throws: Thrown.self) { try await Self.withEveryGCDWorkerBlocked { throw Thrown() } }
        let thrown = Date().timeIntervalSince(start)
        // no timeout needed: the workers go after 20 s regardless
        await withCheckedContinuation { c in DispatchQueue.global().async { c.resume() } }
        let took = Date().timeIntervalSince(start) - thrown
        #expect(took < 10, "threw after \(thrown) s, the job ran after \(took) s")
    }
}

/// R51 L1: the timeout counts from before the killer's thread exists, so a thread that starts late kills on time, not
/// a whole timeout after it starts. Here it starts 5 s late with a 4 s timeout: it kills at once (about 5 s), not at 9 s.
@Test func aKillerThatStartsLateStillKillsAtTheDeadline() throws {
    let start = Date()
    let r = try runCommand(["/bin/sleep", "300"], timeout: 4, startKiller: { killer in
        Thread { Thread.sleep(forTimeInterval: 5); killer() }.start()
    })
    let took = Date().timeIntervalSince(start)
    #expect(r.status == SIGTERM)
    #expect(took < 7.5, "returned after \(took) s")
}

/// R51 L3: a child that ignores SIGTERM is killed with SIGKILL a second later, and the call returns.
@Test func aChildThatIgnoresTheTermSignalIsKilled() throws {
    let start = Date()
    // an ignored signal stays ignored across exec, so sleep itself ignores TERM. The timeout leaves the shell time to
    // set its trap even when the tests run side by side: a TERM before the trap ends the shell itself.
    let r = try runCommand(["/bin/sh", "-c", "trap '' TERM; exec /bin/sleep 300"], timeout: 3)
    #expect(r.status == SIGKILL)
    #expect(Date().timeIntervalSince(start) < 30)
}

/// A tmux client whose server does not answer does this.
@Test func aCommandThatEndsWellWhenItsTimeIsUpDidNotSucceed() throws {
    let r = try runCommand(["/bin/sh", "-c", "trap 'kill $!; exit 0' TERM; /bin/sleep 300 & wait"], timeout: 0.5)
    #expect(r.status == SIGTERM)
}

@Test func theExitStatusIsReported() throws {
    #expect(try runCommand(["/bin/sh", "-c", "exit 3"], timeout: 5).status == 3)
    #expect(try runCommand(["/bin/sh", "-c", "printf hi"], timeout: 5).stdout == "hi")
}

/// R55 L1: the child ends at SIGTERM while a grandchild it started holds the output on: no SIGKILL follows, nor any
/// signal once the child is gone.
@Test func noSignalFollowsAChildThatEndedWhileAGrandchildHoldsItsOutput() throws {
    final class Sent: @unchecked Sendable {
        let lock = NSLock()
        var signals: [Int32] = []
        func add(_ s: Int32) { lock.lock(); signals.append(s); lock.unlock() }
    }
    let sent = Sent()
    let start = Date()
    // the timeout leaves the shell time to start the grandchild, tests running side by side
    let r = try runCommand(["/bin/sh", "-c", "/bin/sleep 30 & exec /bin/sleep 300"], timeout: 3,
                           signal: { pid, s in sent.add(s); _ = kill(pid, s) })
    #expect(r.status == SIGTERM)
    #expect(Date().timeIntervalSince(start) < 25, "waited for the grandchild to let the output go")
    Thread.sleep(forTimeInterval: killGrace + 0.5)
    #expect(sent.signals == [SIGTERM])
}

/// A child that ends before its timeout, while a grandchild holds the output past it, gets no signal at all.
@Test func aChildThatEndedBeforeItsTimeoutGetsNoSignal() throws {
    final class Sent: @unchecked Sendable {
        let lock = NSLock()
        var signals: [Int32] = []
        func add(_ s: Int32) { lock.lock(); signals.append(s); lock.unlock() }
    }
    let sent = Sent()
    let r = try runCommand(["/bin/sh", "-c", "/bin/sleep 5 & exit 0"], timeout: 3, signal: { pid, s in sent.add(s); _ = kill(pid, s) })
    #expect(r.status == 0)
    #expect(sent.signals.isEmpty)
}

/// A program started by the app gets its arguments letter for letter. Foundation's `Process` hands them over in
/// the file system's form, Hangul taken apart into jamo: a team named in Hangul would be another name to my-team
/// and to tmux.
@Test func aProgramGetsItsArgumentsLetterForLetter() throws {
    let args = ["실험실", "--team", "한글 팀", "가\"나'다\\라$HOME`x`", "줄\n바꿈", "", "-n", "🙂 둘 다", "plain", "é", "e\u{301}"]
    let got = try runCommand(["/usr/bin/printf", "%s\u{1}"] + args, timeout: 10)
    #expect(got.status == 0, "\(got.stderr)")
    let parts = got.stdout.split(separator: "\u{1}", omittingEmptySubsequences: false).dropLast().map { Array($0.unicodeScalars) }
    #expect(parts == args.map { Array($0.unicodeScalars) })
}

/// A path taken apart into jamo is the same file to the file system: only a program that compares names itself
/// needs the letters as they were.
@Test func aPathInJamoIsTheSameFile() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-nfd-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    try Data("x".utf8).write(to: URL(fileURLWithPath: dir + "/한글.json"))
    let jamo = "한글.json".decomposedStringWithCanonicalMapping
    #expect(Array(jamo.unicodeScalars) != Array("한글.json".unicodeScalars))
    #expect(try runCommand(["/bin/cat", dir + "/" + jamo], timeout: 10).stdout == "x")
}

/// A program with no input reads the end of /dev/null, as under `Process`: not a closed descriptor, which `cat`
/// and a shell's `read` take for an error.
@Test func aProgramWithNoInputReadsNothingFromDevNull() throws {
    let r = try runCommand(["/bin/sh", "-c", "cat && echo ok"], timeout: 10)
    #expect(r.status == 0 && r.stdout == "ok\n" && r.stderr.isEmpty, "\(r.status) \(r.stderr)")
}

/// A program leads a process group of its own, as under `Process`: a signal to the app's group is not its.
@Test func aProgramLeadsItsOwnProcessGroup() throws {
    let r = try runCommand(["/bin/sh", "-c", "echo $$; ps -o pgid= -p $$"], timeout: 10)
    let ids = r.stdout.split(whereSeparator: \.isWhitespace)
    #expect(ids.count == 2 && ids[0] == ids[1], "\(r.stdout)")
    #expect(ids.first.flatMap { Int32($0) } != getpgrp())
}

/// What an alert shows when a program cannot be started: its path and why, and the folder when that is what is missing.
@Test func aProgramThatCannotStartSaysWhy() {
    #expect(throws: (any Error).self) { try startProgram("/no/such/program", [], env: [:], stdin: nil, stdout: nil, stderr: nil) { _ in } }
    do {
        _ = try startProgram("/bin/echo", [], env: [:], cwd: "/no/such/folder", stdin: nil, stdout: nil, stderr: nil) { _ in }
        Issue.record("started")
    } catch {
        #expect(error.localizedDescription.contains("/bin/echo") && error.localizedDescription.contains("폴더 없음: /no/such/folder"), "\(error.localizedDescription)")
    }
}

/// A program the app starts has the app's descriptors 0, 1 and 2 only. One it kept of another (a pipe to another
/// child, a file being written) would hold that pipe open after the app closed its end, and a reader waiting for
/// the end would wait for good.
@Test func aProgramGetsNoOtherDescriptorOfTheApps() throws {
    var ends: [Int32] = [0, 0]
    #expect(pipe(&ends) == 0)
    defer { ends.forEach { close($0) } }
    // open in the parent and not close-on-exec: only the launcher keeps it from the child
    #expect(fcntl(ends[1], F_SETFD, 0) == 0)
    let r = try runCommand(["/bin/sh", "-c", "if [ -e /dev/fd/\(ends[1]) ]; then echo open; else echo closed; fi"], timeout: 10)
    #expect(r.stdout == "closed\n", "descriptor \(ends[1]): \(r.stdout) \(r.stderr)")
}

/// Input and output a caller does not give are /dev/null itself: not closed, and not the app's own.
@Test func whatACallerDoesNotGiveIsDevNull() throws {
    let file = FileManager.default.temporaryDirectory.appending(path: "tower-fds-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: file) }
    let script = #"r=; for n in 0 1 2; do if [ /dev/fd/$n -ef /dev/null ]; then r="$r y"; else r="$r n"; fi; done; printf %s "$r" > "$1""#
    let done = DispatchSemaphore(value: 0)
    _ = try startProgram("/bin/sh", ["-c", script, "sh", file], env: [:], stdin: nil, stdout: nil, stderr: nil) { _ in done.signal() }
    #expect(done.wait(timeout: .now() + testPatience) == .success)
    #expect(try String(contentsOfFile: file, encoding: .utf8) == " y y y")
    // a command with no input: its input alone is /dev/null, its output and errors are the caller's
    let r = try runCommand(["/bin/sh", "-c", "for n in 0 1 2; do [ /dev/fd/$n -ef /dev/null ] && echo $n; done"], timeout: 10)
    #expect(r.stdout == "0\n", "\(r.stdout) \(r.stderr)")
}
