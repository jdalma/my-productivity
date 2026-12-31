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
    /// The pane F1 to F12 just picked, which the board then shows as its worker's screen.
    @ObservationIgnored var picked: ((String) -> Void)?
}

extension EnvironmentValues {
    /// The editor is over the terminal.
    @Entry var terminalCovered = false
}

/// A tmux window in the detail, filling the height under its head: a tmux client of the app's own, in a session
/// grouped with the one the user's terminal has (`attachCommand`), so the user's window and active pane stay.
/// What the user types while the terminal has the keyboard goes to tmux. The caller shows `link.gone`'s reason
/// and whatever it has instead.
struct AttachTerminal: View {
    let target: AttachTarget
    let link: AttachLink
    /// Changes each time the shown screen's line is picked again: its zoom is asked for again.
    var repick = 0
    /// A new non-zero value gives the terminal the keyboard.
    var keyboard = 0
    var stored = TerminalLook.Stored()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("터미널").scaledFont(.headline, weight: .semibold)
                // not the accent color: as text it reads under 4.5:1 on the window background
                Text(link.typing ? "입력 중 · 나가기 ⌘K" : "클릭해서 입력")
                    .scaledFont(.caption1, weight: link.typing ? .semibold : .regular)
                    .foregroundStyle(link.typing ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondaryText))
            }
            .help("클릭하면 키가 이 터미널로 갑니다. Esc도 터미널로 갑니다. 나가려면 ⌘K를 누르거나 사이드바를 클릭합니다. 글자 크기는 터미널 메뉴(⌥⌘+/-)에서, 폰트와 색은 터미널 설정(⌥⌘,)에서 바꿉니다.")
            if let gone = link.gone {
                HStack(spacing: 8) {
                    Text(gone).foregroundStyle(.secondaryText)
                    Button("다시 붙기") { link.gone = nil }
                }
                .padding(.vertical, 8)
            } else {
                AttachRepresentable(target: target, look: stored.look, link: link, repick: repick, keyboard: keyboard)
                    .overlay {
                        // no accent ring while it has the keyboard: the head line says so, and tmux marks the pane
                        RoundedRectangle(cornerRadius: 4).strokeBorder(.separator, lineWidth: 1)
                    }
            }
        }
    }
}

private struct AttachRepresentable: NSViewRepresentable {
    let target: AttachTarget
    let look: TerminalLook
    let link: AttachLink
    let repick: Int
    let keyboard: Int

    func makeCoordinator() -> AttachSession { AttachSession(link: link) }

    func makeNSView(context: Context) -> AttachTerminalView {
        let view = AttachTerminalView(frame: .zero)
        view.apply(look)
        view.link = link
        context.coordinator.start(in: view, target)
        context.coordinator.takeKeyboard(keyboard, view)
        return view
    }

    func updateNSView(_ view: AttachTerminalView, context: Context) {
        if view.look != look { view.apply(look) }
        context.coordinator.update(in: view, target)
        context.coordinator.reapply(repick)
        view.covered = context.environment.terminalCovered
        context.coordinator.takeKeyboard(keyboard, view)
    }

    static func dismantleNSView(_ view: AttachTerminalView, coordinator: AttachSession) { coordinator.stop(view) }
}

/// The tmux client's life behind one terminal view: it attaches, follows what the row asks for (another window or
/// pane of the same group, whether others are attached), and ends with the view.
@MainActor
final class AttachSession: NSObject, LocalProcessTerminalViewDelegate {
    private let link: AttachLink
    private let tmux: [String]
    /// The screen picked last.
    private var target: AttachTarget?
    /// The screen tmux was last asked for: by the client's own command line, then by `follow`.
    private var shown: AttachTarget?
    /// tmux is at work on `shown`, and what is picked meanwhile waits: the client that starts would show its screen over
    /// a newer one, and its session is not there yet.
    private var asking = false
    private var running = false

