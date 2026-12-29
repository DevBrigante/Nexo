import Dispatch

/// What may block for as long as a disk or a program does, away from the queue of the terminals and from the threads of the
/// tasks.
actor SlowWork<Job: Hashable & Sendable, Answer: Sendable> {
    private let queue: DispatchQueue
    /// Who waits for each job. A job stays here until it ends, even if everyone gave up on it: a stuck disk then holds one
    /// thread, and not one per click.
    private var waiting: [Job: [Int: CheckedContinuation<Answer, Never>]] = [:]
    private var lastWaiter = 0

    init(label: String) {
        queue = DispatchQueue(label: label, attributes: .concurrent)
    }

    /// The answer of `work`, or `late` past the timeout. Those that ask for a job already running wait for the same one.
    func perform(
        _ job: Job, within timeout: Duration, late: Answer, _ work: @escaping @Sendable () -> Answer
    ) async -> Answer {
        lastWaiter += 1
        let waiter = lastWaiter
        let timer = Task {
            try? await Task.sleep(for: timeout)
            waiting[job]?.removeValue(forKey: waiter)?.resume(returning: late)
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            let isRunning = waiting[job] != nil
            waiting[job, default: [:]][waiter] = continuation
            guard !isRunning else { return }
            queue.async {
                let answer = work()
                Task { await self.finish(job, answer) }
            }
        }
    }

    private func finish(_ job: Job, _ answer: Answer) {
        waiting.removeValue(forKey: job)?.values.forEach { $0.resume(returning: answer) }
    }
}
