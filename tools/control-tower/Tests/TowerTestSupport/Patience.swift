import Foundation

/// How long a test waits for something that should happen, in seconds. A wait ends as soon as it has: the limit only
/// ends a run in which it never does. It is long because on a loaded runner (CI, over a thousand tests sharing the
/// main actor and the threads) what takes a moment alone has taken more than a minute, and a test with a limit of
/// its own, 4 s to 90 s, then failed with nothing wrong in what it tests. It is no longer than this because the CI
/// job is cut at 30 minutes (`timeout-minutes` in .github/workflows/ci.yml) and the tests start about 5 minutes into
/// it: a test that waits twice in vain, or runs to `testPatienceMinutes`, still fails by its name before the cut. The
/// whole run takes about 2 minutes there, so no wait in it is rightly longer than that.
public let testPatience: TimeInterval = 300

/// The whole-test limit of a test that waits `testPatience`, in minutes (`.timeLimit` takes whole minutes): two such
/// waits and some room. A test that waits for no condition keeps a short limit of its own.
public let testPatienceMinutes = Int(testPatience / 60) * 2 + 5