    init(link: AttachLink, tmux: [String] = towerTmux) {
        self.link = link
        self.tmux = tmux
    }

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
        let argv = attachCommand(target, tmux: tmux)
        if let dryRun = attachDryRun() {
            recordDryRun(shellCommandLine(argv), to: dryRun)
            link.gone = "시험용 인스턴스에 tmux 소켓(TOWER_TMUX_SOCKET)이 없어 tmux에 붙지 않고 명령만 기록합니다."
            return
        }
        link.gone = nil
        view.processDelegate = self
        takeFKeys(view)
        shown = target
        asking = true
        view.clientDrew = { [weak self] in self?.answered() }
        running = true
        view.startProcess(executable: argv[0], args: Array(argv.dropFirst()), environment: Self.environment())
    }

    /// Only a team's and a worker's screens zoom a pane: a single session's program has the F keys.
    private func takeFKeys(_ view: AttachTerminalView) {
        view.zoomPane = target?.zoom == nil ? nil : { [weak self] n in self?.zoomPane(number: n) }
    }

    /// Shows the screen picked last, once tmux is done with the one before.
    private func follow() {
        guard running, !asking, let old = shown, let new = target, old != new,
              let commands = followCommands(from: old, to: new, tmux: tmux) else { return }
        shown = new
        ask(commands, for: new)
    }

    private func ask(_ commands: [[String]], for screen: AttachTarget) {
        guard !commands.isEmpty else { return }
        asking = true
        Task {
            if let refusal = await refusal(of: commands) { notShown(screen, refusal) }
            answered()
        }
    }

    private func answered() {
        asking = false
        follow()
    }

    /// Why tmux did not do as asked; nil when it did.
    private func refusal(of commands: [[String]]) async -> String? {
        do {
            try await FocusRunner.run(commands, dryRun: attachDryRun())
            return nil
        } catch {
            return (error as? CommandError)?.output ?? error.localizedDescription
        }
    }

    /// The terminal still shows what it did, which the user would take for `screen`: it gives way to the reason and
    /// "다시 붙기". Not when they picked another since, which is shown next.
    private func notShown(_ screen: AttachTarget, _ reason: String) {
        guard running, let target, followCommands(from: screen, to: target, tmux: tmux) == [] else { return }
        link.gone = "고른 화면을 보이지 못했습니다(\(reason))."
    }

    /// The `repick` of the last update: a new one sends the target's zoom again (`zoomCommands`), which F1 to F12 in
    /// the terminal or prefix+z may have changed since.
    private var repick: Int?

    /// The last `keyboard` request the terminal took; a newer one makes it the first responder, a hop later, once the
    /// view is in its window.
    private var keyboardTaken = 0

    func takeKeyboard(_ n: Int, _ view: AttachTerminalView) {
        guard n > keyboardTaken else { return }
        keyboardTaken = n
        DispatchQueue.main.async { [weak view] in
            guard let view else { return }
            if let window = view.window {
                window.makeFirstResponder(view)
            } else {
                view.takesKeyboardInWindow = true
                view.keyboardAskedFrom = keyboardOwner(NSApp.keyWindow?.firstResponder)
            }
        }
    }

    func reapply(_ n: Int) {
        defer { repick = n }
        // while tmux is at work on the screen, its zoom is part of that
        guard let last = repick, last != n, running, !asking, let target else { return }
        ask(zoomCommands(target, tmux: tmux), for: target)
    }

    func update(in view: AttachTerminalView, _ new: AttachTarget) {
        guard let old = target, old != new else { return }
        // another group gets a view of its own (`TerminalArea` keys it by group): one view never runs two clients
        guard old.groupName == new.groupName else { return }
        if new.pane == nil || new.pane != keyedPane, followCommands(from: old, to: new, tmux: tmux) != [] { view.commitComposing() }
        keyedPane = nil
        target = new
        takeFKeys(view)
        follow()
        if new.othersAttached != old.othersAttached, running {
            let group = new.groupName, ignore = new.othersAttached, tmux = tmux
            Task.detached {
                guard let tty = appClientTTY(group: group, tmux: tmux) else { return }
                try? await FocusRunner.run([sizeCommand(clientTTY: tty, ignore: ignore, tmux: tmux)], dryRun: attachDryRun())
            }
        }
    }

    /// The pane an F key picked, which tmux shows and the user types in before the board's screen follows.
    private var keyedPane: String?

    /// F1 is the window's first worker pane (`numberedPanes`); a number past its last pane does nothing.
    func zoomPane(number n: Int) {
        guard running, let t = target else { return }
        // not through the app's own session, which the client may still be making
        let window = t.window, tmux = tmux
        Task {
            guard let panes = await Task.detached(operation: { readNumberedPanes(window: window, tmux: tmux) }).value else {
                return notShown(t, "tmux가 팀의 pane을 알려 주지 않았습니다")
            }
            guard n < panes.count else { return }
            if let refusal = await refusal(of: [zoomPaneCommand(panes[n], tmux: tmux)]) { return notShown(t, refusal) }
            keyedPane = panes[n]
            link.picked?(panes[n])
        }
    }

    /// Ends the client; with `destroy-unattached` tmux removes its session as it goes.
    func stop(_ view: AttachTerminalView) {
        guard running else { return }
        running = false
        view.processDelegate = nil
        view.commitComposing()
        // what tmux has not read when its client goes is lost, and nothing says when it has
        guard let end = view.committed.map({ $0 + 1 }), end > .now() else { return view.terminate() }
        DispatchQueue.main.asyncAfter(deadline: end) { view.terminate() }
    }

    // MARK: LocalProcessTerminalViewDelegate

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard running else { return }
        running = false
        // it could not attach to the screen it was started for, and the user has picked another since
        if exitCode != 0, let target, target != shown, let view = source as? AttachTerminalView { return start(in: view, target) }
        switch exitCode {
        case 0: link.gone = "tmux 클라이언트가 떨어졌습니다."
        case let code?:
            link.gone = "터미널이 붙지 못했습니다(tmux 종료 코드 \(code)). tmux 서버나 세션, pane이 없을 수 있습니다."
                + (shown.map { " 앱이 만들 세션의 이름(\($0.groupName))을 다른 세션이 쓰고 있을 수도 있습니다." } ?? "")
        case nil: link.gone = "tmux 클라이언트가 신호로 끝났습니다."
        }
    }

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
}

