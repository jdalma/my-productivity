import AppKit
import PDFKit
import SwiftUI
import TowerCore
import UniformTypeIdentifiers

struct DocumentPage: Equatable {
    var title: String
    var path: String?
    var allowedFolder: String
    var webAddress: URL?
    var mayDifferFromPublished = false

    var id: String { path ?? webAddress?.absoluteString ?? title }
}

enum ZoomStep { case smaller, fit, larger }

let documentZoomStep = 1.25

@MainActor protocol ZoomingDocument: AnyObject {
    func zoom(_ step: ZoomStep)
}

enum DocumentContent: Sendable {
    case markdown([MarkdownBlock])
    case text(String)
    case pdf(Data)
    case web(WebDocument)
    case unreadable(String)
}

func readForViewer(_ page: DocumentPage, drawingPages: String? = editorPageFolder?.path) -> DocumentContent {
    guard let path = page.path else {
        return .unreadable("이 artifact의 원본이 남아 있지 않습니다. 게시한 파일이 지워졌거나, 원본 HTML 없이 만든 artifact입니다. 브라우저에서 열면 게시한 내용이 보입니다.")
    }
    guard let kind = DocumentKind(path: path) else { return .unreadable("뷰어가 그리지 못하는 종류의 파일입니다: \(path)") }
    let limit = kind == .markdown ? 1 << 20 : kind == .text ? 8 << 20 : 64 << 20
    let data: Data
    switch readDocumentData(path, folder: page.allowedFolder, what: "문서", limit: limit) {
    case .unreadable(let why): return .unreadable(why)
    case .read(let read): data = read
    }
    func utf8(_ content: (String) -> DocumentContent) -> DocumentContent {
        String(data: data, encoding: .utf8).map(content) ?? .unreadable("문서 파일을 읽지 못했습니다: UTF-8 글이 아닙니다: \(path)")
    }
    switch kind {
    case .markdown: return utf8 { .markdown(markdownBlocks($0)) }
    case .text: return utf8 { .text($0) }
    case .pdf: return .pdf(data)
    case .html: return .web(.html(data))
    case .image:
        let type = UTType(filenameExtension: (path as NSString).pathExtension)?.preferredMIMEType
        return .web(.image(data, type: type ?? "application/octet-stream"))
    case .excalidraw:
        guard let drawingPages else { return .unreadable("그림을 그리는 페이지가 빌드되지 않았습니다 (editor-web에서 npm run build)") }
        return utf8 { .web(.drawing($0, pages: drawingPages)) }
    }
}

@MainActor @Observable final class DocumentReader {
    enum Shown {
        case loading
        case markdown([MarkdownBlock])
        case view(NSView)
        case failed(String)
    }

    static let lookEvery = Duration.seconds(1)

    let page: DocumentPage
    private(set) var shown = Shown.loading
    private(set) var refusedLink: URL?
    @ObservationIgnored private var web: DocumentWebPage?
    @ObservationIgnored private var pdf: DocumentPDFView?
    @ObservationIgnored private var text: DocumentTextView?

    init(_ page: DocumentPage) { self.page = page }

    var zooming: (any ZoomingDocument)? {
        if case .view(let view) = shown { view as? any ZoomingDocument } else { nil }
    }

    func follow() async {
        var last: FileStamp??
        while !Task.isCancelled {
            let (page, before) = (page, last)
            let (now, content) = await Task.detached { () -> (FileStamp?, DocumentContent?) in
                let now = page.path.flatMap(fileStamp)
                return (now, before == .some(now) ? nil : readForViewer(page))
            }.value
            last = .some(now)
            if let content { show(content) }
            try? await Task.sleep(for: Self.lookEvery)
        }
    }

    func show(_ content: DocumentContent) {
        switch content {
        case .unreadable(let why): shown = .failed(why)
        case .markdown(let blocks): shown = .markdown(blocks)
        case .text(let new):
            let view = text ?? DocumentTextView()
            text = view
            view.show(new)
            shown = .view(view)
        case .pdf(let data):
            guard let new = PDFDocument(data: data) else {
                shown = .failed("PDF를 읽지 못했습니다: 깨졌거나 PDF가 아닌 파일입니다")
                return
            }
            guard !new.isLocked else {
                shown = .failed("암호가 걸린 PDF라 보이지 못합니다")
                return
            }
            let view = pdf ?? DocumentPDFView()
            pdf = view
            view.show(new)
            shown = .view(view)
        case .web(let document):
            if let web {
                web.show(document)
            } else {
                let new = DocumentWebPage(document)
                new.changed = { [weak self, weak new] state in
                    guard let self, let new else { return }
                    switch state {
                    case .loading: break
                    case .shown: shown = .view(new)
                    case .failed(let why): shown = .failed(why)
                    }
                }
                new.linkRefused = { [weak self] in self?.refusedLink = $0 }
                web = new
                shown = .view(new)
            }
        }
    }
}

