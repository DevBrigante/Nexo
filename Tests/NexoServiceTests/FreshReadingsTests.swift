import Dispatch
@testable import NexoService
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(2))) struct FreshReadingsTests {
    /// Each reading answers with its number. The first one, or as many as `hold` says, stays until the test lets it go.
    private final class Disk: Sendable {
        let readings = FreshReadings<String, Int>(queue: DispatchQueue(label: "nexo.test-readings", attributes: .concurrent))
        private let count = Mutex(0)
        private let held = Mutex(1)
        private let gate = DispatchSemaphore(value: 0)

        var started: Int { count.withLock { $0 } }
        func hold(first count: Int) { held.withLock { $0 = count } }
        /// Lets one go.
        func release() { gate.signal() }

        func read(within limit: Duration = .seconds(60), afterEarlier earlierLimit: Duration? = nil) async -> Int? {
            await readings.read("a", within: limit, afterEarlier: earlierLimit) { [self] in
                let number = count.withLock { value in
                    value += 1
                    return value
                }
                if number <= held.withLock({ $0 }) { gate.wait() }
                return number
            }
        }
    }

    private let disk = Disk()

    /// The one that the others come after.
    private func startFirst() async throws -> Task<Int?, Never> {
        let first = Task { [disk] in await disk.read() }
        try #require(await waitUntil { disk.started == 1 })
        return first
    }

    @Test func `all who come during a reading share the next one`() async throws {
        defer { disk.release() }
        let first = try await startFirst()
        let others = (0..<20).map { _ in Task { [disk] in await disk.read() } }
        try #require(await waitUntil { disk.readings.count(waitingFor: "a") == 20 })
        #expect(disk.started == 1)
        disk.release()
        #expect(await first.value == 1)
        for other in others { #expect(await other.value == 2) }
        #expect(disk.started == 2)
    }

    /// With `isStuck`, the second reading does not end either. The time for the one before is longer than the whole test may
    /// take, so only its own can end the wait.
    @Test(arguments: [false, true])
    func `the time of a reading does not count the wait for the one before`(isStuck: Bool) async throws {
        disk.hold(first: 2)
        defer { for _ in 0..<2 { disk.release() } }
        let first = try await startFirst()
        let second = Task { [disk] in await disk.read(within: .seconds(3), afterEarlier: .seconds(600)) }
        try #require(await waitUntil { disk.readings.count(waitingFor: "a") == 1 })
        // Longer than the time of its own reading.
        #expect(await !waitUntil(.seconds(4)) { disk.readings.count(waitingFor: "a") == 0 })
        let clock = SuspendingClock(), start = clock.now
        disk.release()
        #expect(await first.value == 1)
        if !isStuck { disk.release() }
        #expect(await second.value == (isStuck ? nil : 2))
        if isStuck { #expect(clock.now - start >= .seconds(3)) }
        #expect(disk.started == 2)
    }

    @Test(arguments: [true, false])
    func `the wait for the one before has an end`(hasOwnTime: Bool) async throws {
        defer { disk.release() }
        let first = try await startFirst(), short = Duration.milliseconds(100)
        let late = await hasOwnTime ? disk.read(within: .seconds(60), afterEarlier: short) : disk.read(within: short)
        #expect(late == nil && disk.started == 1)
        disk.release()
        #expect(await first.value == 1)
    }
}
