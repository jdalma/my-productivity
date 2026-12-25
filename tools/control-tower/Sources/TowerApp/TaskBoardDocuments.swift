import AppKit
import SwiftUI
import TowerCore
import UniformTypeIdentifiers

enum DocumentAction: Equatable {
    case showPage(DocumentPage)
    case openURL(URL)
    case openFile(String)
    case none
}

let documentsFilterAtStart = ProcessInfo.processInfo.environment["TOWER_DOCS_FILTER"] ?? ""

/// What a click on the line does, judged again at the click.
func actionOnOpen(_ row: DocumentRow, folder: String) -> DocumentAction {
    if let artifact = row.facts?.artifact {
        let path = artifact.source.map { realPath($0.path) ?? $0.path }
        let web: URL? = if case .web(let url) = documentTarget(artifact.address, folder: folder) { url } else { nil }
        return .showPage(DocumentPage(title: row.line.title, path: path, allowedFolder: path.map { folderToStayIn($0, documents: folder) } ?? "",
                                      webAddress: web, mayDifferFromPublished: artifact.source?.matchesPublished == false))
    }
    let allowed: String, target: DocumentTarget
    if !row.isPicked, case .file(let listed) = row.target {
        allowed = folderToStayIn(listed, documents: folder)
        target = documentTarget(path: listed, folder: allowed)
    } else {
        allowed = folder
        target = documentTarget(row.line.link, folder: folder)
    }
    switch target {
    case .web(let url): return .openURL(url)
    case .file(let path):
        if DocumentKind(path: path) != nil { return .showPage(DocumentPage(title: row.line.title, path: path, allowedFolder: allowed)) }
        return row.isPicked ? .openFile(path) : .none
    case .missing, .blocked: return .none
    }
}

/// The one kind of file the documents hand to the macOS default app that `defaultAppRefusal` keeps from it (D#12):
/// a team's mock is an `.html` file, and its default app is usually a browser. By the name's ending alone, so nothing
/// that merely is HTML to the system (a web archive, XHTML) comes with it; `openRefusal` still applies.
func opensInBrowser(_ path: String) -> Bool { ["html", "htm"].contains((path as NSString).pathExtension.lowercased()) }

enum DocumentFileOpen: Equatable {
    case refused(String)
    case needsEditor(notInstalled: String?)
    case app(String)
    case defaultApp
    case window
}

func documentFileOpen(_ row: DocumentRow, stored: String, appURL: (String) -> URL? = { installedApp($0) }) -> DocumentFileOpen? {
    guard case .file(let path) = row.target else { return nil }
    if DocumentKind(path: path) != nil { return .window }
    var keptFromDefaultApp = false
    let plan = fileOpenPlan(path, stored: stored, defaultCheck: {
        let why = defaultAppRefusal($0)
        keptFromDefaultApp = why != nil
        return why
    }, appURL: appURL)
    switch plan {
    case .refused where keptFromDefaultApp: return .needsEditor(notInstalled: ["", systemDefaultEditor].contains(stored) ? nil : stored)
    case .refused(let why): return .refused(why)
    case .open(let app, _): return app.map { .app($0.deletingPathExtension().lastPathComponent) } ?? .defaultApp
    }
}

// MARK: Excalidraw drawings (T218, D#17)

/// A drawing by its ending, as `DocumentKind` names it.
func isDrawing(_ path: String) -> Bool { DocumentKind(path: path) == .excalidraw }

/// The app macOS has for `file`, nil when none.
func defaultApp(_ file: URL) -> URL? { NSWorkspace.shared.urlForApplication(toOpen: file) }

enum DrawingOpen: Equatable {
    case app(URL)
    /// No app opens it here (most Macs): Finder shows it.
    case reveal
    case refused(String)
}

/// What a drawing opens in, whatever editor the settings name and whichever list it is on: the app macOS gives it,
/// else Finder with the file selected. It goes through the board's open rules but for the type's own check, as
/// macOS knows no document type for `.excalidraw`.
func drawingOpen(_ path: String, app: (URL) -> URL? = defaultApp) -> DrawingOpen {
    if let why = openRefusal(path, documentType: false) { return .refused(why) }
    return app(URL(fileURLWithPath: path).resolvingSymlinksInPath()).map { .app($0) } ?? .reveal
}

