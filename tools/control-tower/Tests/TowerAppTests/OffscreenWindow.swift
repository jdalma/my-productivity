import AppKit
import SwiftUI
import TowerTestSupport

/// A view far off every screen, read through the accessibility tree SwiftUI builds for VoiceOver.
@MainActor class OffscreenWindow {
    let window: NSWindow
    private let assistive = NSSelectorFromString("accessibilitySetValue:forAttribute:")

    init(_ view: some View, height: CGFloat) {
        window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.setFrame(.init(x: -20000, y: -20000, width: 1200, height: height), display: false)
        window.orderBack(nil)
    }

    private func assist(_ on: Bool) { _ = NSApplication.shared.perform(assistive, with: on, with: "AXEnhancedUserInterface") }

    func close() {
        assist(false)
        window.contentViewController = nil
        window.orderOut(nil)
    }

    func get(_ o: NSObject, _ name: String) -> Any? {
        let s = NSSelectorFromString(name)
        return o.responds(to: s) ? o.perform(s)?.takeUnretainedValue() : nil
    }

    var nodes: [NSObject] {
        func below(_ o: NSObject) -> [NSObject] { [o] + ((get(o, "accessibilityChildren") as? [NSObject]) ?? []).flatMap(below) }
        return window.contentView.map(below) ?? []
    }

    func says(_ o: NSObject, _ text: String) -> Bool {
        ["accessibilityLabel", "accessibilityValue", "accessibilityTitle"].contains { (get(o, $0) as? String)?.contains(text) == true }
    }

    func shows(_ text: String) -> Bool { nodes.contains { says($0, text) } }

    func until(_ done: () -> Bool) async throws -> Bool {
        let end = Date().addingTimeInterval(testPatience)
        while !done(), Date() < end {
            // the tree is built only while this is on, and a test that ends meanwhile turns it off for the process
            assist(true)
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        return done()
    }
}
