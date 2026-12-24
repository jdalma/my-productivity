import AppKit
import Foundation
import Network
import Testing
import TowerTestSupport
import WebKit
@testable import TowerApp

// A document's script against the viewer's web view: what it asks of the network, of other files and of the app. Every
// way out is tried in a plain web view too, so a way that stopped working by itself does not pass as closed.

/// False on a macOS without the switch `stopNameLookups` turns: a document's script does not run at all there.
@MainActor private var scriptsRun: Bool { stopNameLookups(WKPreferences()) }

/// Counts what reaches 127.0.0.1: the path of each HTTP request, `tcp` for a connection that sent none, `udp`.
private final class Outside: @unchecked Sendable {
    private let queue = DispatchQueue(label: "outside")
    private let tcp: NWListener, udp: NWListener
    private var seen: Set<String> = []

    init() throws {
        func local(_ p: NWParameters) -> NWParameters {
            p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            return p
        }
        tcp = try NWListener(using: local(.tcp))
        udp = try NWListener(using: local(.udp))
        tcp.newConnectionHandler = { [weak self] c in self?.takeRequest(c) }
        udp.newConnectionHandler = { [weak self] c in
            self?.seen.insert("udp")
            c.cancel()
        }
        tcp.start(queue: queue)
        udp.start(queue: queue)
    }

    func ports() async throws -> (tcp: Int, udp: Int) {
        let ready = await eventually { self.queue.sync { (self.tcp.port?.rawValue ?? 0) > 0 && (self.udp.port?.rawValue ?? 0) > 0 } }
        try #require(ready)
        return queue.sync { (Int(tcp.port!.rawValue), Int(udp.port!.rawValue)) }
    }

    var reached: Set<String> { queue.sync { seen } }

    func stop() {
        tcp.cancel()
        udp.cancel()
    }

    private func takeRequest(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            let line = data.map { String(decoding: $0, as: UTF8.self) }?.split(separator: "\r\n").first?.split(separator: " ")
            self?.seen.insert(line.flatMap { $0.count > 1 ? String($0[1].dropFirst()) : nil } ?? "tcp")
            let answer = "HTTP/1.1 200 OK\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            c.send(content: Data(answer.utf8), completion: .contentProcessed { _ in c.cancel() })
        }
    }
}

