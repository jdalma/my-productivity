import SwiftUI
import TowerCore

// The board's ids in a task board text (T69): the title after each in a faint color, and the id a link that opens
// its task or decision in the window. Where no board is given (another window), the text is as before.

extension EnvironmentValues {
    /// The window's board, for the ids its texts name; nil outside the task board window's detail.
    @Entry var boardIds: BoardIds?
}

let boardIdScheme = "ctid"

/// The task or decision id a `ctid://open?id=…` link opens.
func boardIdOpened(_ url: URL) -> String? {
    guard url.scheme == boardIdScheme else { return nil }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
}

/// `s` as inline Markdown with the board's ids titled.
func boardMarkdown(_ s: String, _ ids: BoardIds?) -> AttributedString { titledIds(inlineMarkdown(s), ids) }

/// Each id `ids` has, outside a code span and a link already there: a link when it opens something, and its title
/// after it. Read from the end, so the offsets ahead stay where they were.
func titledIds(_ text: AttributedString, _ ids: BoardIds?) -> AttributedString {
    guard let ids else { return text }
    var text = text
    for span in boardIdSpans(in: String(text.characters), known: ids).reversed() {
        let chars = text.characters
        let range = chars.index(chars.startIndex, offsetBy: span.range.lowerBound)..<chars.index(chars.startIndex, offsetBy: span.range.upperBound)
        guard !text[range].runs.contains(where: { $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true }),
              let title = ids.title(of: span.id).map(boardIdTitle), !title.isEmpty else { continue }
        if let open = ids.open(of: span.id) {
            var c = URLComponents()
            c.scheme = boardIdScheme
            c.host = "open"
            c.queryItems = [URLQueryItem(name: "id", value: open)]
            text[range].link = c.url
        }
        var after = AttributedString(" " + title)
        after.foregroundColor = TaskColor.secondaryText
        text.insert(after, at: range.upperBound)
    }
    return text
}
