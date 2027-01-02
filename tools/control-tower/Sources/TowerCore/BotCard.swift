import Foundation

public struct BotCard: Equatable, Sendable {
    /// What runs now; nil when there is nothing approved, or a file was changed since.
    public var approved: BotContent?
    public var offer: Result<BotContent, BotProblem>

    public init(approved: BotContent?, offer: Result<BotContent, BotProblem>) {
        self.approved = approved
        self.offer = offer
    }

    public var waiting: BotContent? {
        guard case .success(let content) = offer, content != approved else { return nil }
        return content
    }

    public var problem: String? { if case .failure(let problem) = offer { problem.reason } else { nil } }
}

extension BotStore {
    /// Also keeps `draft/error.txt`, where the bot reads what is wrong with its draft.
    public func card(_ id: String) -> BotCard {
        let card = BotCard(approved: approved(id), offer: Result { () throws(BotProblem) in try proposal(id) })
        let file = folder(id) + "/draft/error.txt", said = FileManager.default.contents(atPath: file)
        let says = card.problem.map { Data(($0 + "\n").utf8) }
        if let says, says != said {
            try? says.write(to: URL(fileURLWithPath: file), options: .atomic)
        } else if says == nil, said != nil {
            try? FileManager.default.removeItem(atPath: file)
        }
        return card
    }
}

/// Every line of `new`, and among them the lines of `old` that are gone. With no `old` nothing is marked.
public func changedLines(from old: String?, to new: String) -> [DiffLine] {
    let new = lines(new), old = old.map(lines) ?? new
    var gone = Set<Int>(), added = Set<Int>()
    for change in new.difference(from: old, by: { $0.utf8.elementsEqual($1.utf8) }) {
        switch change {
        case .remove(let i, _, _): gone.insert(i)
        case .insert(let i, _, _): added.insert(i)
        }
    }
    var out: [DiffLine] = [], i = 0, j = 0
    while i < old.count || j < new.count {
        if gone.contains(i) {
            out.append(DiffLine(kind: .removed, old: i + 1, text: spelledOut(old[i])))
            i += 1
        } else if added.contains(j) {
            out.append(DiffLine(kind: .added, new: j + 1, text: spelledOut(new[j])))
            j += 1
        } else {
            out.append(DiffLine(kind: .context, old: i + 1, new: j + 1, text: spelledOut(new[j])))
            i += 1
            j += 1
        }
    }
    return out
}

private func lines(_ text: String) -> [String] {
    // not `split`: "\r\n" is one Character, so it would leave the line whole
    var lines = text.components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    return lines
}

/// Characters that show as nothing, look like a space, or turn the text around, are written as their code: the user
/// approves what is seen.
private func spelledOut(_ line: String) -> String {
    let brailleBlank: Unicode.Scalar = "\u{2800}"
    return line.unicodeScalars.reduce(into: "") { out, c in
        switch c.properties.generalCategory {
        case _ where c.properties.isDefaultIgnorableCodePoint || c == brailleBlank, .spaceSeparator where c != " ",
             .control where c != "\t", .format, .lineSeparator, .paragraphSeparator: out += String(format: "<U+%04X>", c.value)
        default: out.unicodeScalars.append(c)
        }
    }
}

// MARK: the plan in words

extension BotPlan {
    /// A line a field, every field: the user approves the plan by these.
    public var lines: [String] {
        func list(_ folders: [String]) -> String { folders.isEmpty ? "없음" : folders.joined(separator: ", ") }
        return [
            "실행: " + when.map(\.words).joined(separator: ", "),
            "스크립트: " + (scriptTimeout.map { "\($0)초 안에 끝나야 함" } ?? "없음"),
            "보고서를 쓸 때 읽는 폴더: " + list(readFolders),
            "스크립트가 쓰는 폴더: " + list(writeFolders),
            "Docker: " + (docker ? "씀" : "안 씀"),
            "알림: " + (notify ? "보고서가 나오면" : "없음"),
            "보고서 간격: " + (quietMinutes > 0 ? "\(quietMinutes)분 이상" : "제한 없음"),
            // indented, so no line of it reads as another field
            "보고서에 담을 것: " + report.replacingOccurrences(of: "\n", with: "\n    "),
        ]
    }

    public var warnings: [String] {
        (writeFolders.isEmpty ? [] : ["스크립트가 이 폴더의 파일을 바꿀 수 있습니다: " + writeFolders.joined(separator: ", ")])
            + (docker ? ["스크립트가 Docker를 씁니다. 컨테이너를 거쳐 이 Mac의 파일도 바꿀 수 있습니다."] : [])
    }
}

extension BotTrigger {
    fileprivate var words: String {
        switch self {
        case .every(let minutes): "\(minutes)분마다"
        case .at(let days, let hour, let minute): dayWords(days) + String(format: " %02d:%02d", hour, minute)
        }
    }
}

private func dayWords(_ days: Set<BotDay>) -> String {
    let week: [(BotDay, String)] = [(.mon, "월"), (.tue, "화"), (.wed, "수"), (.thu, "목"), (.fri, "금"), (.sat, "토"), (.sun, "일")]
    switch days {
    case Set(BotDay.allCases): return "매일"
    case [.mon, .tue, .wed, .thu, .fri]: return "평일"
    case [.sat, .sun]: return "주말"
    default: return week.filter { days.contains($0.0) }.map(\.1).joined(separator: "·")
    }
}

// MARK: the report list

/// A line of the list: a report, or the runs in a row that came to the same and left nothing to read.
public struct BotRunRow: Equatable, Sendable {
    /// The latest of them.
    public var run: BotRun
    public var count: Int
    public var since: Date
}

/// The newest first. `runs` is oldest first.
public func botRunRows(_ runs: [BotRun]) -> [BotRunRow] {
    runs.reversed().reduce(into: []) { rows, run in
        if let last = rows.last?.run, run.outcome != .report, last.outcome == run.outcome, last.reason == run.reason {
            rows[rows.count - 1].count += 1
            rows[rows.count - 1].since = run.at
        } else {
            rows.append(BotRunRow(run: run, count: 1, since: run.at))
        }
    }
}

public func botReportTitle(_ report: String) -> String? {
    report.split(whereSeparator: \.isNewline).lazy.map { line in
        let line = line.trimmingCharacters(in: .whitespaces)
            // markdown takes the `2026. ` a date begins with for the number of a list, and drops it
            .replacing(#/^([-+*>\s]*\d+)\./#, maxReplacements: 1) { "\($0.1)\\." }
        return (try? AttributedString(markdown: line)).map { String($0.characters) } ?? line
    }.first { !$0.isEmpty }
}
