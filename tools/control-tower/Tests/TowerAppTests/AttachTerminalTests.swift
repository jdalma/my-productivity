import AppKit
import Testing
@testable import TowerApp

@MainActor @Test func theTerminalsChildRunsOutsideTmuxAsXterm() {
    let env = AttachSession.environment(["TMUX": "/x,1,0", "TMUX_PANE": "%1", "TERM": "dumb", "HOME": "/h"])
    #expect(Set(env) == ["TERM=xterm-256color", "HOME=/h", "LANG=ko_KR.UTF-8"])
    #expect(AttachSession.environment(["LANG": "en_US.UTF-8"]).contains("LANG=en_US.UTF-8"))
}

@Test(.enabled(if: NSFont(name: "D2Coding", size: 13) != nil))
func theTerminalDrawsInD2CodingAtTheSizeItIsGiven() {
    let font = terminalFont(ofSize: 17)
    #expect(font.familyName == "D2Coding")
    #expect(font.pointSize == 17)
}

@Test func withoutTheFontTheTerminalDrawsInTheSystemMonospacedFont() {
    #expect(terminalFont(ofSize: 17, named: "No Such Font") == .monospacedSystemFont(ofSize: 17, weight: .regular))
}
