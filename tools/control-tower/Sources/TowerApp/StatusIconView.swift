import AppKit
import SwiftUI
import TowerCore

/// A live row's leading status icon, shared by the sidebar, the dropdown, the queue and the detail. The full wording is its tooltip
/// and accessibility label. `style` nil is the dropdown's fixed size; a style follows the board's font scale.
struct StatusIconView: View {
    let badge: RowBadge
    var style: NSFont.TextStyle?
    /// false: the icon's place with nothing in it, for a row that draws none (`LiveRow.drawnIcon`); the words stay.
    var drawn = true
    @Environment(\.boardFontScale) private var scale

    /// The icon's square side: the style's point size at the board's font scale.
    static func size(_ style: NSFont.TextStyle, scale: CGFloat) -> CGFloat {
        NSFont.preferredFont(forTextStyle: style).pointSize * scale
    }

    var body: some View {
        let size = style.map { Self.size($0, scale: scale) } ?? Self.size(.body, scale: 1)
        icon(size: size).opacity(drawn ? 1 : 0)
            .frame(width: size, height: size)
            .help(badgeLabel(badge))
            .accessibilityElement()
            .accessibilityLabel(badgeLabel(badge))
    }

    @ViewBuilder
    private func icon(size: CGFloat) -> some View {
        switch badge.icon {
        case .spinner:
            ProgressView().controlSize(.small).scaleEffect(size / 16)
        case .waiting:
            Image(systemName: "hand.raised.fill").font(.system(size: size)).foregroundStyle(.orange)
        case .alert:
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: size)).foregroundStyle(.red)
        case .check:
            Image(systemName: "checkmark.circle.fill").font(.system(size: size)).foregroundStyle(.green)
        case .idle:
            Image(systemName: "circle").font(.system(size: size * 0.8)).foregroundStyle(.secondary)
        case .noProcess:
            Image(systemName: badge.icon.symbol).font(.system(size: size)).foregroundStyle(.red)
        }
    }
}