/// PDFKit alone would open a link of any scheme. An object of its own: a `PDFView` that is its own delegate calls
/// itself without end when its scale changes.
private final class PDFLinks: NSObject, @preconcurrency PDFViewDelegate {
    @MainActor func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
        if ["http", "https"].contains(url.scheme) { openInWebBrowser(url) }
    }
}

final class DocumentPDFView: PDFView, ZoomingDocument {
    private let links = PDFLinks()

    func show(_ new: PDFDocument) {
        delegate = links
        guard let old = document else {
            document = new
            autoScales = true
            return
        }
        let at = currentPage.map { old.index(for: $0) } ?? 0
        let (scale, fitted) = (scaleFactor, autoScales)
        document = new
        if fitted { autoScales = true } else { scaleFactor = scale }
        if let page = new.page(at: min(at, new.pageCount - 1)) { go(to: page) }
    }

    func zoom(_ step: ZoomStep) {
        switch step {
        case .smaller: zoomOut(nil)
        case .larger: zoomIn(nil)
        case .fit: autoScales = true
        }
    }
}

final class DocumentTextView: NSScrollView {
    private let text = NSTextView(usingTextLayoutManager: false)

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        documentView = text
        text.isEditable = false
        text.autoresizingMask = .width
        text.textContainerInset = NSSize(width: 12, height: 12)
        text.font = codeFont(scale: 1)
        text.textColor = .textColor
        text.layoutManager?.allowsNonContiguousLayout = true
        text.setAccessibilityLabel("문서 내용")
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func setScale(_ scale: Double) {
        let font = codeFont(scale: scale)
        if text.font != font { text.font = font }
    }

    func show(_ new: String) {
        let at = contentView.bounds.origin
        text.string = new
        contentView.scroll(to: at)
        reflectScrolledClipView(contentView)
    }
}

private struct ReaderView: NSViewRepresentable {
    let view: NSView
    @Environment(\.boardFontScale) private var scale

    func makeNSView(context: Context) -> NSView { view }

    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? DocumentTextView)?.setScale(scale) }
}

struct DocumentViewer: View {
    let page: DocumentPage
    let storedEditor: String
    let close: () -> Void
    @State private var reader: DocumentReader
    @State private var notice: String?

    init(page: DocumentPage, storedEditor: String, close: @escaping () -> Void) {
        (self.page, self.storedEditor, self.close) = (page, storedEditor, close)
        _reader = State(wrappedValue: DocumentReader(page))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            head.padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .task { await reader.follow() }
    }

    private var head: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(page.title).scaledFont(.title3, weight: .bold).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button("문서 닫기", systemImage: "xmark", action: close).labelStyle(.iconOnly).buttonStyle(.borderless)
                    .help("문서 닫기 (Esc)")
            }
            Text(page.path ?? page.webAddress?.absoluteString ?? "").scaledFont(.callout, design: .monospaced).foregroundStyle(.secondaryText).textSelection(.enabled)
            HStack(spacing: 8) {
                if let path = page.path {
                    Button("Finder에서 보기") { run(.reveal(path)) }
                    Button("다른 앱으로 열기") {
                        notice = openElsewhere(page, stored: storedEditor) { why in Task { @MainActor in notice = why } }
                    }
                }
                if let address = page.webAddress {
                    Button("브라우저에서 열기") { openInWebBrowser(address) }.help(address.absoluteString)
                }
                Spacer(minLength: 8)
                if let zooming = reader.zooming {
                    Button("축소", systemImage: "minus.magnifyingglass") { zooming.zoom(.smaller) }.labelStyle(.iconOnly).help("축소")
                    Button("맞춤") { zooming.zoom(.fit) }.help("창의 너비에 맞춤")
                    Button("확대", systemImage: "plus.magnifyingglass") { zooming.zoom(.larger) }.labelStyle(.iconOnly).help("확대")
                }
            }
            .controlSize(.small)
            if page.mayDifferFromPublished { said("보관한 원본입니다. 게시한 내용과 다를 수 있습니다.") }
            if let notice { said(notice) }
            if let refused = reader.refusedLink { said("뷰어는 문서 안의 링크를 열지 않습니다: \(refused.absoluteString)") }
        }
    }

    private func said(_ text: String) -> some View {
        Text(text).scaledFont(.callout).foregroundStyle(.secondaryText).lineLimit(3).textSelection(.enabled)
    }

    @ViewBuilder
    private var content: some View {
        switch reader.shown {
        case .loading: ProgressView().controlSize(.small).padding(16)
        case .failed(let why): said(why).padding(16)
        case .markdown(let blocks): ScrollView { MarkdownView(blocks: blocks).padding(16) }
        case .view(let view): ReaderView(view: view).id(ObjectIdentifier(view)).accessibilityLabel(page.title)
        }
    }
}
