import AppKit
import SwiftTerm
import SwiftUI
import TowerCore

/// What the AppKit side tells SwiftUI: why the terminal is not shown, and whether it has the keyboard.
@MainActor @Observable
final class AttachLink {
    var gone: String?
    /// The terminal has the keyboard: what the user types goes to tmux.
    var typing = false
}

/// A tmux window in the detail, filling the height under its head: a tmux client of the app's own, in a session
/// grouped with the one the user's terminal has (`attachCommand`), so the user's window and active pane stay.
/// What the user types while the terminal has the keyboard goes to tmux. The caller shows `link.gone`'s reason
/// and whatever it has instead.
struct AttachTerminal: View {
    let target: AttachTarget
    let link: AttachLink
    @Environment(\.boardFontScale) private var scale
    @AppStorage(terminalFontKey) private var fontName = terminalFontStandard

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("터미널").scaledFont(.headline, weight: .semibold)
                // the tint is the border's: as text it reads under 4.5:1 on the window background
                Text(link.typing ? "입력 중 · 나가기 ⌘K" : "클릭해서 입력")
                    .scaledFont(.caption1, weight: link.typing ? .semibold : .regular)
                    .foregroundStyle(link.typing ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondaryText))
            }
            .help("클릭하면 키가 이 터미널로 갑니다. Esc도 터미널로 갑니다. 나가려면 ⌘K를 누르거나 사이드바를 클릭합니다. 글자는 보드 글자 크기(⌘+/-)입니다.")
            if let gone = link.gone {
                HStack(spacing: 8) {
                    Text(gone).foregroundStyle(.secondaryText)
                    Button("다시 붙기") { link.gone = nil }
                }
                .padding(.vertical, 8)
            } else {
                AttachRepresentable(target: target, font: terminalFont(ofSize: NSFont.preferredFont(forTextStyle: .body).pointSize * scale, named: fontName), link: link)
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(link.typing ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator),
                                          lineWidth: link.typing ? 2 : 1)
                    }
            }
        }
    }
}

let terminalFontKey = "terminalFont"
/// The font the user set in Ghostty, so the two terminals look alike.
let terminalFontStandard = "D2Coding"

/// The font the user picked; one this Mac does not have gives the system's monospaced font.
func terminalFont(ofSize size: CGFloat, named name: String = terminalFontStandard) -> NSFont {
    NSFont(name: name, size: size) ?? .monospacedSystemFont(ofSize: size, weight: .regular)
}

/// ANSI colors 0-15 for each appearance. SwiftTerm's own, Terminal.app's, reads under 4.5:1 on black (blue 2.76:1),
/// and the dark one's light colors would not read on the light background.
enum TerminalPalette {
    static func hex(dark: Bool) -> [UInt32] {
        dark
            ? [0x000000, 0xF0524F, 0x5FD35F, 0xE5C07B, 0x6CA0FF, 0xD77EF0, 0x56C8D8, 0xDCDCDC,
               0x9A9A9A, 0xFF6E6B, 0x7CE07C, 0xF0D58C, 0x8AB4FF, 0xE59CFF, 0x7DE3EE, 0xFFFFFF]
            : [0x24292F, 0xC4232E, 0x116329, 0x6F4A00, 0x0757B8, 0x7A3FCF, 0x1B6E75, 0x57606A,
               0x636C76, 0xA40E26, 0x1A7F37, 0x633C01, 0x0550AE, 0x8A3FD0, 0x136670, 0x4D5560]
    }

    static func colors(dark: Bool) -> [SwiftTerm.Color] {
        hex(dark: dark).map {
            SwiftTerm.Color(red8: UInt16($0 >> 16 & 0xFF), green8: UInt16($0 >> 8 & 0xFF), blue8: UInt16($0 & 0xFF))
        }
    }
}

private struct AttachRepresentable: NSViewRepresentable {
    let target: AttachTarget
    let font: NSFont
    let link: AttachLink

    func makeCoordinator() -> AttachSession { AttachSession(link: link) }

    func makeNSView(context: Context) -> AttachTerminalView {
        let view = AttachTerminalView(frame: .zero)
        view.font = font
        view.installPalette()
        view.link = link
        context.coordinator.start(in: view, target)
        return view
    }

    func updateNSView(_ view: AttachTerminalView, context: Context) {
        if view.font != font { view.font = font }
        context.coordinator.update(in: view, target)
    }

    static func dismantleNSView(_ view: AttachTerminalView, coordinator: AttachSession) { coordinator.stop(view) }
}

/// The tmux client's life behind one terminal view: it attaches, follows what the row asks for (another window or
/// pane of the same group, whether others are attached), and ends with the view.
@MainActor
final class AttachSession: NSObject, LocalProcessTerminalViewDelegate {
    private let link: AttachLink
    private var target: AttachTarget?
    private var running = false

    init(link: AttachLink) { self.link = link }