/// F1 to F12 with no modifier, as 0 to 11. A Mac sends them only with fn held, or with the system setting that makes
/// them standard function keys.
func paneNumber(of event: NSEvent) -> Int? {
    guard event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
          let u = event.charactersIgnoringModifiers?.unicodeScalars.first?.value,
          (UInt32(NSF1FunctionKey)...UInt32(NSF12FunctionKey)).contains(u) else { return nil }
    return Int(u) - NSF1FunctionKey
}

/// The byte ⌘← or ⌘→ sends to a terminal: Ctrl-A, the start of the input line, or Ctrl-E, its end. A shell's line
/// editor (emacs keys, the default) and the input boxes of claude and codex take both; Home and End are bound in
/// fewer of them. `code`: the key's virtual key code. nil for any other key.
func lineEndKey(mods: NSEvent.ModifierFlags, code: UInt16) -> UInt8? {
    guard mods == .command else { return nil }
    return code == 123 ? 0x01 : code == 124 ? 0x05 : nil
}

/// SwiftTerm's local-process terminal, with the board's keys and the composing-text fix.
final class AttachTerminalView: LocalProcessTerminalView {
    weak var link: AttachLink?
    var zoomPane: ((Int) -> Void)?
    /// Called once, when the tmux client that was started has attached and drawn. What tmux says as it fails to attach
    /// is plain text; its drawing is on the alternate screen, or has the mouse on where the user's terminal-overrides
    /// keep that screen from it.
    var clientDrew: (() -> Void)?
    /// The keyboard was asked for before the view was in a window: it takes it on arriving there.
    var takesKeyboardInWindow = false
    /// What had the keys when `takesKeyboardInWindow` was asked.
    weak var keyboardAskedFrom: NSResponder?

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

    /// Ends the syllable being composed, as the input method does before a key it sees: the program reads it before what
    /// comes next, and the pane it was typed in gets it before another one has the keys.
    func commitComposing() {
        guard hasMarkedText(), let (marked, _) = lastMarked else { return }
        // SwiftTerm's insertText drops an attributed string, which input methods mark with
        insertText((marked as? NSAttributedString)?.string ?? marked, replacementRange: NSRange(location: NSNotFound, length: 0))
        inputContext?.discardMarkedText()
        committed = .now()
    }

    /// When `commitComposing` last sent a syllable.
    private(set) var committed: DispatchTime?

