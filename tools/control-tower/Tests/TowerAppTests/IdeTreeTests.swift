import AppKit
import Foundation
import Testing
import TowerCore
@testable import TowerApp

// The IDE's tree opens a file when the user picks it, not as the arrow keys pass; the diff window's tree previews.

/// A screen that shows its editor keeps the keyboard out of the terminal hidden under it.
@Test func aTerminalTakesTheKeyboardOnlyWhereItShows() {
    let worker = Session(handle: "pane:my-team-t:%1", agent: .claude, pid: 1, cwd: "/w", startedAt: nil, status: .wait,
                         myTurn: false, since: nil, permissionPrompt: false, title: "",
                         tmux: TmuxRef(session: "my-team-t", window: "@0", pane: "%1"), transcript: nil, lastUser: "",
                         lastAssistant: "", termProgram: nil)
    let w = Worker(session: worker, workerName: "a", role: "worker", description: "", paneId: "%1",
                   alive: true, spool: 0, inbox: 0, sentPending: 0, oldestPendingAt: nil, stateFile: nil)
    let board = Board(at: "2026-12-10T00:00:00.000Z",
                      teams: [Team(name: "t", sessionName: "my-team-t", startedAt: nil, attached: true, workers: [w])], loose: [])
    let rows = sidebarModel(board: board, history: [], query: "", filter: .claude, historyLimit: 0, home: "/Users/me").liveRows
    let screen = Screen(.team("t"))
    var screens = IdeScreens()
    #expect(terminalTakesKeyboard(screen, board: board, liveRows: rows, screens: screens))
    screens.show(editor: true, on: viewSwitch(for: screen, board: board, liveRows: rows)!.screen)
    #expect(!terminalTakesKeyboard(screen, board: board, liveRows: rows, screens: screens))
}

@Test func theEditorsEmptyPageSaysWhereTheTreeIs() {
    #expect(editorPlaceholder(treeShown: true) == "오른쪽 트리에서 파일을 고르세요")
    #expect(editorPlaceholder(treeShown: false).contains("트리 펴기"))
}

@Test func theTreeSaysItIsReadingTillItsFirstDiff() {
    let d = Loaded(workspace: "/w", result: .notARepo, candidates: [])
    #expect(treeIsLoading(nil, workspace: "/w"))
    #expect(treeIsLoading(Loaded(workspace: "/other", result: .notARepo, candidates: []), workspace: "/w"))
    #expect(!treeIsLoading(d, workspace: "/w"))
}

@Test func aFilesChangeMarkHasWords() {
    #expect(changeMarkLabel(.untracked) == "새 파일, git이 추적하지 않음")
    #expect(changeMarkLabel(.binary) == "바이너리 파일")
    #expect(changeMarkLabel(.lines(added: 3, removed: 1)) == "3줄 추가, 1줄 삭제")
    #expect(changeMarkLabel(.unchanged) == nil)
}

/// A double click is two clicks and a primary action: the same file asked again this soon opens once.
@Test func aFileAskedAgainAtOnceOpensOnce() {
    var g = RepeatGuard(window: 0.5)
    let t = Date(timeIntervalSince1970: 100)
    let asked = [g.allows("a.swift", at: t), g.allows("a.swift", at: t.addingTimeInterval(0.2)),
                 g.allows("b.swift", at: t.addingTimeInterval(0.3)), g.allows("b.swift", at: t.addingTimeInterval(1.0))]
    // the last: a later click opens it again
    #expect(asked == [true, false, true, true])
}

/// A file opened another way (a tab, the search panel) in between: the tree's next click on the first file is no
/// repeat of the earlier one.
@Test func aFileOpenedAnotherWayInBetweenLetsTheTreeOpenTheFirstAgain() {
    var g = RepeatGuard(window: 0.5)
    let t = Date(timeIntervalSince1970: 100)
    let first = g.allows("a.swift", at: t)
    g.note("b.swift", at: t.addingTimeInterval(0.1))
    let again = g.allows("a.swift", at: t.addingTimeInterval(0.2))
    #expect([first, again] == [true, true])
}

/// A terminal asked for the keyboard before it was in its window takes it on arriving, unless the user put the keys
/// in a text field or the editor meanwhile.
@MainActor @Test func aLateTerminalLeavesTheKeyboardInAFieldTheUserChose() {
    let field = NSTextView()
    #expect(arrivingTerminalTakesKeyboard(from: NSResponder?.none, askedFrom: nil))
    #expect(arrivingTerminalTakesKeyboard(from: NSOutlineView(), askedFrom: nil))
    #expect(!arrivingTerminalTakesKeyboard(from: field, askedFrom: nil), "the user went to the field after the request")
    #expect(arrivingTerminalTakesKeyboard(from: field, askedFrom: keyboardOwner(field)),
            "the keys were in the field when the request came: the user asked to leave it")
    // a window's text fields share one field editor: the field it edits for is what had the keys
    let a = FieldStandIn(), b = FieldStandIn()
    (field as NSText).delegate = a
    let asked = keyboardOwner(field)
    (field as NSText).delegate = b
    #expect(!arrivingTerminalTakesKeyboard(from: field, askedFrom: asked), "the user clicked another field meanwhile")
}

/// A text field as its field editor's delegate.
private final class FieldStandIn: NSResponder, NSTextDelegate {}
