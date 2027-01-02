import Foundation

// The bot drafts `plan.json`, the user approves it and the app follows it, so a field the app would not follow is refused,
// never passed over.

/// `reason` is shown as it is: to the user, and to the bot that has to fix its draft.
public struct BotProblem: Error, Equatable, LocalizedError, Sendable {
    public var reason: String

    public init(_ reason: String) { self.reason = reason }

    public var errorDescription: String? { reason }
}

/// In `Calendar`'s order: Sunday is weekday 1.
public enum BotDay: String, CaseIterable, Sendable {
    case sun, mon, tue, wed, thu, fri, sat

    var weekday: Int { Self.allCases.firstIndex(of: self)! + 1 }
}

public enum BotTrigger: Equatable, Sendable {
    case at(days: Set<BotDay>, hour: Int, minute: Int)
    case every(minutes: Int)

    public static func every(typed text: String) throws(BotProblem) -> BotTrigger {
        .every(minutes: try whole(Int(text.trimmed) ?? text, "실행 간격", botMinutes, "분"))
    }
}

private let botMinutes = 1...1440

public struct BotPlan: Equatable, Sendable {
    public var when: [BotTrigger]
    /// Seconds the script may take; nil for a plan without one.
    public var scriptTimeout: Int?
    public var readFolders: [String]
    public var writeFolders: [String]
    public var docker = false
    public var report: String
    public var notify: Bool
    public var quietMinutes: Int
}

let botScriptTimeout = 60

// MARK: reading plan.json

public func botPlan(_ data: Data) throws(BotProblem) -> BotPlan {
    guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
        throw BotProblem("plan.json을 JSON 객체로 읽지 못했습니다.")
    }
    try onlyKeys(["when", "script", "readFolders", "writeFolders", "docker", "report", "notify", "quietMinutes"], in: object, of: "plan.json")
    guard let conditions = object["when"] as? [[String: Any]], !conditions.isEmpty else {
        throw BotProblem("when에는 실행 조건을 하나 이상 목록으로 적어야 합니다.")
    }
    var when: [BotTrigger] = []
    for condition in conditions { when.append(try trigger(condition)) }
    guard let report = object["report"] as? String, !report.trimmed.isEmpty else {
        throw BotProblem("report에는 보고서에 담을 것을 글로 적어야 합니다.")
    }
    return BotPlan(when: when, scriptTimeout: try scriptTimeout(object["script"]),
                   readFolders: try folders("readFolders", in: object), writeFolders: try folders("writeFolders", in: object),
                   docker: try flag("docker", in: object, default: false), report: report, notify: try flag("notify", in: object, default: true),
                   quietMinutes: try object["quietMinutes"].map { value throws(BotProblem) in
                       try whole(value, "quietMinutes", 0...10_080, "분")
                   } ?? 0)
}

private func onlyKeys(_ known: Set<String>, in object: [String: Any], of place: String) throws(BotProblem) {
    if let odd = object.keys.sorted().first(where: { !known.contains($0) }) {
        throw BotProblem("\(place)에 모르는 칸이 있습니다: \(odd). 쓸 수 있는 칸: \(known.sorted().joined(separator: ", "))")
    }
}

/// JSONSerialization gives a boolean as a number, which casts to `Int` as well.
private func bool(_ value: Any) -> Bool? {
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
    return n.boolValue
}

private func whole(_ value: Any, _ name: String, _ range: ClosedRange<Int>, _ unit: String) throws(BotProblem) -> Int {
    guard bool(value) == nil, let n = value as? Int, range.contains(n) else {
        throw BotProblem("\(name)에는 \(range.lowerBound)부터 \(range.upperBound)까지의 정수를 적어야 합니다(단위: \(unit)).")
    }
    return n
}

