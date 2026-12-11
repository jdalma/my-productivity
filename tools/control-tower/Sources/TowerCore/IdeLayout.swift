import Foundation

/// The board's IDE area (G4 I5): the folder tree right of the editor. The tree's width and whether it shows are
/// kept for every worktree.
public struct IdeLayout: Codable, Equatable, Sendable {
    public static let storageKey = "ideLayout"
    /// The line between the editor and the tree.
    public static let line = 1.0
    public static let standardTreeWidth = 240.0
    public static let minTreeWidth = 160.0
    public static let maxTreeWidth = 480.0
    public static let minEditorWidth = 200.0
    /// The strip a folded tree leaves at the right edge: wide enough for the button that unfolds it.
    public static let foldedWidth = 28.0

    public var treeWidth = standardTreeWidth
    public var treeShown = true

    public init() {}

    /// The stored text; the standard layout when it is empty or unreadable.
    public init(stored: String) {
        self = (try? JSONDecoder().decode(IdeLayout.self, from: Data(stored.utf8))) ?? IdeLayout()
    }

    public var stored: String { String(decoding: (try? JSONEncoder().encode(self)) ?? Data(), as: UTF8.self) }

    /// The tree's width in an area `total` wide: within its bounds, and giving way to the editor's least width.
    public static func treeWidth(_ width: Double, total: Double) -> Double {
        max(0, min(min(max(width, minTreeWidth), maxTreeWidth), total - minEditorWidth))
    }

    public enum Side: Equatable, Sendable {
        case tree(width: Double)
        case folded
    }

    /// What the right of an area `total` wide shows: the tree (or the search panel in its place, which opens on a
    /// folded tree too), or the folded strip.
    public func side(total: Double, searching: Bool) -> Side {
        treeShown || searching ? .tree(width: Self.treeWidth(treeWidth, total: total)) : .folded
    }
}

/// Which of its terminal and the editor a screen with both shows (a team's, a single session's in tmux): the terminal
/// until a file opens there. Kept while the app runs, not across launches: the editor's files are not either.
public struct IdeScreens: Equatable, Sendable {
    private var editing: Set<String> = []

    public init() {}

    public func showsEditor(_ screen: String) -> Bool { editing.contains(screen) }

    public mutating func show(editor: Bool, on screen: String) {
        if editor { editing.insert(screen) } else { editing.remove(screen) }
    }
}
