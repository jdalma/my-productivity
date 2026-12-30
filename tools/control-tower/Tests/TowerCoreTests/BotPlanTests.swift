import Foundation
import Testing
@testable import TowerCore

private func parse(_ json: String) throws(BotProblem) -> BotPlan { try botPlan(Data(json.utf8)) }

private func reason(_ json: String) -> String? {
    do throws(BotProblem) { _ = try parse(json); return nil } catch { return error.reason }
}

@Test func aFullPlanIsRead() throws {
    let plan = try parse("""
    {"when": [{"days": ["mon", "fri"], "time": "09:05"}, {"everyMinutes": 5}], "script": 90,
     "readFolders": ["/tmp/a"], "writeFolders": ["/tmp/b c"], "docker": true, "report": "머지된 PR", "notify": false, "quietMinutes": 60}
    """)
    #expect(plan == BotPlan(when: [.at(days: [.mon, .fri], hour: 9, minute: 5), .every(minutes: 5)], scriptTimeout: 90,
                            readFolders: ["/tmp/a"], writeFolders: ["/tmp/b c"], docker: true, report: "머지된 PR", notify: false, quietMinutes: 60))
}

@Test func whatAPlanLeavesOutHasTheDefaults() throws {
    let plan = try parse(#"{"when": [{"everyMinutes": 1}], "report": "x"}"#)
    #expect(plan == BotPlan(when: [.every(minutes: 1)], scriptTimeout: nil, readFolders: [], writeFolders: [], docker: false, report: "x",
                            notify: true, quietMinutes: 0))
    #expect(try parse(#"{"when": [{"everyMinutes": 1}], "report": "x", "script": true}"#).scriptTimeout == 60)
    #expect(try parse(#"{"when": [{"everyMinutes": 1}], "report": "x", "script": false}"#).scriptTimeout == nil)
    #expect(try parse(#"{"when": [{"everyMinutes": 1}], "report": "x", "script": null}"#).scriptTimeout == nil)
}

