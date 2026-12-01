import Foundation

// The board's ids in a text (T69, D#40): a task `T61`, a submission `T61#1`, a decision `D#34` or `T5:1`, a verdict
// `R58a`, a finding `R62 L1` and a goal `G4`, each with a title to show after it and the task or decision it opens.
// An id the window's board does not have is left as it is.

/// A title without the `<team>: ` the window's own title already says (D §2.3); the full title is the tooltip.
public func shownTitle(_ title: String, team: String) -> String {
    let prefix = team + ": "
    return title.hasPrefix(prefix) && title.count > prefix.count ? String(title.dropFirst(prefix.count)) : title
}

public struct BoardIds: Hashable, Sendable {
    /// By id: the task's title, the decision's question, the finding's summary, the goal's title.
    public var titles: [String: String]
    /// By id: the task or decision a press opens; a goal opens nothing.
    public var opens: [String: String]

    public init(titles: [String: String], opens: [String: String]) {
        self.titles = titles
        self.opens = opens
    }

    /// From the board, the findings and verdicts read besides it (a picked task's family), and the goals' ids and
    /// titles. A verdict is known by its findings, its family or the board's recent events: an older one of another
    /// task with no finding is not.
    public init(status: TaskBoardStatus, team: String, findings: [TaskBoardFinding], verdicts: [TaskBoardVerdict],
                goals: [(id: String, title: String)]) {
        var titles: [String: String] = [:], opens: [String: String] = [:]
        for t in status.tasks {
            titles[t.id] = shownTitle(t.title, team: team)
            opens[t.id] = t.id
        }
        for d in status.decisions ?? [] where d.id != "?" {
            titles[d.id] = d.brief.question
            opens[d.id] = d.id
        }
        for f in status.openFindings + findings where opens[f.taskId] != nil {
            titles[f.id] = f.summary
            opens[f.id] = f.taskId
            // a verdict is named by its task
            if let v = f.verdictId { titles[v] = titles[f.taskId]; opens[v] = f.taskId }
        }
        // a verdict without findings is named by its landing's task too (R69 S1)
        let landed = verdicts.map { ($0.id, $0.landingId) }
            + status.recent.compactMap { e in e.action == "verdict" ? e.ref.flatMap { r in e.landing.map { (r, $0) } } : nil }
        for (v, landing) in landed where titles[v] == nil {
            let task = landingTask(landing)
            if let title = titles[task] { titles[v] = title; opens[v] = task }
        }
        for g in goals { titles[g.id] = g.title }
        self.init(titles: titles, opens: opens)
    }

    /// A submission `T61#2` is its task's.
    private func key(_ id: String) -> String { titles[id] == nil && id.contains("#") && !id.hasPrefix("D#") ? landingTask(id) : id }
    public func title(of id: String) -> String? { titles[key(id)] }
    public func open(of id: String) -> String? { opens[key(id)] }
}

public struct BoardIdSpan: Hashable, Sendable {
    /// Offsets in the text's characters.
    public var range: Range<Int>
    public var id: String
}

/// Every id `known` has, in text order. An id stands apart from ASCII letters, digits and a path's marks; a Korean
/// particle may follow it (`T61의`). Where a finding is not known, its verdict still is (`R58a L9` → `R58a`).
public func boardIdSpans(in text: String, known: BoardIds) -> [BoardIdSpan] {
    let pattern = #/(?:R\d+[a-z]? [SLM]\d+|R\d+[a-z]?|T\d+#\d+|T\d+:\d+|T\d+[a-z]?|D#\d+|G\d+)(?![A-Za-z0-9_#:]|\.[A-Za-z0-9])/#
    var spans: [BoardIdSpan] = []
    var i = text.startIndex
    while i < text.endIndex, let m = text[i...].firstMatch(of: pattern) {
        // no lookbehind in Swift's Regex: the character before is checked here
        if m.range.lowerBound > text.startIndex, let before = text[text.index(before: m.range.lowerBound)].unicodeScalars.first,
           before.isASCII, CharacterSet.alphanumerics.contains(before) || "_-.#:/".unicodeScalars.contains(before) {
            i = text.index(after: m.range.lowerBound)
            continue
        }
        var id = String(text[m.range])
        var end = m.range.upperBound
        // a finding the board does not have: its verdict alone
        if known.title(of: id) == nil, let space = id.firstIndex(of: " ") {
            id = String(id[..<space])
            end = text.index(m.range.lowerBound, offsetBy: id.count)
        }
        if known.title(of: id) != nil {
            let a = text.distance(from: text.startIndex, to: m.range.lowerBound)
            spans.append(BoardIdSpan(range: a..<(a + id.count), id: id))
        }
        i = end > m.range.lowerBound ? end : text.index(after: m.range.lowerBound)
    }
    return spans
}

/// What follows an id: its first line, the first 30 characters and `…` past them.
public func boardIdTitle(_ title: String) -> String {
    let line = title.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    return line.count > 30 ? line.prefix(30) + "…" : line
}
