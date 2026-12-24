import Foundation

/// Where the page of a publish came from.
enum PublishedPage {
    case file(String)
    case text(String)
    /// Replacements in the page as published before.
    case edits([(old: String, new: String)])
    /// The publish sent no page: other files of the artifact, or an artifact whose type draws the page.
    case untouched
}

/// What a tool call that succeeded did to the files and pages a team makes.
enum OutputAction {
    /// `text` only for an HTML file; nil too when a shell command made the file.
    case wrote(path: String, text: String?)
    case edited(path: String, edits: [(old: String, new: String, all: Bool)])
    /// A shell command that names HTML files: absolute paths, and for any other path the file's name alone, since a
    /// variable may stand before it, and the path in each folder the command names or ran in; `*` for a pattern.
    case shellNamed(Set<String>)
    case published(address: String, title: String?, page: PublishedPage)
}

struct OutputEvent {
    /// The tool call's.
    var id: String
    var at: Date
    var action: OutputAction
}

private struct OutputCall {
    var tool: String
    var input: [String: Any]
    var cwd: String
    var at: Date
}

func isHTML(_ path: String) -> Bool { DocumentKind(path: path) == .html }

private let artifactServer = "mcp__claude-artifacts__"
private let publishTools = Set(["publish_files", "publish_version", "edit_version", "create_from_type"].map { artifactServer + $0 })
private let outputTools = publishTools.union(["Write", "Edit", "MultiEdit", "Artifact", "Bash"])

private let blockNeedle = Array(#""tool_use"#.utf8)
private let callRest = Array(#"","#.utf8)
private let resultRest = Array(#"_id":""#.utf8)
private let nameKey = Array(#""name":""#.utf8)
private let documentEndings = [".md", ".htm", ".pdf", ".excalidraw"].map { Array($0.utf8) }

/// Reads one transcript from where it stopped, a call and its result being two records that may come in two readings.
struct OutputScanner {
    private(set) var offset = 0
    private var open: [String: OutputCall] = [:]

    mutating func read(_ path: String, size: Int) -> [OutputEvent] {
        if size < offset { self = OutputScanner() }
        guard size != offset, let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(offset))) != nil, let data = try? handle.readToEnd() else { return [] }
        var events: [OutputEvent] = []
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var pos = 0
            while pos < raw.count, let nl = memchr(base + pos, 0x0A, raw.count - pos) {
                let end = base.distance(to: UnsafeRawPointer(nl))
                if mayMatter(base + pos, end - pos) {
                    let line = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base + pos), count: end - pos, deallocator: .none)
                    if let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { events += add(record) }
                }
                pos = end + 1
            }
            offset += pos
        }
        return events
    }

    /// For speed, before the line is parsed: it holds a call of one of `outputTools`, or the result of one read before.
    /// Claude Code writes compact JSON, a call's `name` right after its `type` and `id`.
    private func mayMatter(_ line: UnsafeRawPointer, _ length: Int) -> Bool {
        func has(_ bytes: [UInt8], at: Int) -> Bool { at + bytes.count <= length && memcmp(line + at, bytes, bytes.count) == 0 }
        func string(from: Int) -> String? {
            guard from < length, let quote = memchr(line + from, 0x22, min(length - from, 200)) else { return nil }
            return String(decoding: UnsafeRawBufferPointer(start: line + from, count: (line + from).distance(to: UnsafeRawPointer(quote))), as: UTF8.self)
        }
        func contains(_ bytes: [UInt8]) -> Bool { memmem(line, length, bytes, bytes.count) != nil }
        var from = 0
        while let found = memmem(line + from, length - from, blockNeedle, blockNeedle.count) {
            let after = line.distance(to: UnsafeRawPointer(found)) + blockNeedle.count
            if has(resultRest, at: after) {
                if let id = string(from: after + resultRest.count), open[id] != nil { return true }
            } else if has(callRest, at: after), let key = memmem(line + after, min(length - after, 200), nameKey, nameKey.count),
                      let name = string(from: line.distance(to: UnsafeRawPointer(key)) + nameKey.count), outputTools.contains(name),
                      name != "Bash" || documentEndings.contains(where: contains) {
                return true
            }
            from = after
        }
        return false
    }

    private mutating func add(_ record: [String: Any]) -> [OutputEvent] {
        guard let at = parseISO(record["timestamp"] as? String).map({ Date(timeIntervalSince1970: $0 / 1000) }),
              let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return [] }
        var events: [OutputEvent] = []
        for b in blocks {
            if b["type"] as? String == "tool_use", let id = b["id"] as? String, let tool = b["name"] as? String, outputTools.contains(tool),
               let input = b["input"] as? [String: Any] {
                open[id] = OutputCall(tool: tool, input: input, cwd: record["cwd"] as? String ?? "/", at: at)
            } else if b["type"] as? String == "tool_result", let id = b["tool_use_id"] as? String, let call = open.removeValue(forKey: id),
                      // a command that ends in an error may have changed files before that
                      call.tool == "Bash" || b["is_error"] as? Bool != true {
                let text = b["content"] as? String
                    ?? (b["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.first ?? ""
                events += actions(call, answer: text, details: record["toolUseResult"] as? [String: Any], end: at)
                    .map { OutputEvent(id: id, at: call.at, action: $0) }
            }
        }
        return events
    }
}

