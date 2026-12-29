import Foundation
import Synchronization

/// Readings that may block. Each key has a thread of its own, which goes through one reading at a time, so a stuck disk never
/// holds more than one for each.
///
/// The answer always comes from a reading that starts after the request. The one going on may have looked before something
/// changed, and is not for those who ask later.
final class FreshReadings<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private enum Step: Sendable {
        /// The reading before this one still has the disk.
        case behind
        case started, late(turn: Int), ended(Value)
    }

    private struct Waiter: Sendable {
        let step: AsyncStream<Step>.Continuation
        let read: @Sendable () -> Value
    }

    private struct Line: Sendable {
        /// Who gets the next reading.
        var waiting: [UUID: Waiter] = [:]
        var isReading = false
    }

    private let queue: DispatchQueue
    private let lines = Mutex<[Key: Line]>([:])

    init(queue: DispatchQueue) { self.queue = queue }

    /// `nil` past the limit, which is for the disk: on a busy Mac a thread may take long to come, and that says nothing about
    /// the folder. Nor does the time the Mac slept. The same key always comes with the same `read`.
    ///
    /// With `earlierLimit`, that is how long the reading before this one may take, and `limit` starts again with this one.
    /// Otherwise `limit` is for both.
    func read(
        _ key: Key, within limit: Duration, afterEarlier earlierLimit: Duration? = nil,
        _ read: @escaping @Sendable () -> Value
    ) async -> Value? {
        let id = UUID(), (steps, step) = AsyncStream.makeStream(of: Step.self)
        wait(for: key, id, Waiter(step: step, read: read))
        var timer: Task<Void, Never>?, turn = 0
        defer {
            timer?.cancel()
            lines.withLock { _ = $0[key]?.waiting.removeValue(forKey: id) }
        }
        func startTimer(_ limit: Duration) {
            timer?.cancel()
            turn += 1
            timer = Task { [turn] in
                try? await Task.sleep(for: limit, clock: .suspending)
                step.yield(.late(turn: turn))
            }
        }
        for await next in steps {
            switch next {
            case .ended(let value): return value
            case .behind: startTimer(earlierLimit ?? limit)
            case .started: if timer == nil || earlierLimit != nil { startTimer(limit) }
            // The time for the reading before may end just as this one starts, and then it no longer counts.
            case .late(let late): if late == turn { return nil }
            }
        }
        return nil
    }

    /// How many wait for the next reading of this key.
    func count(waitingFor key: Key) -> Int { lines.withLock { $0[key]?.waiting.count ?? 0 } }

    private func wait(for key: Key, _ id: UUID, _ waiter: Waiter) {
        let isNew = lines.withLock { lines in
            let isNew = lines[key] == nil
            lines[key, default: Line()].waiting[id] = waiter
            // Whoever waits for the reading before this one is already waiting for the disk.
            if lines[key]?.isReading == true { waiter.step.yield(.behind) }
            return isNew
        }
        guard isNew else { return }
        queue.async { [self] in
            while let waiting = startReading(key), let first = waiting.first {
                waiting.forEach { $0.step.yield(.started) }
                let value = first.read()
                waiting.forEach { $0.step.yield(.ended(value)) }
            }
        }
    }

    /// Who the reading is for. With nobody left, the key no longer needs its thread.
    private func startReading(_ key: Key) -> [Waiter]? {
        lines.withLock { lines in
            guard let waiting = lines[key]?.waiting, !waiting.isEmpty else {
                lines[key] = nil
                return nil
            }
            lines[key] = Line(isReading: true)
            return Array(waiting.values)
        }
    }
}
