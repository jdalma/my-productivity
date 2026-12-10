import Testing
import TowerCore
@testable import TowerApp

// T139: what the sidebar's icon and the detail's head say of a session's prompt cache (D#97, 시안 1).

private let s = CacheSnapshot(at: 0, lifetime: 3600, tokens: 412044)

@Test func theHeadSaysTheMinutesLeftOrWhatTalkingAgainRewrites() {
    #expect(cacheBadgeText(s, now: 600) == "캐시 50분 남음")
    #expect(cacheBadgeText(s, now: 3600 + 60) == "캐시 만료됨 · 다시 쓰기 약 41만 토큰")
}

@Test func theTooltipSaysWhenItRanOutAndThatItIsAnEstimate() {
    #expect(cacheTooltip(s, now: 3600 + 23 * 60) == "캐시 만료 23분 전 · 다시 말을 걸면 약 41만 토큰을 다시 씁니다. 기록의 시각과 TTL로 계산한 추정입니다.")
    #expect(cacheTooltip(s, now: 600) == "캐시 50분 남음 · 이 안에 말을 걸면 캐시를 다시 쓰지 않습니다. 기록의 시각과 TTL로 계산한 추정입니다.")
}

@Test func onlyAnExpiredCacheMarksTheSidebar() {
    #expect(!cacheExpired(s, now: 3599))
    #expect(cacheExpired(s, now: 3600))
}
