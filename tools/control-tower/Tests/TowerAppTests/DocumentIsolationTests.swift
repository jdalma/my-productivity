import AppKit
import Foundation
import Network
import Testing
import TowerTestSupport
import WebKit
@testable import TowerApp

@MainActor private var scriptsRun: Bool { stopResourceHints(WKPreferences()) }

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
        // at once: a preconnect sends no request, and macOS closes it only after 30 s
        seen.insert("tcp")
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            let line = data.map { String(decoding: $0, as: UTF8.self) }?.split(separator: "\r\n").first?.split(separator: " ")
            if let line, line.last?.hasPrefix("HTTP/") == true { self?.seen.insert(String(line[1].dropFirst())) }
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

private func svg(preconnecting port: Int) -> String {
    let link = #"<h:link rel="preconnect" href="http://127.0.0.1:\#(port)/"/>"#
    return """
    <svg xmlns="http://www.w3.org/2000/svg" xmlns:h="http://www.w3.org/1999/xhtml" width="80" height="80">\(link)
    <foreignObject width="80" height="80"><h:div>\(link)x</h:div></foreignObject><rect width="9" height="9"/></svg>
    """
}

private func drawing(preconnecting port: Int) -> String {
    let image = Data(svg(preconnecting: port).utf8).base64EncodedString()
    return """
    {"type":"excalidraw","version":2,"appState":{},"elements":[
     {"id":"a","type":"image","fileId":"f","status":"saved","x":0,"y":0,"width":80,"height":80,"scale":[1,1],"seed":1},
     {"id":"b","type":"embeddable","x":0,"y":100,"width":200,"height":100,"link":"http://127.0.0.1:\(port)/","seed":2}],
     "files":{"f":{"id":"f","mimeType":"image/svg+xml","dataURL":"data:image/svg+xml;base64,\(image)","created":1}}}
    """
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aDocumentsLinksConnectToNothing() async throws {
    let written: (Int) -> String = { "<!doctype html><link rel=\"preconnect\" href=\"http://127.0.0.1:\($0)/\"><p>x" }
    let secure: (Int) -> String = { "<!doctype html><link rel=\"preconnect\" href=\"https://localhost:\($0)/\"><p>x" }
    let made: (Int) -> String = {
        "<!doctype html><p>x<script>document.head.append(Object.assign(document.createElement('link'), { rel: 'preconnect', href: 'http://127.0.0.1:\($0)/' }))</script>"
    }
    var documents: [(name: String, shown: (Int) -> WebDocument, plain: (type: String, text: (Int) -> String))] = [
        ("written", { .html(Data(written($0).utf8)) }, ("text/html", written)),
        ("written, https", { .html(Data(secure($0).utf8)) }, ("text/html", secure)),
        ("made by a script", { .html(Data(made($0).utf8)) }, ("text/html", made)),
        ("in an SVG", { .image(Data(svg(preconnecting: $0).utf8), type: "image/svg+xml") }, ("image/svg+xml", svg)),
    ]
    if let builtPages { documents.append(("in a drawing", { .drawing(drawing(preconnecting: $0), pages: builtPages) }, ("image/svg+xml", svg))) }

    for document in documents {
        let closed = try Outside(), open = try Outside()
        defer { closed.stop(); open.stop() }
        let page = DocumentWebPage(document.shown(try await closed.ports().tcp))
        let window = inAWindow(page)
        #expect(await eventually { page.state == .shown }, "\(document.name)")

        let plain = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let plainWindow = inAWindow(plain)
        plain.load(Data(document.plain.text(try await open.ports().tcp).utf8), mimeType: document.plain.type, characterEncodingName: "utf-8",
                   baseURL: URL(string: "http://localhost/")!)
        #expect(await eventually { !open.reached.isEmpty }, "\(document.name): a plain web view connects")
        #expect(closed.reached.isEmpty, "\(document.name): the viewer connected")
        _ = (window, plainWindow)
    }
}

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

    let plain = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
    let plainWindow = inAWindow(plain)
    plain.loadFileURL(page, allowingReadAccessTo: folder)
    let read = await eventually {
        ((try? await plain.evaluateJavaScript("(window.got ?? []).join(', ')")) as? String)?.contains("image") == true
    }
    #expect(read, "a plain web view reads the file beside the page")
    _ = (window, plainWindow)
}

/// Python listens: a socket of the test process joins the group and gets none of the packets (macOS 26). Which
/// interface and IP version macOS asks on depends on the network: on an IPv6-only Wi-Fi, IPv6 alone, and with a VPN on,
/// the default interface is the VPN's.
private final class NameLookups {
    private let own = "ct-own-\(UUID().uuidString.prefix(8).lowercased())"
    private let python = Process()
    private let packets = FileManager.default.temporaryDirectory.appending(path: "tower-lookups-\(UUID().uuidString)")

    init() throws {
        try Data().write(to: packets)
        python.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        python.arguments = ["python3", "-c", """
            import os, select, signal, socket, struct, sys, threading
            signal.alarm(int(sys.argv[1]))
            listening = {}
            for index, name in socket.if_nameindex():
                for family, here, level, join, group in (
                    (socket.AF_INET, "", socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("224.0.0.251") + bytes(4) + struct.pack("i", index)),
                    (socket.AF_INET6, "::", socket.IPPROTO_IPV6, socket.IPV6_JOIN_GROUP, socket.inet_pton(socket.AF_INET6, "ff02::fb") + struct.pack("I", index)),
                ):
                    s = socket.socket(family, socket.SOCK_DGRAM)
                    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
                    s.bind((here, 5353))
                    try: s.setsockopt(level, join, group)
                    except OSError: continue
                    listening[s] = name + (" IPv6" if family == socket.AF_INET6 else " IPv4")
            os.write(1, ("listening on " + ", ".join(listening.values()) + ".").encode())
            def ask():
                try: socket.getaddrinfo(sys.argv[2] + ".local", 80)
                except OSError: pass
            threading.Thread(target=ask, daemon=True).start()
            while True:
                for s in select.select(list(listening), [], [])[0]: os.write(1, s.recv(9000))
            """, "\(testPatienceMinutes * 60)", own]
        python.standardOutput = try FileHandle(forWritingTo: packets)
        try python.run()
    }

    deinit {
        python.terminate()
        try? FileManager.default.removeItem(at: packets)
    }

    func heard(_ name: String) -> Bool { (try? Data(contentsOf: packets))?.range(of: Data(name.utf8)) != nil }

    var whyNotHeard: String {
        if heard(own) { return "a name this Mac asked for itself was heard: the web view asked for none" }
        let joined = String(decoding: (try? Data(contentsOf: packets)) ?? Data(), as: UTF8.self).prefix { $0 != "." }
        return "no .local name is heard on this Mac, not even its own (\(joined)): a firewall, a VPN or the network keeps multicast away. This says nothing of the viewer"
    }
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
    #expect(await eventually { lookups.heard("ct-plain-\(id)-written") && lookups.heard("ct-plain-\(id)-made") },
            "a plain web view looks them up: \(lookups.whyNotHeard)")
    #expect(!lookups.heard("ct-viewer-\(id)"))
    _ = (window, plainWindow)
}
