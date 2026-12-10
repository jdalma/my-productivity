import Foundation

// A session's prompt cache, as far as its transcript tells. The server's real cache cannot be asked: the cache
// lives `lifetime` seconds from the last request, and the first request after that writes the whole conversation
// again at the write price.

/// The transcript's last response: when it was (seconds since 1970), how long its cache lives, and the tokens its
/// cache held, which the next request rewrites once the cache is gone.
public struct CacheSnapshot: Hashable, Sendable {
    public var at: Double
    public var lifetime: Double
    public var tokens: Int

    public init(at: Double, lifetime: Double, tokens: Int) {
        self.at = at
        self.lifetime = lifetime
        self.tokens = tokens
    }
}

/// From a Claude transcript's last lines, oldest first: the last response of this conversation (not a subagent's,
/// not a `<synthetic>` one).
/// A response that only read the cache says nothing of its lifetime, so the lifetime is the last write's: 1 hour if it
/// wrote to the 1-hour cache, else 5 minutes, also when no write is in `lines`.
func cacheSnapshot(lines: [Data]) -> CacheSnapshot? {
    var last: (at: Double, tokens: Int)?
    for line in lines.reversed() {
        guard !line.isEmpty, let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              record["type"] as? String == "assistant", record["isSidechain"] as? Bool != true,
              let message = record["message"] as? [String: Any],
              // Claude Code's own `<synthetic>` reply sent no request: zero usage, and the cache's clock did not restart
              message["model"] as? String != "<synthetic>",
              let usage = message["usage"] as? [String: Any] else { continue }
        if last == nil {
            guard let at = parseISO(record["timestamp"] as? String) else { continue }
            let tokens = (usage["cache_read_input_tokens"] as? Int ?? 0) + (usage["cache_creation_input_tokens"] as? Int ?? 0)
            last = (at / 1000, tokens)
        }
        let made = usage["cache_creation"] as? [String: Any]
        if (made?["ephemeral_1h_input_tokens"] as? Int ?? 0) > 0 { return last.map { CacheSnapshot(at: $0.at, lifetime: 3600, tokens: $0.tokens) } }
        if (made?["ephemeral_5m_input_tokens"] as? Int ?? 0) > 0 { break }
    }
    return last.map { CacheSnapshot(at: $0.at, lifetime: 300, tokens: $0.tokens) }
}

public enum CacheState: Hashable, Sendable {
    /// Minutes left, rounded up: "1분 남음" until the last second.
    case live(minutesLeft: Int)
    /// Minutes since it ran out, rounded down.
    case expired(minutesAgo: Int)
}

public func cacheState(_ s: CacheSnapshot, now: Double) -> CacheState {
    let left = s.at + s.lifetime - now
    return left > 0 ? .live(minutesLeft: Int((left / 60).rounded(.up))) : .expired(minutesAgo: Int(-left / 60))
}

/// "41만", "1.5만", "3천", "820": how many tokens, the way the detail and the tooltip say it.
public func tokenAmountText(_ n: Int) -> String {
    switch n {
    case 100_000...: return "\(Int((Double(n) / 10_000).rounded()))만"
    case 10_000...:
        let tenths = (Double(n) / 1_000).rounded() / 10
        return tenths == tenths.rounded() ? "\(Int(tenths))만" : "\(tenths)만"
    case 1_000...: return "\(Int((Double(n) / 1_000).rounded()))천"
    default: return "\(n)"
    }
}
