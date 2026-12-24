import AppKit
import Foundation
import PDFKit
import Testing
import TowerCore
import TowerTestSupport
import WebKit
@testable import TowerApp

private func scratch() throws -> String {
    let made = FileManager.default.temporaryDirectory.appending(path: "tower-viewer-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
    let real = realpath(made, nil)!
    defer { free(real) }
    return String(cString: real)
}

private func pdf(pages: Int, password: String? = nil) -> Data {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: 200, height: 200)
    let info = password.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0] as CFDictionary }
    let c = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, info)!
    for _ in 0..<pages {
        c.beginPDFPage(nil)
        c.endPDFPage()
    }
    c.closePDF()
    return data as Data
}

private func picture(_ type: NSBitmapImageRep.FileType, width: Int) -> Data {
    NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 10, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!.representation(using: type, properties: [:])!
}

private let drawing = """
{"type":"excalidraw","version":2,"elements":[
 {"id":"a","type":"rectangle","x":0,"y":0,"width":400,"height":100,"strokeColor":"#1e1e1e","backgroundColor":"transparent","seed":1},
 {"id":"b","type":"text","x":10,"y":10,"width":120,"height":25,"text":"예시 그림","originalText":"예시 그림","fontSize":20,"fontFamily":5,
  "textAlign":"left","verticalAlign":"top","strokeColor":"#1e1e1e","link":"https://example.com/drawn","seed":2},
 {"id":"c","type":"rectangle","x":5000,"y":0,"width":10,"height":10,"isDeleted":true,"seed":3}],
 "appState":{"viewBackgroundColor":"#ffffff"},"files":{}}
"""

private let builtPages: String? = {
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/TowerCore/Resources/editor").standardizedFileURL.path
    return FileManager.default.fileExists(atPath: folder + "/drawing.html") ? folder : nil
}()

@MainActor private func eventually(_ condition: @MainActor () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(testPatience)
    while Date() < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return false
}

@MainActor private func inAWindow(_ view: NSView, width: Double = 600) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    return window
}

@MainActor private func settled(_ page: DocumentWebPage) async -> WebDocumentState {
    _ = await eventually { page.state != .loading }
    return page.state
}

private func why(_ content: DocumentContent) -> String? {
    if case .unreadable(let why) = content { why } else { nil }
}

