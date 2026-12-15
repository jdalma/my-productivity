import Foundation

/// How long a test waits for something that should happen, in seconds. A wait ends as soon as it has: the limit only
/// ends a run in which it never does. It is long because on a loaded runner (CI, over a thousand tests sharing the
/// main actor and the threads) what takes a moment alone has taken more than a minute, and a test with a limit of
/// its own, 4 s to 90 s, then failed with nothing wrong in what it tests.
public let testPatience: TimeInterval = 600

/// The whole-test limit of a test that waits `testPatience`, in minutes (`.timeLimit` takes whole minutes): two such
/// waits and some room.
public let testPatienceMinutes = Int(testPatience / 60) * 2 + 5
