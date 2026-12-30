import Foundation
import Synchronization

/// Only goes on when the test says so.
public final class ManualClock: Clock {
    public typealias Duration = Swift.Duration

    public struct Instant: InstantProtocol {
        public typealias Duration = Swift.Duration
        var time: Duration
        public func advanced(by duration: Duration) -> Instant { Instant(time: time + duration) }
        public func duration(to other: Instant) -> Duration { other.time - time }
        public static func < (a: Instant, b: Instant) -> Bool { a.time < b.time }
    }

    private struct State {
        var now = Instant(time: .zero)
        var sleepers: [UUID: (deadline: Instant, wake: AsyncStream<Void>.Continuation)] = [:]
    }

    private let state = Mutex(State())
    public var now: Instant { state.withLock { $0.now } }
    public var minimumResolution: Duration { .zero }
    /// How long each one that sleeps still has to wait.
    public var waits: [Duration] {
        state.withLock { state in state.sleepers.values.map { state.now.duration(to: $0.deadline) }.sorted() }
    }

    private let wakes: Bool

    /// Without `wakes`, who sleeps only stops when it is cancelled, also past its deadline, and the time alone goes on.
    public init(wakes: Bool = true) { self.wakes = wakes }

    public func advance(by duration: Duration) {
        state.withLock { state in
            state.now = state.now.advanced(by: duration)
            guard wakes else { return }
            for (id, sleeper) in state.sleepers where sleeper.deadline <= state.now {
                state.sleepers[id] = nil
                sleeper.wake.finish()
            }
        }
    }

    public func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID(), (sleep, wake) = AsyncStream.makeStream(of: Void.self)
        state.withLock { state in
            if wakes, deadline <= state.now { wake.finish() } else { state.sleepers[id] = (deadline, wake) }
        }
        // Also ends when the task is cancelled.
        for await _ in sleep {}
        state.withLock { $0.sleepers[id] = nil }
        try Task.checkCancellation()
    }
}
