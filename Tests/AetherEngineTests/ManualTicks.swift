import Foundation
@testable import AetherEngine

/// The stream's feed looking only when the test says (`tick()`), on the stream's own queue as its
/// timer would; a stream's first look is its `start()`'s.
final class ManualTicks: FeedTicks, @unchecked Sendable {
    private let lock = NSLock()
    private var looking: (queue: DispatchQueue, look: @Sendable () -> Void)?

    func start(on queue: DispatchQueue, every: TimeInterval, _ look: @escaping @Sendable () -> Void) {
        lock.withLock { looking = (queue, look) }
    }

    func stop() { lock.withLock { looking = nil } }

    /// One look now, if the stream still looks.
    func tick() {
        guard let looking = lock.withLock({ looking }) else { return }
        looking.queue.sync(execute: looking.look)
    }

    var running: Bool { lock.withLock { looking != nil } }
}
