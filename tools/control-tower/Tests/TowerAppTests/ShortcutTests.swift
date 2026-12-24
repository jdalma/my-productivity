import Foundation
import SwiftUI
import Testing
@testable import TowerApp

// The shortcut list (T138): one table that the menus take their keys from and the list shows.

@Test func aShortcutReadsAsTheMenuShowsIt() {
    #expect(Shortcut.terminal.label == "⇧⌘T")
    #expect(Shortcut.editor.label == "⇧⌘E")
    #expect(Shortcut.openTaskBoard.label == "⇧⌘B")
    #expect(Shortcut.terminalSettings.label == "⌥⌘,")
    #expect(Shortcut.lines.label == "⌘1–9")
    #expect(Shortcut.lines.keys.map(shortcutLabel) == (1...9).map { "⌘\($0)" })
    // the task board window's view gave ⌘1 and ⌘2 to the sidebar's lines
    #expect(Shortcut.panels.label == "⌥⌘1")
    #expect(Shortcut.order.label == "⌥⌘2")
    #expect(Shortcut.documents.label == "⌥⌘3")
    #expect(Shortcut.escape.label == "⎋")
    #expect(Shortcut.groupUp.label == "⌥⌘↑")
    #expect(Shortcut.shortcutList.label == "⌥⌘/", "⌘/ is the editor's comment toggle, and the page gets it first")
}

@Test func noTwoKeysOfTheAppAreTheSame() {
    let keys = Shortcut.allCases.flatMap(\.keys).map(shortcutLabel)
    #expect(Set(keys).count == keys.count, "\(Dictionary(grouping: keys) { $0 }.filter { $0.value.count > 1 }.keys)")
}

@Test func everySectionOfTheListHasItsKeys() {
    for section in ShortcutSection.allCases {
        #expect(!Shortcut.listed(in: section).isEmpty, "\(section)")
    }
    #expect(Shortcut.listed(in: .terminal).contains(.terminal))
    #expect(Shortcut.listed(in: .editor).contains(.editor))
    #expect(Set(Shortcut.outsideMenus.map(\.key)).isSuperset(of: ["F1–F12", "클릭", "⌘클릭", "⇧⌘P", "⌘S"]))
}

/// The list cannot drift from the menus: every key the app's views give is one of the table's.
@Test func everyKeyInTheAppComesFromTheTable() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../Sources/TowerApp")
    let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "swift" }
    #expect(!files.isEmpty)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        for part in text.components(separatedBy: ".keyboardShortcut(").dropFirst() {
            let ok = ["Shortcut.", ".defaultAction", ".cancelAction"].contains { part.hasPrefix($0) }
            #expect(ok, "\(file.lastPathComponent): .keyboardShortcut(\(part.prefix(40))")
        }
    }
}