/// Each refusal names the field, so the bot can fix its draft from the reason alone.
@Test(arguments: [
    ("not json", "JSON"),
    ("[]", "JSON"),
    (#"{"report": "x"}"#, "when"),
    (#"{"when": [], "report": "x"}"#, "when"),
    (#"{"when": [{"days": [], "time": "09:00"}], "report": "x"}"#, "days"),
    (#"{"when": [{"days": ["월"], "time": "09:00"}], "report": "x"}"#, "days"),
    (#"{"when": [{"days": ["mon"], "time": "24:00"}], "report": "x"}"#, "time"),
    (#"{"when": [{"days": ["mon"], "time": "9시"}], "report": "x"}"#, "time"),
    (#"{"when": [{"days": ["mon"], "time": "09:00", "everyMinutes": 5}], "report": "x"}"#, "when"),
    (#"{"when": [{"everyMinutes": 0}], "report": "x"}"#, "everyMinutes"),
    (#"{"when": [{"everyMinutes": 1.5}], "report": "x"}"#, "everyMinutes"),
    (#"{"when": [{"everyMinutes": true}], "report": "x"}"#, "everyMinutes"),
    (#"{"when": [{"everyMinutes": 5}]}"#, "report"),
    (#"{"when": [{"everyMinutes": 5}], "report": " "}"#, "report"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "script": 0}"#, "script"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "script": "60"}"#, "script"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "notify": 1}"#, "notify"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "docker": "yes"}"#, "docker"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "quietMinutes": -1}"#, "quietMinutes"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "quietMinute": 60}"#, "quietMinute"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "readFolders": "/tmp"}"#, "readFolders"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "readFolders": ["docs"]}"#, "readFolders"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "readFolders": ["~/docs"]}"#, "readFolders"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "readFolders": ["/tmp/*"]}"#, "readFolders"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "writeFolders": ["/tmp/../etc"]}"#, "writeFolders"),
    (#"{"when": [{"everyMinutes": 5}], "report": "x", "writeFolders": ["/"]}"#, "writeFolders"),
])
func aWrongPlanIsRefusedWithTheFieldInTheReason(json: String, field: String) {
    let why = reason(json)
    #expect(why?.contains(field) == true, "\(json): \(why ?? "accepted")")
}

// MARK: when it runs

private func calendar(_ zone: String) -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: zone)!
    return c
}

private let seoul = calendar("Asia/Seoul")
private let newYork = calendar("America/New_York")

private func date(_ text: String, _ calendar: Calendar) -> Date {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = calendar
    f.timeZone = calendar.timeZone
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f.date(from: text)!
}

private func plan(_ when: BotTrigger...) -> BotPlan {
    BotPlan(when: when, scriptTimeout: nil, readFolders: [], writeFolders: [], report: "x", notify: true, quietMinutes: 0)
}

private let weekdaysAtNine = BotTrigger.at(days: [.mon, .tue, .wed, .thu, .fri], hour: 9, minute: 0)

// 2026-12-30 is a Wednesday
@Test func aDayAndTimeComesDueOnceAtItsTime() {
    let p = plan(weekdaysAtNine)
    let before = date("2026-12-30 08:59:59", seoul), nine = date("2026-12-30 09:00:00", seoul)
    let started = date("2026-12-29 12:00:00", seoul)
    #expect(p.due(after: started, now: before, calendar: seoul) == nil)
    #expect(p.due(after: started, now: nine, calendar: seoul) == nine)
    #expect(p.due(after: nine, now: nine.addingTimeInterval(5), calendar: seoul) == nil, "handled already")
    #expect(p.next(after: before, calendar: seoul) == nine)
    #expect(p.next(after: nine, calendar: seoul) == date("2026-12-31 09:00:00", seoul))
}

@Test func aDayNotListedIsPassedOver() {
    let p = plan(weekdaysAtNine)
    let friday = date("2027-01-01 09:00:00", seoul)
    #expect(p.next(after: friday, calendar: seoul) == date("2027-01-04 09:00:00", seoul))
    #expect(p.due(after: friday, now: date("2027-01-02 09:00:00", seoul), calendar: seoul) == nil)
}

@Test func aPlanApprovedAfterTodaysTimeDoesNotRunForIt() {
    let approved = date("2026-12-30 10:00:00", seoul)
    #expect(plan(weekdaysAtNine).due(after: approved, now: approved.addingTimeInterval(5), calendar: seoul) == nil)
}

@Test func aMissedDayAndTimeRunsOnceWithinTwelveHours() {
    let p = plan(weekdaysAtNine)
    let longAgo = date("2026-12-21 10:00:00", seoul), nine = date("2026-12-30 09:00:00", seoul)
    #expect(p.due(after: longAgo, now: date("2026-12-30 21:00:00", seoul), calendar: seoul) == nine, "only the latest of the missed ones")
    #expect(p.due(after: longAgo, now: date("2026-12-30 21:00:01", seoul), calendar: seoul) == nil)
}

@Test func aMissedEveningTimeRunsTheNextMorning() {
    let p = plan(.at(days: [.wed], hour: 23, minute: 30))
    #expect(p.due(after: date("2026-12-30 12:00:00", seoul), now: date("2026-12-31 08:00:00", seoul), calendar: seoul)
        == date("2026-12-30 23:30:00", seoul))
}

@Test func everyFewMinutesComesDueOnTheClockAndAMissedOneWaitsForTheNext() {
    let p = plan(.every(minutes: 5))
    let start = date("2026-12-30 10:01:00", seoul)
    #expect(p.next(after: start, calendar: seoul) == date("2026-12-30 10:05:00", seoul))
    #expect(p.due(after: start, now: date("2026-12-30 10:04:59", seoul), calendar: seoul) == nil)
    #expect(p.due(after: start, now: date("2026-12-30 10:05:04", seoul), calendar: seoul) == date("2026-12-30 10:05:00", seoul))
    #expect(p.due(after: start, now: date("2026-12-30 10:07:30", seoul), calendar: seoul) == nil, "woken at 10:07: it waits for 10:10")
    #expect(p.next(after: date("2026-12-30 10:07:30", seoul), calendar: seoul) == date("2026-12-30 10:10:00", seoul))
}

@Test func ofSeveralConditionsTheLatestDueAndTheNearestNextCount() {
    let p = plan(weekdaysAtNine, .every(minutes: 60))
    let start = date("2026-12-30 08:30:00", seoul)
    #expect(p.due(after: start, now: date("2026-12-30 09:00:03", seoul), calendar: seoul) == date("2026-12-30 09:00:00", seoul))
    #expect(p.next(after: date("2026-12-30 09:00:03", seoul), calendar: seoul) == date("2026-12-30 10:00:00", seoul))
}

/// New York, 2027-03-14: the clock goes from 02:00 to 03:00, so 02:30 is not a time of that day.
@Test func aTimeTheClockSkipsStillRunsThatDayOnce() throws {
    let p = plan(.at(days: Set(BotDay.allCases), hour: 2, minute: 30))
    let eve = date("2027-03-13 12:00:00", newYork)
    let due = try #require(p.next(after: eve, calendar: newYork))
    #expect(newYork.isDate(due, inSameDayAs: date("2027-03-14 12:00:00", newYork)))
    #expect(p.due(after: eve, now: due, calendar: newYork) == due)
    #expect(p.next(after: due, calendar: newYork) == date("2027-03-15 02:30:00", newYork))
}

/// New York, 2026-11-01: the clock goes from 02:00 back to 01:00, so 01:30 comes twice.
@Test func aTimeTheClockRepeatsRunsOnce() throws {
    let p = plan(.at(days: Set(BotDay.allCases), hour: 1, minute: 30))
    let first = try #require(p.next(after: date("2026-10-31 12:00:00", newYork), calendar: newYork))
    #expect(p.due(after: first, now: first.addingTimeInterval(3600), calendar: newYork) == nil, "the second 01:30")
    #expect(p.next(after: first, calendar: newYork) == date("2026-11-02 01:30:00", newYork))
}

@Test func theSameHourOfTheClockIsKeptAcrossTheChange() {
    let p = plan(weekdaysAtNine)
    #expect(p.next(after: date("2027-03-12 10:00:00", newYork), calendar: newYork) == date("2027-03-15 09:00:00", newYork))
}