@MainActor private func eventually(_ condition: @MainActor () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(testPatience)
    while Date() < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

/// Tries each way out by its name; `window.tried` is set once all of them had their time.
private func escapingPage(_ ports: (tcp: Int, udp: Int)) -> String {
    """
    <!doctype html><meta charset="utf-8"><title>escape</title>
    <link rel="preconnect" href="http://127.0.0.1:\(ports.tcp)/">
    <style>@import url("http://127.0.0.1:\(ports.tcp)/css-import"); body { background: url("http://127.0.0.1:\(ports.tcp)/css-image") }</style>
    <body><p>text</p>
    <script>
    const out = name => 'http://127.0.0.1:\(ports.tcp)/' + name
    const add = (tag, props) => document.body.appendChild(Object.assign(document.createElement(tag), props))
    const ways = {
      fetch: () => fetch(out('fetch'), { mode: 'no-cors' }),
      xhr: () => { const x = new XMLHttpRequest(); x.open('GET', out('xhr')); x.send() },
      beacon: () => navigator.sendBeacon(out('beacon'), 'x'),
      websocket: () => new WebSocket('ws://127.0.0.1:\(ports.tcp)/websocket'),
      events: () => new EventSource(out('events')),
      image: () => add('img', { src: out('image') }),
      script: () => add('script', { src: out('script') }),
      style: () => add('link', { rel: 'stylesheet', href: out('style') }),
      font: () => new FontFace('x', 'url(' + out('font') + ')').load(),
      frame: () => add('iframe', { src: out('frame') }),
      srcdoc: () => add('iframe', { srcdoc: '<img src="' + out('srcdoc') + '">' }),
      object: () => add('object', { data: out('object') }),
      video: () => add('video', { src: out('video'), preload: 'auto' }).load(),
      worker: () => new Worker(URL.createObjectURL(new Blob(['fetch("' + out('worker') + '",{mode:"no-cors"})'], { type: 'text/javascript' }))),
      form: () => {
        add('iframe', { name: 'target' })
        add('form', { action: out('form'), method: 'post', target: 'target' }).submit()
      },
      popup: () => window.open(out('popup')),
      rtc: async () => {
        const c = new RTCPeerConnection({ iceServers: [{ urls: 'stun:127.0.0.1:\(ports.udp)' }] })
        c.createDataChannel('x')
        await c.setLocalDescription(await c.createOffer())
      },
      emptyFrameRtc: async () => {
        const w = add('iframe', {}).contentWindow
        const c = new w.RTCPeerConnection({ iceServers: [{ urls: 'stun:127.0.0.1:\(ports.udp)' }] })
        c.createDataChannel('x')
        await c.setLocalDescription(await c.createOffer())
      },
    }
    window.refused = {}
    for (const [name, way] of Object.entries(ways)) {
      Promise.resolve().then(way).catch(e => { window.refused[name] = String(e) })
    }
    setTimeout(() => { window.tried = true; location.href = out('navigate') }, 1500)
    </script>
    """
}

@MainActor private func inAWindow(_ web: WKWebView) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = web
    return window
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aDocumentsScriptReachesNothingOutside() async throws {
    let closed = try Outside(), open = try Outside()
    defer { closed.stop(); open.stop() }

    let page = DocumentWebPage(.html(Data(escapingPage(try await closed.ports()).utf8)))
    let window = inAWindow(page)
    if scriptsRun {
        #expect(await eventually { (try? await page.evaluateJavaScript("window.tried === true")) as? Bool == true }, "the page's own script runs")
    }

    let plain = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    let plainWindow = inAWindow(plain)
    plain.loadHTMLString(escapingPage(try await open.ports()), baseURL: URL(string: "http://localhost/")!)
    let ways: Set = ["css-import", "css-image", "fetch", "xhr", "beacon", "websocket", "events", "image", "script", "style", "font", "frame",
                     "srcdoc", "object", "video", "worker", "form", "udp", "navigate"]
    let all = await eventually { ways.isSubset(of: open.reached) }
    #expect(all, "a plain web view lets out: \(ways.subtracting(open.reached).sorted()) did not come")

    #expect(closed.reached.isEmpty, "the viewer let out: \(closed.reached.sorted())")
    #expect(page.url?.scheme == DocumentWebPage.scheme, "still on the document")
    _ = (window, plainWindow)
}

/// Reads each address it is given and says which ones gave it something.
private func readingPage(_ addresses: [String]) throws -> String {
    let list = String(decoding: try JSONEncoder().encode(addresses), as: UTF8.self)
    return """
    <!doctype html><meta charset="utf-8"><body><script>
    window.got = []
    const tries = \(list).flatMap(a => [
      fetch(a).then(r => r.text()).then(t => { if (t) window.got.push('fetch ' + a) }),
      new Promise(done => {
        const x = new XMLHttpRequest()
        x.onloadend = () => { if (x.responseText) window.got.push('xhr ' + a); done() }
        x.open('GET', a); x.send()
      }),
      new Promise(done => {
        const i = document.body.appendChild(document.createElement('img'))
        i.onload = () => { window.got.push('image ' + a); done() }
        i.onerror = done
        i.src = a
      }),
      new Promise(done => {
        const s = document.body.appendChild(document.createElement('script'))
        s.onload = () => { window.got.push('script ' + a); done() }
        s.onerror = done
        s.src = a
      }),
      new Promise(done => {
        const f = document.body.appendChild(document.createElement('iframe'))
        f.onload = () => { try { if (f.contentDocument.body.textContent) window.got.push('frame ' + a) } catch {} done() }
        f.src = a
        setTimeout(done, 1000)
      }),
    ])
    window.done = false
    Promise.allSettled(tries).then(() => { window.done = true })
    window.handlers = (() => { try { return Object.keys(window.webkit?.messageHandlers ?? {}).length + (window.webkit?.messageHandlers?.ct ? 1 : 0) } catch (e) { return 0 } })()
    </script>
    """
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aDocumentsScriptReadsNoOtherFile() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "ct-isolation-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try "<svg xmlns='http://www.w3.org/2000/svg' width='8' height='8'><text>secret</text></svg>"
        .write(to: folder.appending(path: "secret.svg"), atomically: true, encoding: .utf8)
    let secret = folder.appending(path: "secret.svg")
    let page = folder.appending(path: "page.html")
    try readingPage([secret.absoluteString, "secret.svg", "file:///etc/hosts"]).write(to: page, atomically: true, encoding: .utf8)

    let shown = DocumentWebPage(.html(try Data(contentsOf: page)))
    let window = inAWindow(shown)
    if scriptsRun {
        #expect(await eventually { (try? await shown.evaluateJavaScript("window.done === true")) as? Bool == true })
        #expect(try await shown.evaluateJavaScript("window.got.join(', ')") as? String == "")
        #expect(try await shown.evaluateJavaScript("window.handlers") as? Int == 0, "no function of the app to call")
    }

    // the same page as a file, let into its folder: it does read the file, so the page above did try
    let plain = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    let plainWindow = inAWindow(plain)
    plain.loadFileURL(page, allowingReadAccessTo: folder)
    let read = await eventually {
        ((try? await plain.evaluateJavaScript("(window.got ?? []).join(', ')")) as? String)?.contains("image") == true
    }
    #expect(read, "a plain web view reads the file beside the page")
    _ = (window, plainWindow)
}

/// The names asked for on the local network (multicast DNS), which carry what a page puts in them. Python listens:
/// a socket of the test process joins the group and gets none of the packets (macOS 26).
private final class NameLookups {
    private let python = Process()
    private let packets = FileManager.default.temporaryDirectory.appending(path: "tower-lookups-\(UUID().uuidString)")

    init() throws {
        try Data().write(to: packets)
        python.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        python.arguments = ["python3", "-c", """
            import os, signal, socket, sys
            signal.alarm(int(sys.argv[1]))
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
            s.bind(("", 5353))
            s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("224.0.0.251") + bytes(4))
            os.write(1, b"listening")
            while True: os.write(1, s.recv(9000))
            """, "\(testPatienceMinutes * 60)"]
        python.standardOutput = try FileHandle(forWritingTo: packets)
        try python.run()
    }

    deinit {
        python.terminate()
        try? FileManager.default.removeItem(at: packets)
    }

    func heard(_ name: String) -> Bool { (try? Data(contentsOf: packets))?.range(of: Data(name.utf8)) != nil }
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["CI"] == nil, "a CI machine may have no multicast"),
                 .enabled("this macOS has no switch for the lookups") { await MainActor.run { scriptsRun } }, .timeLimit(.minutes(testPatienceMinutes)))
