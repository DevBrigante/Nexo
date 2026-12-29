import Dispatch

/// What may block for as long as a disk or a program does, away from the queue of the terminals and from the threads of the
/// tasks.
actor SlowWork<Job: Hashable & Sendable, Answer: Sendable> {
    private typealias Waiters = [Int: CheckedContinuation<Answer, Never>]

    /// A job stays here until it ends, even if everyone gave up on it: a stuck disk then holds one thread, and not one per
    /// click.
    private struct Line {
        /// Who waits for the work going on.
        var current: Waiters
        /// Who waits for the one after it, and what that one is.
        var next: Waiters = [:]
        var nextWork: (@Sendable () -> Answer)?
    }

    private let queue: DispatchQueue
    private var lines: [Job: Line] = [:]
    private var lastWaiter = 0

    init(label: String) {
        queue = DispatchQueue(label: label, attributes: .concurrent)
    }

    /// The answer of `work`, or `late` past the timeout. Those that ask for a job already running wait for the same one. With
    /// `isFresh` they wait for the next one, which is a single one for all of them: the one going on may have looked before
    /// something changed.
    func perform(
        _ job: Job, within timeout: Duration, late: Answer, isFresh: Bool = false, _ work: @escaping @Sendable () -> Answer
    ) async -> Answer {
        lastWaiter += 1
        let waiter = lastWaiter
        let timer = Task {
            try? await Task.sleep(for: timeout)
            lines[job]?.current.removeValue(forKey: waiter)?.resume(returning: late)
            lines[job]?.next.removeValue(forKey: waiter)?.resume(returning: late)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            if lines[job] == nil {
                lines[job] = Line(current: [waiter: continuation])
                start(job, work)
            } else if isFresh {
                lines[job]?.next[waiter] = continuation
                lines[job]?.nextWork = work
            } else {
                lines[job]?.current[waiter] = continuation
            }
        }
    }

    private func start(_ job: Job, _ work: @escaping @Sendable () -> Answer) {
        queue.async {
            let answer = work()
            Task { await self.finish(job, answer) }
        }
    }

    private func finish(_ job: Job, _ answer: Answer) {
        guard let line = lines.removeValue(forKey: job) else { return }
        line.current.values.forEach { $0.resume(returning: answer) }
        guard !line.next.isEmpty, let work = line.nextWork else { return }
        lines[job] = Line(current: line.next)
        start(job, work)
    }
}