    private func outputArrived() {
        if let clientDrew, let screen = terminalInputStateSnapshot(), screen.isAlternateBuffer || screen.mouseMode != .off {
            self.clientDrew = nil
            clientDrew()
        }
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

    override convenience init(frame: CGRect) { self.init(frame: frame, testInstance: testInstanceWindows) }

    init(frame: CGRect, testInstance: TestInstanceWindows?) {
        super.init(frame: frame)
        // its windows are where nobody sees them, and are still captured
        if testInstance != nil { suspendsRenderingWhenNotVisible = false }
        focusRingType = .none
        setProcessOutputHandler { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.outputArrived() } }
        }
    }

    required init?(coder: NSCoder) { nil }

    var look: TerminalLook?
    /// The editor is over it: it is hidden, which stops its drawing, and has no keyboard, so that what the user types
    /// next never reaches it unseen. Its tmux client and its size stay.
    var covered = false {
        didSet {
            guard covered != oldValue else { return }
            guard covered else { isHidden = false; return }
            // a hop later: SwiftUI is in an update here, which the change of first responder would reach into
            DispatchQueue.main.async { [weak self] in
                guard let self, self.covered else { return }
                self.commitComposing()
                // before AppKit gives a hidden view's keyboard to the next view
                if self.window?.firstResponder === self { self.window?.makeFirstResponder(nil) }
                self.isHidden = true
            }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if let look { apply(look) }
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

    // Esc, ⌘←, ⌘→, ⌘V and ⌘C for a focused terminal, taken before AppKit offers them to anything else. Esc: the 이동 menu's
    // Esc must not take it from tmux. ⌘K is not taken: the board's search gets it, and the keyboard leaves the terminal.
    // A team's and a worker's screens take F1 to F12 wherever the keyboard is in the window but in an editor
    // (`terminalTakesPaneKeys`): picking a team is enough to move between its workers.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopFollowing()
        guard let window else { return }
        if takesKeyboardInWindow {
            takesKeyboardInWindow = false
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window,
                      arrivingTerminalTakesKeyboard(from: window.firstResponder, askedFrom: self.keyboardAskedFrom) else { return }
                window.makeFirstResponder(self)
            }
        }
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
        // a press may pick another pane or another screen
        keys = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            let window = event.window
            guard event.type == .keyDown else {
                MainActor.assumeIsolated { if let self, window === self.window { self.commitComposing() } }
                return event
            }
            let code = event.keyCode, key = event.charactersIgnoringModifiers, number = paneNumber(of: event)
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let taken = MainActor.assumeIsolated {
                self?.takesKey(in: window, pane: number, mods: mods, code: code, key: key) ?? false
            }
            return taken ? nil : event
        }
    }

    /// Whether the view took a key pressed in `window`, and acted on it. `pane`: `paneNumber` of the key.
    func takesKey(in window: NSWindow?, pane: Int?, mods: NSEvent.ModifierFlags, code: UInt16, key: String?) -> Bool {
        guard let window, window === self.window else { return false }
        if let pane, let zoomPane, terminalTakesPaneKeys(focus: KeyFocus(responder: window.firstResponder)) {
            commitComposing()
            zoomPane(pane)
            return true
        }
        guard window.firstResponder === self else { return false }
        if let byte = mods.isEmpty && code == 53 ? 0x1b : lineEndKey(mods: mods, code: code) {
            commitComposing()
            send(data: [byte][...])
            return true
        }
        if mods == .command, key == "v" { commitComposing(); paste(self); return true }
        if mods == .command, key == "c", selectionActive { copy(self); return true }
        return false
    }

    /// SwiftTerm's own Copy writes the system clipboard; this one writes the app's, which a test instance keeps apart.
    override func copy(_ sender: Any) {
        if let text = getSelection() { appPasteboard().put(text) }
    }
}

extension AttachTerminalView {
    /// Installs the look's palette for the view's appearance, and its text and background colors.
    func apply(_ look: TerminalLook) {
        self.look = look
        if font != look.font { font = look.font }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        installColors(look.theme.palette(dark: dark).map {
            SwiftTerm.Color(red8: UInt16($0 >> 16 & 0xFF), green8: UInt16($0 >> 8 & 0xFF), blue8: UInt16($0 & 0xFF))
        })
        let ground = look.theme.ground
        nativeForegroundColor = (look.text ?? ground?.text).map { nsColor(rgb: $0) } ?? .textColor
        nativeBackgroundColor = ground.map { nsColor(rgb: $0.background) } ?? .textBackgroundColor
    }
}