private func trigger(_ condition: [String: Any]) throws(BotProblem) -> BotTrigger {
    if let minutes = condition["everyMinutes"] {
        try onlyKeys(["everyMinutes"], in: condition, of: "몇 분마다 도는 when 조건")
        return .every(minutes: try whole(minutes, "everyMinutes", botMinutes, "분"))
    }
    try onlyKeys(["days", "time"], in: condition, of: "요일과 시각으로 정하는 when 조건")
    guard let names = condition["days"] as? [String], !names.isEmpty, case let days = names.compactMap(BotDay.init), days.count == names.count else {
        throw BotProblem("days에는 요일을 하나 이상 적어야 합니다: \(BotDay.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    guard let time = (condition["time"] as? String)?.wholeMatch(of: /([01][0-9]|2[0-3]):([0-5][0-9])/) else {
        throw BotProblem("time에는 00:00부터 23:59까지의 시각을 HH:MM으로 적어야 합니다.")
    }
    return .at(days: Set(days), hour: Int(time.1)!, minute: Int(time.2)!)
}

private func scriptTimeout(_ value: Any?) throws(BotProblem) -> Int? {
    guard let value, !(value is NSNull) else { return nil }
    if let on = bool(value) { return on ? botScriptTimeout : nil }
    return try whole(value, "script", 1...3600, "초")
}

private func flag(_ name: String, in object: [String: Any], default standard: Bool) throws(BotProblem) -> Bool {
    guard let value = object[name] else { return standard }
    guard let on = bool(value) else { throw BotProblem("\(name)에는 true나 false를 적어야 합니다.") }
    return on
}

/// Characters a permission rule of `claude` reads as a pattern or as its end: a folder with one would open another.
private let patternCharacters = CharacterSet(charactersIn: "*?[]{}()!\\\"").union(.controlCharacters)

private func folders(_ name: String, in object: [String: Any]) throws(BotProblem) -> [String] {
    guard let value = object[name] else { return [] }
    guard let paths = value as? [String] else { throw BotProblem("\(name)에는 폴더 경로의 목록을 적어야 합니다.") }
    for path in paths {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard path.hasPrefix("/"), !parts.contains(where: { ["", ".", ".."].contains($0) }),
              path.rangeOfCharacter(from: patternCharacters) == nil
        else {
            throw BotProblem("\(name)의 \(path): 절대 경로를 적어야 합니다. ~, .., 끝의 /, 괄호와 * ? ! \\ \" 는 쓸 수 없습니다.")
        }
    }
    return paths
}

/// The folders in the disk's spelling: two spellings of a Hangul name are equal here. A link is refused: what it leads to
/// can change after the approval. So is one that holds a folder of `closed`: a script that may write above a folder can put
/// another in its place. So is one inside: the sandbox keeps it closed, and the approved plan could not write there.
func botFolders(_ paths: [String], closed: [String] = []) throws(BotProblem) -> [String] {
    let closed = closed.map { realPath($0) ?? $0 }
    var out: [String] = []
    for path in paths {
        guard let real = realPath(path),
              (try? URL(fileURLWithPath: real).resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        else { throw BotProblem("폴더가 없습니다: \(path)") }
        guard real == path else { throw BotProblem("\(path)는 다른 폴더를 가리킵니다. 실제 경로를 적어야 합니다: \(real)") }
        guard !closed.contains(where: { isInside($0, real) || isInside(real, $0) }) else {
            throw BotProblem("\(path)는 앱의 승인 기록이나 bot의 폴더와 겹쳐 쓰기를 열 수 없습니다. 다른 폴더를 적어야 합니다.")
        }
        out.append(real)
    }
    return out
}

// MARK: when it runs

/// How far a run's start may drift from its time: the app looks every few seconds, and runs wait for one another.
let botSlack: TimeInterval = 60
/// How long after its day and time a run the Mac slept through is still worth making.
let botMissedLimit: TimeInterval = 12 * 3600

extension BotTrigger {
    /// Its times near `now`, in order: at least the last one within `botMissedLimit` and the next one.
    fileprivate func times(around now: Date, calendar: Calendar) -> [Date] {
        switch self {
        case .every(let minutes):
            // on the clock, not from the last run: the times stay the same whatever was missed or skipped
            let step = Double(minutes) * 60, last = (now.timeIntervalSince1970 / step).rounded(.down) * step
            return [last, last + step].map(Date.init(timeIntervalSince1970:))
        case .at(let days, let hour, let minute):
            let weekdays = Set(days.map(\.weekday)), today = calendar.startOfDay(for: now)
            return (-1...7).compactMap { offset in
                guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                      weekdays.contains(calendar.component(.weekday, from: day)) else { return nil }
                return calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day)
            }
        }
    }

    fileprivate var lateLimit: TimeInterval {
        switch self {
        case .every: botSlack
        case .at: botMissedLimit
        }
    }
}

extension BotPlan {
    /// The time that has come since `handled` and is still to be run for: of several, the latest.
    public func due(after handled: Date, now: Date, calendar: Calendar) -> Date? {
        when.compactMap { trigger in
            trigger.times(around: now, calendar: calendar)
                .last { $0 <= now && $0 > handled && now.timeIntervalSince($0) <= trigger.lateLimit }
        }.max()
    }

    public func next(after now: Date, calendar: Calendar = .current) -> Date? {
        when.compactMap { $0.times(around: now, calendar: calendar).first { $0 > now } }.min()
    }

    /// `runs` is oldest first.
    public func isQuiet(after runs: [BotRun], at now: Date) -> Bool {
        guard quietMinutes > 0, let last = runs.last(where: { $0.outcome == .report }) else { return false }
        return now < last.at.addingTimeInterval(Double(quietMinutes) * 60 - botSlack)
    }
}