@Test func eachKindIsReadForWhatDrawsIt() throws {
    let folder = try scratch()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    func read(_ name: String, _ text: String = "x", pages: String? = "/pages") throws -> DocumentContent {
        try text.write(toFile: "\(folder)/\(name)", atomically: true, encoding: .utf8)
        return readForViewer(DocumentPage(title: name, path: "\(folder)/\(name)", allowedFolder: folder), drawingPages: pages)
    }
    guard case .markdown(let blocks) = try read("a.md", "# Title") else { Issue.record("Markdown"); return }
    #expect(blocks == markdownBlocks("# Title"))
    for name in ["a.txt", "a.csv", "a.json", "a.LOG"] {
        guard case .text("x") = try read(name) else { Issue.record("\(name)"); continue }
    }
    for name in ["a.html", "a.HTM"] {
        guard case .web(.html(Data("x".utf8))) = try read(name) else { Issue.record("\(name)"); continue }
    }
    for (name, type) in [("a.png", "image/png"), ("a.jpg", "image/jpeg"), ("a.jpeg", "image/jpeg"), ("a.gif", "image/gif"),
                         ("a.webp", "image/webp"), ("a.svg", "image/svg+xml"), ("a.excalidraw.svg", "image/svg+xml")] {
        guard case .web(.image(_, type)) = try read(name) else { Issue.record("\(name)"); continue }
    }
    guard case .pdf = try read("a.pdf") else { Issue.record("PDF"); return }
    guard case .web(.drawing("x", pages: "/pages")) = try read("a.excalidraw") else { Issue.record("drawing"); return }
    #expect(why(try read("a.excalidraw", pages: nil))?.contains("editor-web") == true)
    #expect(why(try read("a.zip"))?.contains("그리지 못하는 종류") == true)
    try Data([0xB0, 0xA1]).write(to: URL(fileURLWithPath: "\(folder)/euc.txt"))
    #expect(why(readForViewer(DocumentPage(title: "", path: "\(folder)/euc.txt", allowedFolder: folder)))?.contains("UTF-8") == true)
    #expect(why(readForViewer(DocumentPage(title: "", path: "\(folder)/a.png", allowedFolder: folder + "/other")))?.contains("폴더 밖") == true)
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func theViewerFollowsItsFile() async throws {
    let folder = try scratch(), path = folder + "/a.txt"
    defer { try? FileManager.default.removeItem(atPath: folder) }
    try "first".write(toFile: path, atomically: true, encoding: .utf8)
    let reader = DocumentReader(DocumentPage(title: "a", path: path, allowedFolder: folder))
    let following = Task { await reader.follow() }
    defer { following.cancel() }
    func text() -> String? {
        guard case .view(let view) = reader.shown else { return nil }
        return ((view as? DocumentTextView)?.documentView as? NSTextView)?.string
    }
    #expect(await eventually { text() == "first" })
    #expect(reader.zooming == nil)
    try "second, longer".write(toFile: path, atomically: true, encoding: .utf8)
    #expect(await eventually { text() == "second, longer" })
    try FileManager.default.removeItem(atPath: path)
    #expect(await eventually { if case .failed(let why) = reader.shown { why.contains("파일이 없습니다") } else { false } })
    try "back".write(toFile: path, atomically: true, encoding: .utf8)
    #expect(await eventually { text() == "back" })
}

@MainActor @Test func aPDFKeepsItsPageWhenItChangesAndSaysWhyItDoesNotShow() throws {
    let reader = DocumentReader(DocumentPage(title: "", path: "/a.pdf", allowedFolder: "/"))
    reader.show(.pdf(pdf(pages: 5)))
    guard case .view(let view) = reader.shown, let shown = view as? DocumentPDFView else { Issue.record("not a PDF view"); return }
    let window = inAWindow(shown)
    shown.go(to: shown.document!.page(at: 3)!)
    reader.zooming?.zoom(.larger)
    let scale = shown.scaleFactor
    reader.show(.pdf(pdf(pages: 6)))
    #expect(shown.document?.pageCount == 6)
    #expect(shown.document?.index(for: shown.currentPage!) == 3)
    #expect(shown.scaleFactor == scale)
    reader.zooming?.zoom(.fit)
    #expect(shown.autoScales)
    reader.show(.pdf(Data("%PDF-1.4 cut".utf8)))
    guard case .failed(let broken) = reader.shown else { Issue.record("a broken PDF shows"); return }
    #expect(broken.contains("PDF를 읽지 못했습니다"))
    reader.show(.pdf(pdf(pages: 1, password: "example")))
    guard case .failed(let locked) = reader.shown else { Issue.record("a locked PDF shows"); return }
    #expect(locked.contains("암호"))
    _ = window
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aPictureFitsTheWindowAndZooms() async throws {
    let svg = Data("<svg xmlns='http://www.w3.org/2000/svg' width='1200' height='10'/>".utf8)
    for (data, type) in [(picture(.png, width: 1200), "image/png"), (picture(.jpeg, width: 1200), "image/jpeg"), (picture(.gif, width: 1200), "image/gif"),
                         (svg, "image/svg+xml")] {
        let page = DocumentWebPage(.image(data, type: type))
        let window = inAWindow(page)
        #expect(await settled(page) == .shown, "\(type)")
        #expect(page.pageZoom == 0.5, "\(type)")
        page.zoom(.larger)
        let larger = CGFloat(0.5 * documentZoomStep)
        #expect(page.pageZoom == larger)
        window.setContentSize(NSSize(width: 300, height: 400))
        #expect(page.pageZoom == larger, "a zoom the reader chose stays")
        page.zoom(.fit)
        #expect(page.pageZoom == 0.25)
        window.setContentSize(NSSize(width: 600, height: 400))
        #expect(page.pageZoom == 0.5, "a fitted picture follows the window")
    }
    let small = DocumentWebPage(.image(picture(.png, width: 30), type: "image/png"))
    let window = inAWindow(small)
    #expect(await settled(small) == .shown)
    #expect(small.pageZoom == 1, "a small picture is not blown up")
    let sizeless = DocumentWebPage(.image(Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 1200 600'/>".utf8), type: "image/svg+xml"))
    let another = inAWindow(sizeless)
    #expect(await settled(sizeless) == .shown)
    _ = (window, another)
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aBrokenPictureSaysSoAndShowsOnceItIsWhole() async throws {
    let reader = DocumentReader(DocumentPage(title: "", path: "/a.png", allowedFolder: "/"))
    reader.show(.web(.image(Data("not a picture".utf8), type: "image/png")))
    #expect(await eventually { if case .failed(let why) = reader.shown { why.contains("그림을 읽지 못했습니다") } else { false } })
    reader.show(.web(.image(picture(.png, width: 30), type: "image/png")))
    #expect(await eventually { if case .view(let view) = reader.shown { (view as? DocumentWebPage)?.state == .shown } else { false } })
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aPageShowsAgainWhenItsFileIsBack() async throws {
    let reader = DocumentReader(DocumentPage(title: "", path: "/a.html", allowedFolder: "/"))
    func shows() -> Bool { if case .view(let view) = reader.shown { (view as? DocumentWebPage)?.state == .shown } else { false } }
    reader.show(.web(.html(Data("<p>here</p>".utf8))))
    #expect(await eventually { shows() })
    reader.show(.unreadable("gone"))
    guard case .failed("gone") = reader.shown else { Issue.record("still shown"); return }
    reader.show(.web(.html(Data("<p>here</p>".utf8))))
    #expect(await eventually { shows() })
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aPageReadsInTheEncodingItIsWrittenIn() async throws {
    let korean = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)))
    for data in [Data("<p id=p>한글</p>".utf8), try #require("<meta charset='euc-kr'><p id=p>한글</p>".data(using: korean))] {
        let page = DocumentWebPage(.html(data))
        #expect(await settled(page) == .shown)
        #expect(try await page.evaluateJavaScript("document.getElementById('p').textContent") as? String == "한글")
    }
}

@MainActor @Test(.timeLimit(.minutes(testPatienceMinutes))) func aLinkInAPageStaysInTheViewer() async throws {
    let reader = DocumentReader(DocumentPage(title: "", path: "/a.html", allowedFolder: "/"))
    reader.show(.web(.html(Data("<a id=in href='#part'>in</a><a id=out href='https://example.com/out'>out</a><p id=part>한글</p>".utf8))))
    guard case .view(let view) = reader.shown, let page = view as? DocumentWebPage else { Issue.record("not a page"); return }
    #expect(await settled(page) == .shown)
    #expect(try await page.evaluateJavaScript("document.getElementById('part').textContent") as? String == "한글")
    _ = try await page.evaluateJavaScript("document.getElementById('in').click()")
    #expect(await eventually { page.url?.fragment() == "part" }, "a link to a place in the document works")
    #expect(reader.refusedLink == nil)
    _ = try await page.evaluateJavaScript("document.getElementById('out').click()")
    #expect(await eventually { reader.refusedLink?.absoluteString == "https://example.com/out" })
    #expect(page.url?.scheme == DocumentWebPage.scheme)
}

@MainActor @Test(.enabled(if: builtPages != nil, "editor-web is not built"), .timeLimit(.minutes(testPatienceMinutes)))
func aDrawingIsDrawnWithoutTheNetwork() async throws {
    let page = DocumentWebPage(.drawing(drawing, pages: builtPages!))
    let window = inAWindow(page, width: 224)
    #expect(await settled(page) == .shown)
    #expect(page.pageZoom == 0.5, "400 and a margin of 24 on each side; the deleted one far to the right is no part of it")
    #expect(try await page.evaluateJavaScript("document.querySelector('svg').textContent.includes('예시 그림')") as? Bool == true)
    #expect(try await page.evaluateJavaScript("performance.getEntriesByType('resource').filter(e => !e.name.startsWith('ctdoc:') && !e.name.startsWith('data:') && !e.name.startsWith('blob:')).length") as? Int == 0)
    #expect(try await page.evaluateJavaScript("document.querySelector('.style-fonts')?.textContent.includes('data:font') === true") as? Bool == true, "its fonts came with it")
    page.show(.drawing(drawing.replacingOccurrences(of: "예시 그림", with: "바뀐 그림"), pages: builtPages!))
    #expect(await eventually { (try? await page.evaluateJavaScript("document.querySelector('svg').textContent.includes('바뀐 그림')")) as? Bool == true })
    _ = window
}

@MainActor @Test(.enabled(if: builtPages != nil, "editor-web is not built"), .timeLimit(.minutes(testPatienceMinutes)))
func aFileThatIsNoDrawingSaysWhy() async throws {
    for (text, reason) in [("{", "JSON이 깨졌습니다"), ("[]", "형식이 아닙니다"), (#"{"type":"other","elements":[]}"#, "형식이 아닙니다"),
                           (#"{"type":"excalidraw","elements":[]}"#, "아무것도 그리지 않은")] {
        let page = DocumentWebPage(.drawing(text, pages: builtPages!))
        guard case .failed(let why) = await settled(page) else { Issue.record("\(text) is drawn"); continue }
        #expect(why.contains(reason), "\(text): \(why)")
    }
}
