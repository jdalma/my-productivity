import SwiftUI
import TowerCore

// A session's prompt cache: a mark on the sidebar's row once it ran out, its state always in the detail's head. Both
// are estimates from the transcript, said in their tooltips; the app never talks to a session to keep its cache.

private let estimate = "기록의 시각과 TTL로 계산한 추정입니다."

/// The expired badge: its text on its own fill, laid over the window, reads 4.5:1 in both appearances.
enum CacheBadgeColors {
    static let expired = TaskColor.orange
    static let expiredFill = TaskColor.orange.opacity(0.15)
}

func cacheExpired(_ s: CacheSnapshot, now: Double) -> Bool {
    if case .expired = cacheState(s, now: now) { true } else { false }
}

func cacheBadgeText(_ s: CacheSnapshot, now: Double) -> String {
    switch cacheState(s, now: now) {
    case .live(let left): "캐시 \(left)분 남음"
    case .expired: "캐시 만료됨 · 다시 쓰기 약 \(tokenAmountText(s.tokens)) 토큰"
    }
}

func cacheTooltip(_ s: CacheSnapshot, now: Double) -> String {
    switch cacheState(s, now: now) {
    case .live(let left): "캐시 \(left)분 남음 · 이 안에 말을 걸면 캐시를 다시 쓰지 않습니다. \(estimate)"
    case .expired(let ago): "캐시 만료 \(ago)분 전 · 다시 말을 걸면 약 \(tokenAmountText(s.tokens)) 토큰을 다시 씁니다. \(estimate)"
    }
}

// The time passing is what changes them, so they read the clock every half minute, not only when the board does.

/// The sidebar row's mark: nothing while the cache lives.
struct CacheExpiredMark: View {
    let cache: CacheSnapshot

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date.timeIntervalSince1970
            if cacheExpired(cache, now: now) {
                Image(systemName: "clock.badge.xmark")
                    .symbolRenderingMode(.palette)
                    // the symbol's first layer is its badge; the clock follows a selected row's accent
                    .foregroundStyle(CacheBadgeColors.expired, .secondaryText)
                    .help(cacheTooltip(cache, now: now))
                    .accessibilityLabel(cacheTooltip(cache, now: now))
            }
        }
    }
}

/// The detail head's state: grey while the cache lives, an orange badge once it ran out.
struct CacheStateBadge: View {
    let cache: CacheSnapshot

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date.timeIntervalSince1970
            let expired = cacheExpired(cache, now: now)
            Label(cacheBadgeText(cache, now: now), systemImage: "clock")
                .scaledFont(.caption1)
                .foregroundStyle(expired ? CacheBadgeColors.expired : TaskColor.secondaryText)
                .padding(.horizontal, expired ? 8 : 0).padding(.vertical, expired ? 3 : 0)
                .background { if expired { RoundedRectangle(cornerRadius: 6).fill(CacheBadgeColors.expiredFill) } }
                .help(cacheTooltip(cache, now: now))
        }
    }
}
