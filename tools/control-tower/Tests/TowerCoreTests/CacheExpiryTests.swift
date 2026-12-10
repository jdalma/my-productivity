import Foundation
import Testing
@testable import TowerCore

// T139: when a session's prompt cache runs out, from its transcript's last response, and what talking to it then rewrites.

private func line(_ at: String, read: Int, made: Int, oneHour: Int = 0, fiveMin: Int = 0, sidechain: Bool = false) -> Data {
    let record: [String: Any] = [
        "type": "assistant", "timestamp": at, "isSidechain": sidechain,
        "message": ["usage": ["input_tokens": 3, "output_tokens": 10, "cache_read_input_tokens": read,
                              "cache_creation_input_tokens": made,
                              "cache_creation": ["ephemeral_1h_input_tokens": oneHour, "ephemeral_5m_input_tokens": fiveMin]]],
    ]
    return try! JSONSerialization.data(withJSONObject: record)
}

private let user = Data(#"{"type":"user","timestamp":"2026-12-10T08:59:00.000Z","message":{"content":"hi"}}"#.utf8)

@Test func theLastResponseSetsTheTimeAndWhatWouldBeRewrittenAndAnEarlierWriteTheLifetime() throws {
    let s = try #require(cacheSnapshot(lines: [
        line("2026-12-10T08:00:00.000Z", read: 0, made: 1372, oneHour: 1372),
        user,
        line("2026-12-10T09:00:00.000Z", read: 412044, made: 0),   // a hit only: no lifetime of its own
        line("2026-12-10T09:30:00.000Z", read: 1, made: 1, sidechain: true),   // a subagent's, not this conversation's
    ]))
    #expect(s.at == parseISO("2026-12-10T09:00:00.000Z")! / 1000)
    #expect(s.tokens == 412044)
    #expect(s.lifetime == 3600)
}

@Test func aFiveMinuteWriteOrNoWriteAtAllGivesFiveMinutes() throws {
    #expect(try #require(cacheSnapshot(lines: [line("2026-12-10T09:00:00.000Z", read: 5, made: 7, fiveMin: 7)])).lifetime == 300)
    #expect(try #require(cacheSnapshot(lines: [line("2026-12-10T09:00:00.000Z", read: 5, made: 0)])).lifetime == 300)
    #expect(cacheSnapshot(lines: [user]) == nil)
}

@Test func theCacheIsLiveUntilItsLifetimeEndsThenExpired() {
    let s = CacheSnapshot(at: 1000, lifetime: 3600, tokens: 412044)
    #expect(cacheState(s, now: 1000) == .live(minutesLeft: 60))
    #expect(cacheState(s, now: 1000 + 3600 - 61) == .live(minutesLeft: 2))
    #expect(cacheState(s, now: 1000 + 3600 - 1) == .live(minutesLeft: 1))
    #expect(cacheState(s, now: 1000 + 3600) == .expired(minutesAgo: 0))
    #expect(cacheState(s, now: 1000 + 3600 + 23 * 60 + 59) == .expired(minutesAgo: 23))
}

@Test func tokensReadInTensOfThousands() {
    #expect(tokenAmountText(412044) == "41만")
    #expect(tokenAmountText(15000) == "1.5만")
    #expect(tokenAmountText(3400) == "3천")
    #expect(tokenAmountText(820) == "820")
}

@Test func aClaudeTranscriptsTailGivesItsCacheAndACodexOneNone() throws {
    let path = FileManager.default.temporaryDirectory.appending(path: "cache-\(UUID().uuidString).jsonl").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let text = [line("2026-12-10T09:00:00.000Z", read: 100, made: 20, oneHour: 20), user]
        .map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n") + "\n"
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    #expect(lastMessages(path, agent: .claude).cache == CacheSnapshot(at: parseISO("2026-12-10T09:00:00.000Z")! / 1000, lifetime: 3600, tokens: 120))
    #expect(lastMessages(path, agent: .codex).cache == nil)
}

@Test func aSyntheticReplyIsNoRequestAndIsPassedOver() throws {
    var synthetic = try JSONSerialization.jsonObject(with: line("2026-12-10T09:10:00.000Z", read: 0, made: 0)) as! [String: Any]
    synthetic["message"] = ["model": "<synthetic>", "usage": ["input_tokens": 0, "output_tokens": 0,
                                                              "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0]]
    let s = try #require(cacheSnapshot(lines: [line("2026-12-10T09:00:00.000Z", read: 400, made: 20, oneHour: 20),
                                              try JSONSerialization.data(withJSONObject: synthetic)]))
    #expect(s == CacheSnapshot(at: parseISO("2026-12-10T09:00:00.000Z")! / 1000, lifetime: 3600, tokens: 420))
}
