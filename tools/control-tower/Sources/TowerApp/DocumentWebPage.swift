import AppKit
import Network
import TowerCore
import WebKit

enum WebDocument: Sendable {
    case html(Data)
    case image(Data, type: String)
    case drawing(String, pages: String)

    var start: URL {
        switch self {
        case .html, .image: URL(string: "\(DocumentWebPage.scheme)://document/")!
        case .drawing: URL(string: "\(DocumentWebPage.scheme)://document/drawing.html")!
        }
    }

    func answer(_ path: String) -> PageAnswer? {
        switch (self, path) {
        case (.html(let data), "/"):
            // the header beats the document's own <meta charset>, which only one that is not UTF-8 needs
            PageAnswer(data: data, type: String(data: data, encoding: .utf8) == nil ? "text/html" : "text/html; charset=utf-8", policy: """
                default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; style-src 'unsafe-inline'; img-src data: blob:; \
                font-src data:; media-src data: blob:; form-action 'none'; base-uri 'none'
                """)
        case (.image, "/"):
            // an <img> of an SVG runs no script and loads nothing
            PageAnswer(data: Data("<!doctype html><style>body { margin: 0; background: #fff } img { display: block }</style><img src=\"/image\">".utf8),
                       type: "text/html; charset=utf-8", policy: "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'")
        case (.image(let data, let type), "/image"):
            PageAnswer(data: data, type: type)
        case (.drawing(_, let pages), _):
            builtPageAnswer(pages, path).map {
                PageAnswer(data: $0.data, type: $0.type, policy: """
                    default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'unsafe-inline'; img-src data: blob:; \
                    font-src data:; connect-src data:; worker-src 'self' blob:
                    """)
            }
        default: nil
        }
    }
}

enum WebDocumentState: Equatable {
    case loading
    case shown
    case failed(String)
}

/// An HTML document's script runs, since a mock or a chart is often drawn by one, and it may be anyone's.
/// What a Content-Security-Policy does not cover is taken away: WebRTC by Lockdown Mode, early lookups and connections
/// by `stopResourceHints`, anything left by a proxy that leads nowhere. macOS takes no proxy to this Mac itself
/// (127.0.0.1, ::1, localhost).
@MainActor final class DocumentWebPage: WKWebView, WKNavigationDelegate, ZoomingDocument {
    nonisolated static let scheme = "ctdoc"

    private let pages: PageScheme
    private var document: WebDocument
    private var naturalWidth: Double?
    private var fitted = true
    private var loaded = false
    private(set) var state = WebDocumentState.loading { didSet { if state != oldValue { changed?(state) } } }
    var changed: ((WebDocumentState) -> Void)?
    var linkRefused: ((URL) -> Void)?

    init(_ document: WebDocument) {
        self.document = document
        pages = PageScheme(answer: document.answer)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.websiteDataStore.proxyConfigurations = [Self.nowhere]
        if case .html = document {
            config.defaultWebpagePreferences.isLockdownModeEnabled = true
            // a script could spell what it knows in the names it looks up: without the switches, no script
            config.defaultWebpagePreferences.allowsContentJavaScript = stopResourceHints(config.preferences)
        }
        config.setURLSchemeHandler(pages, forURLScheme: Self.scheme)
        super.init(frame: .zero, configuration: config)
        navigationDelegate = self
        allowsMagnification = true
        load(URLRequest(url: document.start))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ new: WebDocument) {
        document = new
        pages.answer = new.answer
        state = .loading
        if case .drawing = new, loaded { measure() } else { reload() }
    }

    private static var nowhere: ProxyConfiguration {
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: 9))
        proxy.allowFailover = false
        return proxy
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        let isTheDocument = url.scheme == Self.scheme && url.path == document.start.path
        if isTheDocument, action.targetFrame?.isMainFrame == true, !action.shouldPerformDownload { return .allow }
        if ["http", "https"].contains(url.scheme) { linkRefused?(url) }
        return .cancel
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        measure()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loaded = false
        state = .failed("문서를 그리던 프로세스가 끝났습니다. 문서를 닫고 다시 여세요")
    }

    private func fail(_ error: Error) {
        let thrown = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
        state = .failed("문서를 보이지 못했습니다: \(thrown ?? error.localizedDescription)")
    }

    private func measure() {
        // WebKit may call the navigation finished before the page's module script ran
        let ready = "if (document.readyState !== 'complete') await new Promise(done => addEventListener('load', done)); "
        let script: String, arguments: [String: Any]
        switch document {
        case .html:
            state = .shown
            return
        case .image: (script, arguments) = ("return { width: document.images[0].naturalWidth }", [:])
        case .drawing(let text, _): (script, arguments) = ("return await window.ctDrawing.show(text)", ["text": text])
        }
        Task {
            do {
                let answer = try await callAsyncJavaScript(ready + script, arguments: arguments, contentWorld: .page) as? [String: Any]
                guard let width = answer?["width"] as? Double, width > 0 else {
                    state = .failed(answer?["error"] as? String ?? "그림을 읽지 못했습니다: 깨졌거나 확장자와 다른 종류의 파일입니다")
                    return
                }
                naturalWidth = width
                if fitted { zoom(.fit) }
                state = .shown
            } catch {
                fail(error)
            }
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if fitted { zoom(.fit) }
    }

    func zoom(_ step: ZoomStep) {
        fitted = step == .fit
        switch step {
        case .smaller: pageZoom /= documentZoomStep
        case .larger: pageZoom *= documentZoomStep
        case .fit:
            magnification = 1
            pageZoom = if let naturalWidth, bounds.width > 0 { min(1, bounds.width / naturalWidth) } else { 1 }
        }
    }
}

/// No policy covers `<link rel="dns-prefetch">` and `<link rel="preconnect">`, and they have no public switch.
/// False when this macOS lacks the switch of either.
func stopResourceHints(_ preferences: WKPreferences) -> Bool {
    let features = NSSelectorFromString("_features"), set = NSSelectorFromString("_setEnabled:forFeature:")
    guard WKPreferences.responds(to: features), preferences.responds(to: set),
          let all = WKPreferences.perform(features)?.takeUnretainedValue() as? [NSObject] else { return false }
    typealias SetEnabled = @convention(c) (WKPreferences, Selector, Bool, NSObject) -> Void
    let setEnabled = unsafeBitCast(preferences.method(for: set), to: SetEnabled.self)
    let keys = ["LinkDNSPrefetchEnabled", "LinkPreconnect"]
    let hints = all.filter { $0.responds(to: NSSelectorFromString("key")) && keys.contains($0.value(forKey: "key") as? String ?? "") }
    for hint in hints { setEnabled(preferences, set, false, hint) }
    return hints.count == keys.count
}