private func actions(_ call: OutputCall, answer: String, details: [String: Any]?, end: Date) -> [OutputAction] {
    let input = call.input
    let path = input["file_path"] as? String
    switch call.tool {
    case "Write":
        guard let path, DocumentKind(path: path) != nil else { return [] }
        return [.wrote(path: path, text: isHTML(path) ? input["content"] as? String : nil)]
    case "Edit", "MultiEdit":
        guard let path, isHTML(path) else { return [] }
        return [.edited(path: path, edits: (input["edits"] as? [[String: Any]] ?? [input]).map {
            (old: $0["old_string"] as? String ?? "", new: $0["new_string"] as? String ?? "", all: $0["replace_all"] as? Bool ?? false)
        })]
    case "Bash":
        return shellActions(input["command"] as? String ?? "", cwd: call.cwd, from: call.at, to: end)
    default:
        return published(call, answer: answer, details: details).map { [$0] } ?? []
    }
}

/// White space, quotes, and what separates words or names a variable in a shell command.
private let pathEnds = Set("\"'`<>|;&()\\*$=:,".utf8)
private func endsPath(_ c: UInt8) -> Bool { c <= 0x20 || pathEnds.contains(c) }

/// The documents a shell command names are its own when the file came to be, or was last changed, while it ran.
// ponytail: a path built from variables, one relative to a `cd` in the command and one only a script knows are not
// seen. Compare the workers' folders before and after each command if those are ever worth it.
private func shellActions(_ command: String, cwd: String, from: Date, to: Date) -> [OutputAction] {
    // split by hand: a regular expression over every command took most of the first reading
    let words = Set(Array(command.utf8).split(whereSeparator: endsPath).map { String(decoding: $0, as: UTF8.self) })
    let named = words.filter { DocumentKind(path: $0) != nil }
    let ran = from.addingTimeInterval(-1)...max(from, to).addingTimeInterval(1)
    var out: [OutputAction] = named.sorted().compactMap { name in
        let whole = (name as NSString).expandingTildeInPath
        let path = whole.hasPrefix("/") ? whole : cwd + "/" + whole
        guard let a = try? FileManager.default.attributesOfItem(atPath: path),
              [a[.creationDate], a[.modificationDate]].contains(where: { ($0 as? Date).map(ran.contains) == true }) else { return nil }
        return .wrote(path: URL(fileURLWithPath: path).standardizedFileURL.path, text: nil)
    }
    var html: Set<String> = []
    let folders = [cwd] + words.map { ($0 as NSString).expandingTildeInPath }.filter { $0.hasPrefix("/") && !isHTML($0) }
    for name in named where isHTML(name) {
        let whole = (name as NSString).expandingTildeInPath
        // `"$D"/a.html` leaves `/a.html`, which is no absolute path
        if whole.hasPrefix("/"), FileManager.default.fileExists(atPath: "/" + whole.split(separator: "/")[0]) {
            html.insert(whole)
        } else {
            html.insert((name as NSString).lastPathComponent)
            // `standardized`, and not `standardizedFileURL`, which drops `/private` from the path of a file that is there
            html.formUnion(folders.map { URL(fileURLWithPath: $0 + "/" + name).standardized.path })
        }
    }
    if command.contains("*.htm") { html.insert("*") }
    if !html.isEmpty { out.append(.shellNamed(html)) }
    return out
}

private func published(_ call: OutputCall, answer: String, details: [String: Any]?) -> OutputAction? {
    let input = call.input
    let result: [String: Any]?
    if call.tool == "Artifact" {
        guard [nil, "publish"].contains(input["action"] as? String) else { return nil }
        result = details
    } else {
        result = (try? JSONSerialization.jsonObject(with: Data(answer.utf8))) as? [String: Any]
    }
    guard let address = (result?["url"] as? String ?? answer).firstMatch(of: #/https://claude\.ai/(?:code/)?artifact/[A-Za-z0-9\-]+/#)
        .map({ String($0.output) }) else { return nil }
    let page: PublishedPage
    switch call.tool {
    case artifactServer + "publish_version":
        page = (input["content"] as? String).map { .text($0) } ?? .untouched
    case artifactServer + "edit_version":
        page = ["index.html", nil].contains(input["path"] as? String)
            ? .edits((input["edits"] as? [[String: Any]] ?? []).map { ($0["old_text"] as? String ?? "", $0["new_text"] as? String ?? "") })
            : .untouched
    case artifactServer + "publish_files":
        let index = (input["files"] as? [[String: Any]])?.first { $0["as"] as? String == "index.html" }
        page = (index?["path"] as? String).map { .file($0) } ?? .untouched
    default:
        let isDrawnByItsType = answer.contains("the Artifact type https://")
        page = isDrawnByItsType ? .untouched : (input["file_path"] as? String).flatMap { isHTML($0) ? .file($0) : nil } ?? .untouched
    }
    return .published(address: address, title: (result?["title"] as? String ?? input["title"] as? String)?.trimmed.nonEmpty, page: page)
}

/// What an artifact's two address forms share: `/code/artifact/<uuid>` and `/artifact/<the uuid in base 58>`.
func artifactKey(_ address: String) -> String {
    let last = (address as NSString).lastPathComponent
    if let id = UUID(uuidString: last) { return id.uuidString.lowercased() }
    let digits = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    var bytes = [UInt8](repeating: 0, count: 16)
    for c in last {
        guard var carry = digits.firstIndex(of: c) else { return last }
        for i in bytes.indices.reversed() {
            carry += Int(bytes[i]) * 58
            bytes[i] = UInt8(carry & 0xFF)
            carry >>= 8
        }
        guard carry == 0 else { return last }
    }
    return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
}