    /// The child's own environment: tmux refuses to start inside another tmux (`TMUX`), and the terminal says what
    /// it is. LANG falls back to a UTF-8 locale, which a GUI app launched by launchd lacks.
    static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String] {
        var env = base
        env["TMUX"] = nil
        env["TMUX_PANE"] = nil
        env["TERM"] = "xterm-256color"
        env["LANG"] = env["LANG"] ?? "ko_KR.UTF-8"
        return env.map { "\($0.key)=\($0.value)" }
    }

    func start(in view: AttachTerminalView, _ target: AttachTarget) {
        self.target = target
        let argv = attachCommand(target)
        if let dryRun = attachDryRun() {
            recordDryRun(shellCommandLine(argv), to: dryRun)
            link.gone = "시험용 인스턴스에 tmux 소켓(TOWER_TMUX_SOCKET)이 없어 tmux에 붙지 않고 명령만 기록합니다."
            return
        }
        link.gone = nil
        view.processDelegate = self
        running = true
        view.startProcess(executable: argv[0], args: Array(argv.dropFirst()), environment: Self.environment())
    }

    func update(in view: AttachTerminalView, _ new: AttachTarget) {
        guard let old = target, old != new else { return }
        // another group gets a view of its own (`TerminalArea` keys it by group): one view never runs two clients
        guard let commands = followCommands(from: old, to: new) else { return }
        target = new
        if !commands.isEmpty { Task { try? await FocusRunner.run(commands, dryRun: attachDryRun()) } }
        if new.othersAttached != old.othersAttached, running {
            let group = new.groupName, ignore = new.othersAttached
            Task.detached {
                guard let tty = appClientTTY(group: group) else { return }
                try? await FocusRunner.run([sizeCommand(clientTTY: tty, ignore: ignore)], dryRun: attachDryRun())
            }
        }
    }

    /// Ends the client; with `destroy-unattached` tmux removes its session as it goes.
    func stop(_ view: AttachTerminalView) {
        guard running else { return }
        running = false
        view.processDelegate = nil
        view.terminate()
    }

    // MARK: LocalProcessTerminalViewDelegate

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard running else { return }
        running = false
        switch exitCode {
        case 0: link.gone = "tmux 클라이언트가 떨어졌습니다."
        case let code?: link.gone = "터미널이 붙지 못했습니다(tmux 종료 코드 \(code)). tmux 서버나 세션이 없을 수 있습니다."
        case nil: link.gone = "tmux 클라이언트가 신호로 끝났습니다."
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
}

/// SwiftTerm's local-process terminal, with the board's keys and the composing-text fix.
final class AttachTerminalView: LocalProcessTerminalView {
    weak var link: AttachLink?

    /// The terminal that has the keyboard, for the key routing.
    static func focused() -> AttachTerminalView? { NSApp.keyWindow?.firstResponder as? AttachTerminalView }

    // SwiftTerm places the composing-text overlay only in setMarkedText, insertText and unmarkText, so a syllable
    // tmux echoes after it was committed lands under the next one's overlay (SwiftTerm issue 826). The marked text
    // is delivered again after each output batch to move the overlay to the cursor.
    private var lastMarked: (Any, NSRange)?
    private var redeliveryQueued = false

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        lastMarked = (string, selectedRange)
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        lastMarked = nil
        super.insertText(string, replacementRange: replacementRange)
    }

    override func unmarkText() {
        lastMarked = nil
        super.unmarkText()
    }

    private func outputArrived() {
        guard !redeliveryQueued else { return }
        redeliveryQueued = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.redeliver() }
        }
    }

    private func redeliver() {
        redeliveryQueued = false
        guard hasMarkedText(), let (s, r) = lastMarked else { return }
        super.setMarkedText(s, selectedRange: r, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setProcessOutputHandler { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.outputArrived() } }
        }
    }

    required init?(coder: NSCoder) { nil }

    func installPalette() {
        installColors(TerminalPalette.colors(dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua))
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        installPalette()
    }

    private var keys: Any?
    private var responder: NSKeyValueObservation?
    private var keyWindow: [NSObjectProtocol] = []

    private func followKeyboard() { link?.typing = window?.isKeyWindow == true && window?.firstResponder === self }

    private func stopFollowing() {
        if let keys { NSEvent.removeMonitor(keys) }
        keys = nil
        responder = nil
        keyWindow.forEach(NotificationCenter.default.removeObserver)
        keyWindow = []
    }

    // Esc, ⌘V and ⌘C for a focused terminal, taken before AppKit offers them to anything else. Esc: the 이동 menu's
    // Esc must not take it from tmux. ⌘K is not taken: the board's search gets it, and the keyboard leaves the terminal.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopFollowing()
        guard let window else { return }
        // SwiftTerm's own first responder overrides are closed to subclasses; the window says who has the keyboard,
        // and only while it is the key window: another app in front takes the keys
        responder = window.observe(\.firstResponder, options: [.initial, .new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.followKeyboard() }
        }
        keyWindow = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.followKeyboard() }
            }
        }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let window = event.window, code = event.keyCode, key = event.charactersIgnoringModifiers
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let taken = MainActor.assumeIsolated { () -> Bool in
                guard let self, window === self.window, self.window?.firstResponder === self else { return false }
                if mods.isEmpty, code == 53 { self.send(data: [0x1b][...]); return true }
                if mods == .command, key == "v" { self.paste(self); return true }
                if mods == .command, key == "c", self.selectionActive { self.copy(self); return true }
                return false
            }
            return taken ? nil : event
        }
    }

    /// SwiftTerm's own Copy writes the system clipboard; this one writes the app's, which a test instance keeps apart.
    override func copy(_ sender: Any) {
        if let text = getSelection() { appPasteboard().put(text) }
    }
}