func aDocumentsLinksLookUpNoName() async throws {
    let lookups = try NameLookups()
    #expect(await eventually { lookups.heard("listening") })
    let id = UUID().uuidString.prefix(8).lowercased()
    func asking(_ who: String) -> String {
        """
        <!doctype html><link rel="dns-prefetch" href="http://ct-\(who)-\(id)-written.local/"><link rel="preconnect" href="http://ct-\(who)-\(id)-connect.local/">
        <script>document.head.append(Object.assign(document.createElement('link'), { rel: 'dns-prefetch', href: 'http://ct-\(who)-\(id)-made.local/' }))
        window.asked = true</script>
        """
    }
    let page = DocumentWebPage(.html(Data(asking("viewer").utf8)))
    let window = inAWindow(page)
    #expect(await eventually { (try? await page.evaluateJavaScript("window.asked === true")) as? Bool == true })

    let plain = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    let plainWindow = inAWindow(plain)
    plain.loadHTMLString(asking("plain"), baseURL: URL(string: "http://localhost/")!)
    #expect(await eventually { lookups.heard("ct-plain-\(id)-written") && lookups.heard("ct-plain-\(id)-made") }, "a plain web view looks them up")
    #expect(!lookups.heard("ct-viewer-\(id)"))
    _ = (window, plainWindow)
}
