import AppKit
import SwiftUI

/// The kinds of window that join one another as tabs of one window, each kind apart from the other and from the
/// board window (T142, T149).
enum WindowTabKind: String {
    case taskBoard, diff

    var tabbingIdentifier: String { "local.control-tower.\(rawValue)" }
}

/// Puts its window in the tab group of `kind`, whatever the system's tab preference says, under the tab title `title`.
/// A window of one tab keeps its own title. `tabs` is kept at the titles of the group's tabs, in order.
struct WindowTab: NSViewRepresentable {
    let kind: WindowTabKind
    let title: String
    @Binding var tabs: [String]

    func makeNSView(context: Context) -> Probe { Probe(tabbing: kind.tabbingIdentifier, title: title, tabs: $tabs) }
    func updateNSView(_ nsView: Probe, context: Context) { nsView.title = title }

    final class Probe: NSView {
        /// The windows it joins as tabs: the others with this `tabbingIdentifier`.
        private let tabbing: String
        private let tabs: Binding<[String]>
        var title: String {
            didSet {
                guard title != oldValue else { return }
                window?.tab.title = title
                // a hop later: the title is set in a view update, and the tabs' windows keep the titles in their state
                DispatchQueue.main.async { NotificationCenter.default.post(name: Self.tabsChanged, object: nil) }
            }
        }
        /// A tab's title changed: every tab of its group names it.
        private static let tabsChanged = Notification.Name("local.control-tower.windowTabsChanged")
        /// The tab group this window is in, watched for the tab it shows; it changes when the window joins another
        /// group or is dragged out of one.
        private weak var group: NSWindowTabGroup?
        private var watches: [NSKeyValueObservation] = []

        init(tabbing: String, title: String, tabs: Binding<[String]>) {
            self.tabbing = tabbing
            self.title = title
            self.tabs = tabs
            super.init(frame: .zero)
            NotificationCenter.default.addObserver(self, selector: #selector(readTabs), name: Self.tabsChanged, object: nil)
        }

        @objc private func readTabs() {
            let now = windowTabLines(of: window).map(\.title)
            if tabs.wrappedValue != now { tabs.wrappedValue = now }
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

        override func viewDidMoveToWindow() {
            guard let window else { return }
            window.tabbingIdentifier = tabbing
            window.tabbingMode = .preferred
            window.tab.title = title
            WindowTabSelection.shared.tabs.add(window)
            // a hop later: the window is shown and in its group by then
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                joinTabGroup(window, among: NSApp.orderedWindows)
                self.follow()
            }
        }

        /// Watches the group the window is in now: the tab it shows, and its windows, to follow the window into
        /// another group.
        private func follow() {
            guard let window, let now = window.tabGroup, now !== group else { return }
            group = now
            // AppKit changes a tab group only on the main thread, so its KVO calls come on main (R5 L1)
            watches = [
                now.observe(\.selectedWindow, options: [.initial, .new]) { [weak self] _, _ in
                    MainActor.assumeIsolated { WindowTabSelection.shared.selected(self?.group) }
                },
                now.observe(\.windows, options: [.new]) { [weak self] _, _ in
                    MainActor.assumeIsolated {
                        self?.follow()
                        self?.readTabs()
                    }
                },
            ]
            readTabs()
        }
    }
}

/// Puts `window` in the tab group of the first other visible window of its kind in `windows`, when it is alone.
/// `.preferred` leaves the joining to AppKit, which was seen to leave a second task board a window of its own; this
/// joins it whatever the main window or the Space is.
@MainActor func joinTabGroup(_ window: NSWindow, among windows: [NSWindow]) {
    let id = window.tabbingIdentifier
    guard !id.isEmpty, (window.tabGroup?.windows.count ?? 1) == 1,
          let host = windows.first(where: { $0 !== window && $0.isVisible && $0.tabbingIdentifier == id }) else { return }
    host.addTabbedWindow(window, ordered: NSWindow.OrderingMode.above)
    window.makeKeyAndOrderFront(nil)
}

/// The tabs ⌘1 to ⌘9 go to in `window`: its tab group's windows that are a `WindowTab`, in the tab bar's order, by
/// their tab titles. None for a window that is not one (the board window).
@MainActor func windowTabLines(of window: NSWindow?) -> [(title: String, go: () -> Void)] {
    guard let window, WindowTabSelection.shared.tabs.contains(window) else { return [] }
    let tabs = (window.tabGroup?.windows ?? [window]).filter { WindowTabSelection.shared.tabs.contains($0) }
    return tabs.map { tab in (title: tab.tab.title, go: { tab.tabGroup?.selectedWindow = tab; tab.makeKeyAndOrderFront(nil) }) }
}

/// The 이동 menu's name for ⌘N: the N-th tab's title in a tabbed window (`tabs`: its tabs' titles), else the
/// sidebar's N-th line's.
func numberKeyTitle(_ n: Int, tabs: [String]?, lines: [String]) -> String {
    if let tabs { return n <= tabs.count ? "\(n). \(tabs[n - 1])" : "\(n)번째 탭" }
    return n <= lines.count ? "\(n). \(lines[n - 1])" : "\(n)번째 팀·터미널"
}

/// ⌘N in the key window, whose menu values are `nav`: in a tabbed window the N-th of `tabs`, read as they are now
/// (the titles the menu has may be a moment old); elsewhere the sidebar's N-th line. Nothing past the last one.
@MainActor func numberKeyGo(_ n: Int, nav: WindowNavigation?, tabs: () -> [(title: String, go: () -> Void)]) {
    guard let nav, n >= 1 else { return }
    let lines = nav.tabs != nil ? tabs() : nav.lines
    if n <= lines.count { lines[n - 1].go() }
}

/// Whether ⌘N has somewhere to go: the menu's item is off otherwise.
func numberKeyEnabled(_ n: Int, nav: WindowNavigation?) -> Bool {
    n <= (nav?.tabs?.count ?? nav?.lines.count ?? 0)
}

/// The tab each tab group last showed (T148, R2 L1): the tab bar's + makes a blank tab and selects it, and the
/// blank tab gives the selection back to this one as it closes.
@MainActor final class WindowTabSelection {
    static let shared = WindowTabSelection()
    /// The windows with a `WindowTab`; a blank tab is never one.
    let tabs = NSHashTable<NSWindow>.weakObjects()
    /// By tab group identifier.
    private let last = NSMapTable<NSString, NSWindow>.strongToWeakObjects()

    func selected(_ group: NSWindowTabGroup?) {
        if let group, let window = group.selectedWindow, tabs.contains(window) {
            last.setObject(window, forKey: group.identifier as NSString)
        }
    }

    func last(in group: NSWindowTabGroup) -> NSWindow? {
        last.object(forKey: group.identifier as NSString).flatMap { group.windows.contains($0) ? $0 : nil }
    }
}

/// A window of a tabbed window group with no value: what the tab bar's new tab button (+) opens. It closes as it
/// opens and selects the tab that was showing, so the + changes nothing (T148, R2 L1). The + itself cannot be
/// hidden: AppKit shows it while something in the window's responder chain implements `newWindowForTab:`, and
/// SwiftUI's window does.
struct ClosesItself: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Probe: NSView {
        override func viewDidMoveToWindow() {
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window else { return }
                let group = window.tabGroup
                let back = group.flatMap { WindowTabSelection.shared.last(in: $0) }
                window.close()
                if let group, let back { group.selectedWindow = back }
            }
        }
    }
}
