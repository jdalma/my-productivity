import Foundation
import Testing
import TowerCore
@testable import TowerApp

// The IDE's tree opens a file when the user picks it, not as the arrow keys pass; the diff window's tree previews.

@Test func theIdeTreeOpensOnAClickNotOnAnArrowKey() {
    #expect(treeOpensOnSelect(previews: true, byMouse: false), "the diff window shows each file the arrows reach")
    #expect(!treeOpensOnSelect(previews: false, byMouse: false))
    #expect(treeOpensOnSelect(previews: false, byMouse: true))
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
