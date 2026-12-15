import Foundation

/// How long a test waits for something that should happen, in seconds. A wait ends as soon as it has: the limit only
/// ends a run in which it never does. It is long because on a loaded runner (CI, over a thousand tests sharing the
/// main actor and the threads) what takes a moment alone has taken more than a minute, and a test with a limit of
/// its own, 4 s to 90 s, then failed with nothing wrong in what it tests.
public let testPatience: TimeInterval = 600
