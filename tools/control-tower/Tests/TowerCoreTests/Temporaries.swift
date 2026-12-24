import Foundation
import os

/// Objects left to the autorelease pool, as Foundation's file reading leaves its buffers, and how many still live.
final class Temporaries: Sendable {
    private final class Object: NSObject {
        let ended: @Sendable () -> Void
        init(ended: @escaping @Sendable () -> Void) { self.ended = ended }
        deinit { ended() }
    }

    private let count = OSAllocatedUnfairLock(initialState: 0)

    var alive: Int { count.withLock { $0 } }

    func leaveOne() {
        count.withLock { $0 += 1 }
        _ = Unmanaged.passRetained(Object { [count] in count.withLock { $0 -= 1 } }).autorelease()
    }
}
