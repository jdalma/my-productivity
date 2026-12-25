import AppKit
import os
import TowerCore

// The language servers the editors use (G4 I11): one process per LanguageServerKey on stdio, its output framed by
// LSPFrameReader and handed over in the order it was written. Which keys run is LanguageServerPool's.

@MainActor final class LanguageServerHost {
    static let shared = LanguageServerHost()
    private static let log = Logger(subsystem: "local.control-tower", category: "lsp")

    private final class Server {
        let process: Process
        let input: FileHandle
        /// Every use of `input` once the server runs: a write waits here, off the main thread, while the server does not
        /// read, and `input` closes only after the writes before it.
        let writes = DispatchQueue(label: "local.control-tower.lsp-writes")
        var reader = LSPFrameReader()
        let launch: Launch

        init(process: Process, input: FileHandle, launch: Launch) {
            self.process = process
            self.input = input
            self.launch = launch
        }

        var onMessage: (String) -> Void { launch.onMessage }
        var onExit: () -> Void { launch.onExit }
    }

    /// How a server was started, to start it the same way again (`resume`).
    private struct Launch {
        let key: LanguageServerKey
        let executable: String
        let arguments: [String]
        let onMessage: (String) -> Void
        let onExit: () -> Void
    }

    private var pool = LanguageServerPool()
    private var servers: [LanguageServerKey: Server] = [:]
    /// The servers of an editor no window shows, stopped until it shows again (T41), by editor.
    private var suspended: [Int: [Launch]] = [:]
    private var quit: NSObjectProtocol?

    init() {
        // the app quitting stops every server; a server also ends by itself when its stdin closes with the app
        quit = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAll() }
        }
    }

    func isRunning(_ key: LanguageServerKey) -> Bool { servers[key] != nil }

    /// Starts the server of `key` in its root unless it runs. Its messages go to `onMessage` in the order it wrote them;
    /// `onExit` runs if it ends by itself. nil when it runs; the reason it could not start otherwise.
    func start(_ key: LanguageServerKey, executable: String, arguments: [String],
               onMessage: @escaping (String) -> Void, onExit: @escaping () -> Void) -> String? {
        guard pool.want(key) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: key.root)
        process.environment = languageServerEnvironment()
        let stdin = childPipe(), stdout = childPipe()
        // a write to a server that has ended fails; without this its SIGPIPE ends the app
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        // A key may run a new process before the old one's end comes (stopped, then started again at once: T41, R40 M1):
        // what a process reports goes to the server of its key only while that server is still this process.
        let id = ObjectIdentifier(process)
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            // the main queue keeps the reads in order; a Task per read might not
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.received(data, from: key, process: id) } }
        }
        process.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(key, process: id) } }
        }
        do {
            try process.run()
        } catch {
            pool.exited(key)
            return error.localizedDescription
        }
        servers[key] = Server(process: process, input: stdin.fileHandleForWriting,
                              launch: Launch(key: key, executable: executable, arguments: arguments, onMessage: onMessage, onExit: onExit))
        Self.log.info("language server \(key.server, privacy: .public) started in \(key.root, privacy: .public)")
        return nil
    }

    /// Writes one message to the server of `key`, after the ones sent before it. `done` gets false when the server does
    /// not run or takes no more.
    func send(_ key: LanguageServerKey, _ message: String, done: @escaping @MainActor (Bool) -> Void) {
        guard let server = servers[key] else { return done(false) }
        Self.log.debug("to \(key.server, privacy: .public): \(Self.summary(message), privacy: .public)")
        server.writes.async { [input = server.input] in
            let written = (try? input.write(contentsOf: LSPFrameReader.frame(Data(message.utf8)))) != nil
            DispatchQueue.main.async { MainActor.assumeIsolated { done(written) } }
        }
    }

    /// An editor closed: its servers stop, and the ones it waited to start again are forgotten.
    func release(editor: Int) {
        suspended[editor] = nil
        pool.release(editor: editor).forEach(stop)
    }

    /// An editor no window shows (IdeParking): its servers stop, kept to start again by `resume`. The keys stopped.
    func suspend(editor: Int) -> [LanguageServerKey] {
        let keys = pool.release(editor: editor)
        suspended[editor, default: []] += keys.compactMap { servers[$0]?.launch }
        keys.forEach(stop)
        return keys
    }

    /// The editor shows again: the servers `suspend` stopped start again as they were started.
    func resume(editor: Int) {
        for l in suspended.removeValue(forKey: editor) ?? [] {
            if let failure = start(l.key, executable: l.executable, arguments: l.arguments, onMessage: l.onMessage, onExit: l.onExit) {
                Self.log.error("language server \(l.key.server, privacy: .public) did not start again: \(failure, privacy: .public)")
            }
        }
    }

    func stopAll() { pool.stopAll().forEach(stop) }

    private func stop(_ key: LanguageServerKey) {
        // taken out first: its end is then not reported as a server ending by itself
        guard let server = servers.removeValue(forKey: key) else { return }
        server.writes.async { [input = server.input] in try? input.close() }
        server.process.terminate()  // also ends a write that waits
    }

    private func received(_ data: Data, from key: LanguageServerKey, process: ObjectIdentifier) {
        guard let server = servers[key], ObjectIdentifier(server.process) == process else { return }
        do {
            for body in try server.reader.push(data) {
                let message = String(decoding: body, as: UTF8.self)
                Self.log.debug("from \(key.server, privacy: .public): \(Self.summary(message), privacy: .public)")
                server.onMessage(message)
            }
        } catch {
            Self.log.error("language server \(key.server, privacy: .public) wrote no LSP: \(String(describing: error), privacy: .public)")
            stop(key)
            pool.exited(key)
            server.onExit()
        }
    }

    /// A message's method and id, for the debug log (`log stream --level debug --predicate 'category == "lsp"'`).
    private static func summary(_ message: String) -> String {
        guard let m = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any] else { return "not JSON" }
        let id = m["id"].map { " #\($0)" } ?? ""
        return (m["method"] as? String ?? (m["error"] != nil ? "error" : "result")) + id
    }

    private func ended(_ key: LanguageServerKey, process: ObjectIdentifier) {
        guard let server = servers[key], ObjectIdentifier(server.process) == process else { return }
        servers[key] = nil
        pool.exited(key)
        Self.log.error("language server \(key.server, privacy: .public) ended (status \(server.process.terminationStatus))")
        server.onExit()
    }
}
