import Foundation

/// USD per million tokens of one model on the Claude API, global routing, no batch or fast mode.
public struct UsagePrice: Hashable, Sendable {
    public var input: Double
    public var cacheWrite5m: Double
    public var cacheWrite1h: Double
    public var cacheRead: Double
    public var output: Double
}

/// Where `usagePrices` was copied from, and when it was last checked against it.
public let usagePriceSource = "https://platform.claude.com/docs/en/about-claude/pricing"
public let usagePriceCheckedOn = "2026-12-24"

// Claude Haiku 5.5 is left out: its price depends on each request's prompt length, and the ledger keeps hourly sums.
let usagePrices: [String: UsagePrice] = [
    "claude-fable-5-2": UsagePrice(input: 8, cacheWrite5m: 10, cacheWrite1h: 16, cacheRead: 0.20, output: 40),
    "claude-fable-5-1": UsagePrice(input: 10, cacheWrite5m: 12.5, cacheWrite1h: 20, cacheRead: 0.25, output: 50),
    "claude-fable-5": UsagePrice(input: 10, cacheWrite5m: 12.5, cacheWrite1h: 20, cacheRead: 1, output: 50),
    "claude-opus-5-6": UsagePrice(input: 4, cacheWrite5m: 5, cacheWrite1h: 8, cacheRead: 0.20, output: 20),
    "claude-opus-5-5": UsagePrice(input: 4, cacheWrite5m: 5, cacheWrite1h: 8, cacheRead: 0.20, output: 20),
    "claude-opus-5": UsagePrice(input: 5, cacheWrite5m: 6.25, cacheWrite1h: 10, cacheRead: 0.50, output: 25),
    "claude-opus-4-8": UsagePrice(input: 5, cacheWrite5m: 6.25, cacheWrite1h: 10, cacheRead: 0.50, output: 25),
    "claude-opus-4-7": UsagePrice(input: 5, cacheWrite5m: 6.25, cacheWrite1h: 10, cacheRead: 0.50, output: 25),
    "claude-opus-4-6": UsagePrice(input: 5, cacheWrite5m: 6.25, cacheWrite1h: 10, cacheRead: 0.50, output: 25),
    "claude-opus-4-5": UsagePrice(input: 5, cacheWrite5m: 6.25, cacheWrite1h: 10, cacheRead: 0.50, output: 25),
    "claude-opus-4-1": UsagePrice(input: 15, cacheWrite5m: 18.75, cacheWrite1h: 30, cacheRead: 1.50, output: 75),
    "claude-opus-4": UsagePrice(input: 15, cacheWrite5m: 18.75, cacheWrite1h: 30, cacheRead: 1.50, output: 75),
    "claude-sonnet-5-6": UsagePrice(input: 2, cacheWrite5m: 2.5, cacheWrite1h: 4, cacheRead: 0.10, output: 10),
    "claude-sonnet-5-5": UsagePrice(input: 2, cacheWrite5m: 2.5, cacheWrite1h: 4, cacheRead: 0.10, output: 10),
    "claude-sonnet-5": UsagePrice(input: 2, cacheWrite5m: 2.5, cacheWrite1h: 4, cacheRead: 0.20, output: 10),
    "claude-sonnet-4-6": UsagePrice(input: 3, cacheWrite5m: 3.75, cacheWrite1h: 6, cacheRead: 0.30, output: 15),
    "claude-sonnet-4-5": UsagePrice(input: 3, cacheWrite5m: 3.75, cacheWrite1h: 6, cacheRead: 0.30, output: 15),
    "claude-sonnet-4": UsagePrice(input: 3, cacheWrite5m: 3.75, cacheWrite1h: 6, cacheRead: 0.30, output: 15),
    "claude-haiku-4-5": UsagePrice(input: 1, cacheWrite5m: 1.25, cacheWrite1h: 2, cacheRead: 0.10, output: 5),
]

/// A model id's price. A dated id (`claude-haiku-4-5-20251001`) is priced as its model.
public func usagePrice(model: String) -> UsagePrice? {
    if let price = usagePrices[model] { return price }
    guard let dash = model.lastIndex(of: "-") else { return nil }
    let suffix = model[model.index(after: dash)...]
    guard suffix.count == 8, suffix.allSatisfy(\.isASCII), suffix.allSatisfy(\.isNumber) else { return nil }
    return usagePrices[String(model[..<dash])]
}

/// What `tokens` would cost at the model's API price, in USD; nil for a model without a price.
public func usageCost(_ tokens: UsageTokens, model: String) -> Double? {
    guard let p = usagePrice(model: model) else { return nil }
    let fiveMinute = max(0, tokens.cacheCreation - tokens.cacheCreation1h)
    let perMillion = Double(tokens.input) * p.input + Double(fiveMinute) * p.cacheWrite5m
        + Double(tokens.cacheCreation1h) * p.cacheWrite1h + Double(tokens.cacheRead) * p.cacheRead + Double(tokens.output) * p.output
    return perMillion / 1_000_000
}

/// The sum over models that have a price, and the ids of those that do not.
public struct UsageCostTotal: Hashable, Sendable {
    public var dollars: Double
    public var unpriced: [String]
}

public func usageCostTotal(_ models: [UsageRank]) -> UsageCostTotal {
    var total = UsageCostTotal(dollars: 0, unpriced: [])
    for rank in models {
        if let cost = usageCost(rank.tokens, model: rank.name) { total.dollars += cost } else { total.unpriced.append(rank.name) }
    }
    return total
}