private func openDrawing(_ path: String, dryRun: String?, app: (URL) -> URL?, failed: @escaping @Sendable (String) -> Void) -> String? {
    let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
    switch drawingOpen(path, app: app) {
    case .refused(let why): return why
    case .app(let a):
        if let dryRun { recordDryRun("open-file \(a.path) \(file.path)", to: dryRun); return nil }
        workspaceOpen(file, a) { e in if let e { failed("열지 못했습니다: \(e.localizedDescription)") } }
    case .reveal:
        if let dryRun { recordDryRun("reveal \(file.path)", to: dryRun); return nil }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
    return nil
}

func fileKindName(_ path: String) -> String {
    let ending = URL(fileURLWithPath: path).resolvingSymlinksInPath().pathExtension
    if ending.isEmpty { return "확장자 없는 파일" }
    return UTType(filenameExtension: ending)?.localizedDescription ?? ".\(ending) 파일"
}

func shownReason(_ refusal: String, path: String) -> String {
    var s = refusal
    if s.hasSuffix(": \(path)") { s.removeLast(path.count + 2) }
    if s.hasPrefix("열지 않았습니다: ") { s.removeFirst("열지 않았습니다: ".count) }
    let type = UTType(filenameExtension: URL(fileURLWithPath: path).resolvingSymlinksInPath().pathExtension) ?? .data
    return s.replacingOccurrences(of: "열지 않았습니다", with: "열지 않습니다")
        .replacingOccurrences(of: "(\(type.identifier))", with: "(\(fileKindName(path)))")
}

/// Hands an `.html` file of the documents to the macOS default app, usually a browser, whatever editor the settings name.
private func openInBrowser(_ path: String, dryRun: String?, failed: @escaping @Sendable (String) -> Void) -> String? {
    if let why = openRefusal(path) { return why }
    if let dryRun {
        recordDryRun("open-file macOS-default \(path)", to: dryRun)
    } else {
        workspaceOpen(URL(fileURLWithPath: path), nil) { e in if let e { failed("열지 못했습니다: \(e.localizedDescription)") } }
    }
    return nil
}

func fileOpensByRow(_ rows: [DocumentRow], stored: String) -> [Int: DocumentFileOpen] {
    Dictionary(rows.compactMap { r in documentFileOpen(r, stored: stored).map { (r.id, $0) } }, uniquingKeysWith: { a, _ in a })
}

/// Opens a line. The line to show the user, nil when it went as asked. Under `TOWER_DRY_RUN` what would leave the app
/// is a line in the log instead.
@MainActor func openDocument(_ row: DocumentRow, folder: String, stored: String, dryRun: String? = towerDryRun,
                             appURL: (String) -> URL? = { installedApp($0) },
                             failed: @escaping @Sendable (String) -> Void = { _ in }, show: (DocumentPage) -> Void) -> String? {
    switch actionOnOpen(row, folder: folder) {
    case .showPage(let page): show(page)
    case .openURL(let url): openInWebBrowser(url, dryRun: dryRun)
    case .openFile(let path): return openFile(path, stored: stored, dryRun: dryRun, appURL: appURL, failed: failed)
    case .none: break
    }
    return nil
}

func openInWebBrowser(_ url: URL, dryRun: String? = towerDryRun) {
    if let dryRun { recordDryRun("open-url \(url.absoluteString)", to: dryRun) } else { NSWorkspace.shared.open(url) }
}

/// Judged again at the press, as a click on a line is: the file may have become a link out of the folder since the
/// viewer opened it. The line to show the user, nil when it went as asked.
func openElsewhere(_ page: DocumentPage, stored: String, dryRun: String? = towerDryRun, appURL: (String) -> URL? = { installedApp($0) },
                   drawingApp: (URL) -> URL? = defaultApp, failed: @escaping @Sendable (String) -> Void) -> String? {
    guard let shown = page.path else { return nil }
    let path: String
    switch documentTarget(path: shown, folder: page.allowedFolder) {
    case .file(let real): path = real
    case .blocked(let why): return "열지 않았습니다: \(why.reason): \(shown)"
    case .missing, .web: return "파일이 없습니다: \(shown)"
    }
    if isDrawing(path) { return openDrawing(path, dryRun: dryRun, app: drawingApp, failed: failed) }
    return opensInBrowser(path) ? openInBrowser(path, dryRun: dryRun, failed: failed)
        : openFile(path, stored: stored, dryRun: dryRun, appURL: appURL, failed: failed)
}

enum DocumentMenuItem: Hashable {
    case copyPath(String)
    case reveal(String)
    case copyLink(String)

    var title: String {
        switch self {
        case .copyPath: "경로 복사"
        case .reveal: "Finder에서 보기"
        case .copyLink: "링크 복사"
        }
    }
}

func documentMenuItems(_ row: DocumentRow) -> [DocumentMenuItem] {
    let page: [DocumentMenuItem] = if case .file = row.target, let artifact = row.facts?.artifact { [.copyLink(artifact.address)] } else { [] }
    return fileMenuItems(row) + page
}

private func fileMenuItems(_ row: DocumentRow) -> [DocumentMenuItem] {
    switch row.target {
    case .web(let url): [.copyLink(url.absoluteString)]
    case .file(let path): [.copyPath(path), .reveal(path)]
    case .missing(let path): [.copyPath(path)]
    case .blocked(.scheme): row.line.link.map { [.copyLink($0)] } ?? []
    case .blocked: row.line.link.map { [.copyPath($0)] } ?? []
    }
}

@MainActor func run(_ item: DocumentMenuItem, dryRun: String? = towerDryRun) {
    switch item {
    case .copyPath(let text), .copyLink(let text): copy(text)
    case .reveal(let path):
        if let dryRun { recordDryRun("reveal \(path)", to: dryRun) } else { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    }
}

struct DocumentRowStyle: Equatable {
    enum Kind: String {
        case document = "문서"
        case link = "링크"
    }

    var symbol: String
    var kind: Kind
    var state: String?
    var reason: String?
    var help: String

    var stateText: String? { state.map { s in reason.map { "\(s): \($0)" } ?? s } }

    static func of(_ row: DocumentRow, fileOpen: DocumentFileOpen? = nil) -> DocumentRowStyle {
        if let artifact = row.facts?.artifact {
            return DocumentRowStyle(symbol: "globe", kind: .document, help: "창 안에서 열기: \(artifact.address)")
        }
        switch row.target {
        case .web(let url): return DocumentRowStyle(symbol: "link", kind: .link, help: "브라우저에서 열기: \(url.absoluteString)")
        case .file(let path):
            switch fileOpen ?? .window {
            case .window: return DocumentRowStyle(symbol: DocumentKind(path: path)?.symbol ?? "doc", kind: .document, help: "창 안에서 열기: \(path)")
            case .refused(let why):
                let reason = shownReason(why, path: path)
                return DocumentRowStyle(symbol: "nosign", kind: .document, state: "열 수 없음", reason: reason, help: "\(reason): \(path)")
            case .needsEditor(let notInstalled):
                let rule = "macOS 기본 앱은 마크다운, 일반 텍스트, PDF, 이미지만 엽니다(\(fileKindName(path)))"
                let help = notInstalled.map { "고른 에디터를 찾지 못했습니다(\($0)). \(rule). 설정에서 에디터를 다시 고르면 열 수 있습니다" }
                    ?? "\(rule). 설정에서 에디터를 고르면 열 수 있습니다"
                return DocumentRowStyle(symbol: "nosign", kind: .document, state: "열 수 없음",
                                        reason: notInstalled == nil ? "에디터를 골라야 엽니다" : "고른 에디터를 찾지 못했습니다", help: "\(help): \(path)")
            case .app(let name):
                return DocumentRowStyle(symbol: "doc", kind: .document, help: "\(name) 앱으로 열기: \(path)")
            case .defaultApp:
                return DocumentRowStyle(symbol: "doc", kind: .document, help: "macOS 기본 앱으로 열기: \(path)")
            }
        case .missing(let path):
            return DocumentRowStyle(symbol: "doc.badge.ellipsis", kind: .document, state: "파일 없음", help: "파일이 없습니다: \(path)")
        case .blocked(let why):
            return DocumentRowStyle(symbol: "nosign", kind: why == .scheme ? .link : .document, state: "열 수 없음", reason: why.reason,
                                    help: why.reason + (row.line.link.map { ": \($0)" } ?? ""))
        }
    }
}
