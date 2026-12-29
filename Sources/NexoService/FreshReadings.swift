import Foundation
import Synchronization

/// Readings that may block. Each key has a thread of its own, which goes through one reading at a time, so a stuck disk never
/// holds more than one for each.
///
/// The answer always comes from a reading that starts after the request. The one going on may have looked before something
/// changed, and is not for those who ask later.
final class FreshReadings<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    private enum Step: Sendable {
        case started, ended(Value)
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
    func read(_ key: Key, within limit: Duration, _ read: @escaping @Sendable () -> Value) async -> Value? {
        let id = UUID(), (steps, step) = AsyncStream.makeStream(of: Step.self)
        wait(for: key, id, Waiter(step: step, read: read))
        var timer: Task<Void, Never>?
        defer {
            timer?.cancel()
            lines.withLock { _ = $0[key]?.waiting.removeValue(forKey: id) }
        }
        for await next in steps {
            switch next {
            case .ended(let value): return value
            case .started:
                guard timer == nil else { continue }
                timer = Task {
                    try? await Task.sleep(for: limit, clock: .suspending)
                    step.finish()
                }
            }
        }
        return nil
    }

    private func wait(for key: Key, _ id: UUID, _ waiter: Waiter) {
        let isNew = lines.withLock { lines in
            let isNew = lines[key] == nil
            lines[key, default: Line()].waiting[id] = waiter
            // Whoever waits for the reading before this one is already waiting for the disk.
            if lines[key]?.isReading == true { waiter.step.yield(.started) }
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
