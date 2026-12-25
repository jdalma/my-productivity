import AppKit
import SwiftUI
import Testing
@testable import TowerApp
@testable import TowerCore

private func entry(_ path: String, _ change: FileDiff.Change, _ text: String) -> FileDiff {
    let removed = change == .deleted
    var file = FileDiff(path: path, added: removed ? 0 : 1, removed: removed ? 1 : 0, binary: false,
                        lines: [DiffLine(kind: removed ? .removed : .added, old: removed ? 1 : nil, new: removed ? nil : 1, text: text)])
    file.change = change
    return file
}

/// The changes of `section` in a scroll view that goes where a tree pick asks, as the diff window's.
private struct Page: View {
    let state: ChangesState

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { ChangesView(workspace: "/w", at: "", state: state) }
                .onChange(of: state.scrollTarget) { _, target in
                    if let target { proxy.scrollTo(target, anchor: .top) }
                }
        }
    }
}

@MainActor private func page(_ section: DiffSection) -> (state: ChangesState, window: OffscreenWindow) {
    let diff = WorkspaceDiff(toplevel: "/w", base: .none, committed: nil, uncommitted: section)
    let state = ChangesState(reads: DiffReads(diff: { w, _ in Loaded(workspace: w, result: .diff(diff), candidates: []) }, files: { _, _ in nil }))
    return (state, OffscreenWindow(Page(state: state), height: 500))
}

/// A file that became a link: git lists its path twice, removed and added.
@MainActor @Test func bothEntriesOfOnePathAreShown() async throws {
    let (state, window) = page(DiffSection(files: [entry("a.txt", .deleted, "the file"), entry("a.txt", .added, "the link")], untracked: []))
    defer { window.close() }
    state.toggle(DiffFileKey(part: .uncommitted, path: "a.txt"))
    #expect(try await window.until { window.shows("the file") })
    #expect(window.shows("the link"))
    #expect(window.shows("지운 파일") && window.shows("새 파일"))
}

/// A file git no longer tracks but the folder still has: removed among the files, and listed again after them all.
@MainActor @Test(arguments: [true, false]) func aTreePickGoesToTheFirstEntryOfItsPath(read: Bool) async throws {
    let others = (0..<40).map { entry("m\($0).txt", .modified, "line") }
    var section = DiffSection(files: [entry("a.txt", .deleted, "the file")] + others, untracked: ["a.txt"])
    if read { section.newFiles = [entry("a.txt", .added, "still there")] }
    let (state, window) = page(section)
    defer { window.close() }
    func top(_ text: String) -> CGFloat? {
        window.nodes.first { window.says($0, text) }.flatMap { ($0 as? any NSAccessibilityElementProtocol)?.accessibilityFrame().maxY }
    }
    #expect(try await window.until { window.shows("m39.txt") })
    state.scrollTarget = DiffFileKey(part: .uncommitted, path: "m39.txt")
    #expect(try await window.until { top("m0.txt").map { $0 > window.window.frame.maxY } == true }, "scrolled away from the first files")
    state.pick(.file("a.txt", part: .uncommitted))
    let frame = window.window.frame
    #expect(try await window.until { top("the file").map { (frame.minY...frame.maxY).contains($0) } == true })
}
