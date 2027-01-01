import Foundation
import NexoChat
import NexoProcess
import Synchronization

/// Why there is nothing newer to tell of what a CLI was asked.
enum ChatProbeProblem: Error, Equatable, Sendable {
    /// This version, or this kind of account, does not tell it.
    case unsupported
    /// The person did not let it be read.
    case notAllowed
    /// It only comes with the next answer of a chat.
    case notReadYet
    case signedOut
    case failed
    case account(ChatAccountState)
}

enum ChatProbeResult<Value: Equatable & Sendable>: Equatable, Sendable {
    case current(Value, readAt: Date)
    /// It was true at `readAt`.
    case stale(Value, readAt: Date, because: ChatProbeProblem)
    case unavailable(ChatProbeProblem)
}

/// Keeps what the CLIs answer, so that each one is asked once however many want to know, and not all the time.
actor ChatProbeDesk<Slot: Hashable & Sendable, Value: Equatable & Sendable> {
    typealias Reading = ChatProbeResult<Value>
    typealias Probe = @Sendable (ContinuousClock.Instant) async -> Result<Value, ChatProbeProblem>

    struct Policy: Sendable {
        /// For as long as an answer is taken for what is true now.
        var lifetime: TimeInterval = 300
        /// For as long as it is shown as something of before.
        var retention: TimeInterval = 86_400
        /// Between two questions, also when the person asks for a new one and when the last one failed.
        var interval: TimeInterval = 10
        var timeout = Duration.seconds(15)
    }

    private struct Kept {
        var value: Value
        var readAt: Date
    }

    private struct Flight {
        let id: UUID
        let work: ChatCLIWork
        var waiters: [CheckedContinuation<Reading, Never>]
        /// Nobody waits for it anymore, and nothing that it says is true. Its process may still be there.
        var isStopped = false
    }

    private let policy: Policy
    private let now: @Sendable () -> Date
    /// What is still true of a value by then. `nil` when nothing is.
    private let prune: @Sendable (Value, Date) -> Value?
    private var kept: [Slot: Kept] = [:]
    private var failures: [Slot: (problem: ChatProbeProblem, at: Date)] = [:]
    private var flights: [Slot: Flight] = [:]
    /// Who waits for the process of a question to be gone.
    private var watchers: [UUID: (flight: UUID, waiter: CheckedContinuation<Bool, Never>)] = [:]

    init(
        policy: Policy = Policy(), now: @escaping @Sendable () -> Date = { Date() },
        prune: @escaping @Sendable (Value, Date) -> Value? = { value, _ in value }
    ) {
        self.policy = policy
        self.now = now
        self.prune = prune
    }

    func read(_ slot: Slot, refresh: Bool = false, _ probe: @escaping Probe) async -> Reading {
        if let flight = flights[slot] {
            guard !flight.isStopped, flight.waiters.count < 32 else { return known(slot, because: .failed) }
            return await withCheckedContinuation { flights[slot]?.waiters.append($0) }
        }
        if let failure = failures[slot], isRecent(failure.at, policy.interval) { return known(slot, because: failure.problem) }
        if let found = kept[slot], isRecent(found.readAt, refresh ? policy.interval : policy.lifetime),
           prune(found.value, now()) == found.value { return .current(found.value, readAt: found.readAt) }
        guard flights.count < 8 else { return known(slot, because: .failed) }
        return await withCheckedContinuation { waiter in
            let id = UUID()
            let work = ChatCLIWork(
                timeout: policy.timeout, request: probe, finished: { await self.finished(slot, id, $0) },
                expired: { await self.stop(slot, id, because: .failed) }
            )
            flights[slot] = Flight(id: id, work: work, waiters: [waiter])
        }
    }

    /// Without asking. `because` is for when what is here is not of now.
    func known(_ slot: Slot, because problem: ChatProbeProblem) -> Reading {
        guard let found = kept[slot], isRecent(found.readAt, policy.retention), let value = prune(found.value, now()) else {
            kept[slot] = nil
            return .unavailable(problem)
        }
        return .stale(value, readAt: found.readAt, because: problem)
    }

    /// Of what the CLI says by itself.
    func observed(_ slot: Slot) -> Reading {
        let reading = known(slot, because: .notReadYet)
        guard case .stale(let value, let readAt, _) = reading, isRecent(readAt, policy.lifetime) else { return reading }
        return .current(value, readAt: readAt)
    }

    func observe(_ slot: Slot, at date: Date, _ change: @Sendable (Value?) -> Value) {
        // Two of them may come here in another order.
        let old = kept[slot]
        makeRoom(for: slot)
        kept[slot] = Kept(value: change(old?.value), readAt: max(date, old?.readAt ?? date))
        failures[slot] = nil
    }

    /// Nothing of them is true anymore, nor what somebody is asking right now.
    func forget(where isGone: @Sendable (Slot) -> Bool) {
        kept = kept.filter { !isGone($0.key) }
        failures = failures.filter { !isGone($0.key) }
        for (slot, flight) in flights where isGone(slot) { stop(slot, flight.id, because: .account(.unknown)) }
    }

    /// What is being asked now, also when nobody waits for it anymore.
    var asked: [Slot] { Array(flights.keys) }

    /// Nobody gets an answer to these, and what was known stays. Returns once their processes are gone. False when one of them stays
    /// for longer than `limit`.
    func stop(within limit: Duration, where isGone: @Sendable (Slot) -> Bool) async -> Bool {
        let leaving = flights.filter { isGone($0.key) }, deadline = SuspendingClock.now + limit
        for (slot, flight) in leaving { leave(slot, flight.id, known(slot, because: .failed)) }
        for flight in leaving.values where await !isOver(flight.id, by: deadline) { return false }
        return true
    }

    private func isOver(_ id: UUID, by deadline: SuspendingClock.Instant) async -> Bool {
        guard flights.values.contains(where: { $0.id == id }) else { return true }
        let watcher = UUID()
        let limit = Task {
            guard (try? await Task.sleep(until: deadline, clock: .suspending)) != nil else { return }
            watchers.removeValue(forKey: watcher)?.waiter.resume(returning: false)
        }
        defer { limit.cancel() }
        return await withCheckedContinuation { watchers[watcher] = (id, $0) }
    }

    /// A clock that went back says nothing.
    private func isRecent(_ date: Date, _ time: TimeInterval) -> Bool { (0..<time).contains(now().timeIntervalSince(date)) }

    private func finished(_ slot: Slot, _ id: UUID, _ reply: Result<Value, ChatProbeProblem>?) {
        guard let flight = flights[slot], flight.id == id else { return }
        flights[slot] = nil
        flight.work.cancel()
        for (watcher, waiting) in watchers where waiting.flight == id {
            watchers[watcher] = nil
            waiting.waiter.resume(returning: true)
        }
        guard !flight.isStopped else { return }
        let reading: Reading, date = now()
        switch reply {
        case .success(let value):
            failures[slot] = nil
            makeRoom(for: slot)
            kept[slot] = Kept(value: value, readAt: date)
            reading = .current(value, readAt: date)
        case .failure(let problem):
            reading = failed(slot, problem)
        case nil: reading = failed(slot, .failed)
        }
        flight.waiters.forEach { $0.resume(returning: reading) }
    }

    private func failed(_ slot: Slot, _ problem: ChatProbeProblem) -> Reading {
        failures = failures.filter { isRecent($0.value.at, policy.interval) }
        failures[slot] = (problem, now())
        // Only a doubt leaves what was known before. The rest says that it is not true.
        if problem != .failed { kept[slot] = nil }
        return known(slot, because: problem)
    }

    private func stop(_ slot: Slot, _ id: UUID, because problem: ChatProbeProblem) {
        guard let flight = flights[slot], flight.id == id, !flight.isStopped else { return }
        leave(slot, id, problem == .failed ? failed(slot, problem) : .unavailable(problem))
    }

    private func leave(_ slot: Slot, _ id: UUID, _ reading: Reading) {
        guard var flight = flights[slot], flight.id == id, !flight.isStopped else { return }
        let waiters = flight.waiters
        flight.waiters = []
        flight.isStopped = true
        flights[slot] = flight
        flight.work.cancel()
        waiters.forEach { $0.resume(returning: reading) }
    }

    private func makeRoom(for slot: Slot) {
        guard kept[slot] == nil, kept.count >= 64, let oldest = kept.min(by: { $0.value.readAt < $1.value.readAt })?.key else { return }
        kept[oldest] = nil
    }
}

/// The windows of an account, each with when it was read: Claude Code tells of one at a time.
struct ChatUsageReading: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let window: ChatUsageWindow
        let readAt: Date
    }

    private(set) var items: [Item]

    init(_ windows: [ChatUsageWindow], at date: Date) { items = windows.map { Item(window: $0, readAt: date) } }

    mutating func take(_ window: ChatUsageWindow, at date: Date) {
        guard let place = items.firstIndex(where: { $0.window.id == window.id }) else {
            if items.count < 32 { items.append(Item(window: window, readAt: date)) }
            return
        }
        if items[place].readAt <= date { items[place] = Item(window: window, readAt: date) }
    }

    /// Without the windows that started again since then: what was used of them is another number, which nobody said.
    func valid(at date: Date) -> Self? {
        var valid = self
        valid.items.removeAll { $0.window.resetsAt.map { $0 <= date } ?? false }
        return valid.items.isEmpty ? nil : valid
    }
}

/// How much of each account was used. The CLI is the one that knows: nothing here is added up, and asking spends nothing.
struct ChatAccountUsage: Sendable {
    struct Slot: Hashable, Sendable {
        let profile: ChatLaunchProfile
        let version: String
    }

    typealias Desk = ChatProbeDesk<Slot, ChatUsageReading>

    private let desk: Desk
    private let now: @Sendable () -> Date

    init(policy: Desk.Policy = .init(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
        desk = Desk(policy: policy, now: now) { $0.valid(at: $1) }
    }

    /// `isAllowed` is what the person said of this account.
    func read(
        _ slot: Slot, isProven: Bool, isAllowed: Bool, refresh: Bool, ask: @escaping @Sendable (ChatDiscovery, ContinuousClock.Instant) async -> ChatDiscovery.Answer
    ) async -> ChatProbeResult<ChatUsageReading> {
        guard isProven else { return .unavailable(.unsupported) }
        let provider = slot.profile.binding.provider
        guard provider != .claudeCode || isAllowed else { return .unavailable(.notAllowed) }
        guard let discovery = ChatDiscovery(provider: provider, question: .usage) else { return await desk.observed(slot) }
        return await desk.read(slot, refresh: refresh) { [now] deadline in
            switch await ask(discovery, deadline) {
            case .usage(let windows): .success(ChatUsageReading(windows, at: now()))
            case .signedOut: .failure(.signedOut)
            case .unsupported: .failure(.unsupported)
            case .skills, .failed: .failure(.failed)
            }
        }
    }

    func observe(_ window: ChatUsageWindow, _ slot: Slot, at date: Date) async {
        await desk.observe(slot, at: date) { old in
            var reading = old ?? ChatUsageReading([], at: date)
            reading.take(window, at: date)
            return reading
        }
    }

    func stop(within limit: Duration) async -> Bool { await desk.stop(within: limit) { _ in true } }

    func forget(account: UUID) async { await desk.forget { $0.profile.binding.accountID == account } }
}

/// Ends the process of a question from any thread, also when it is told to before there is one.
private final class ChatProbeStopper: Sendable {
    private let state = Mutex((transport: (any ChatTransport)?.none, isStopped: false, isCancelled: false))

    func own(_ transport: any ChatTransport) {
        if state.withLock({ state in
            state.transport = transport
            return state.isStopped
        }) { transport.stop() }
    }

    func stop() {
        state.withLock { state in
            state.isStopped = true
            return state.transport
        }?.stop()
    }

    func cancel() {
        state.withLock { $0.isCancelled = true }
        stop()
    }

    var isCancelled: Bool { state.withLock { $0.isCancelled } }
}

/// The processes that only answer a question. One at a time, so that the chats always have theirs.
actor ChatProbeLine {
    private var isTaken = false
    private var waiting: [(id: UUID, waiter: CheckedContinuation<Bool, Never>)] = []

    /// What `ask` says before the answer. It never has a conversation.
    private static let limit = 8 << 20

    /// False when it was cancelled while it waited. Then there is nothing to `leave`.
    private func enter() async -> Bool {
        guard isTaken else {
            isTaken = true
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if Task.isCancelled { waiter.resume(returning: false) } else { waiting.append((id, waiter)) }
            }
        } onCancel: {
            Task { await self.giveUp(id) }
        }
    }

    private func giveUp(_ id: UUID) {
        guard let place = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: place).waiter.resume(returning: false)
    }

    private func leave() {
        if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().waiter.resume(returning: true) }
    }

    /// Returns only when the process is gone. Whoever cancels it does not wait for more than that. `mayStart` is the last look before
    /// there is one: whoever closes that door and then cancels leaves none behind.
    func ask(
        _ discovery: ChatDiscovery, _ launch: ChatLaunch, in runtime: any ChatRuntime, mayStart: @Sendable () -> Bool
    ) async -> ChatDiscovery.Answer {
        guard await enter() else { return .failed }
        defer { leave() }
        guard !Task.isCancelled, mayStart() else { return .failed }
        return await Self.run(discovery, launch, runtime)
    }

    private static func run(_ discovery: ChatDiscovery, _ launch: ChatLaunch, _ runtime: any ChatRuntime) async -> ChatDiscovery.Answer {
        var discovery = discovery
        let inbox = ChatInbox(limit: limit), stopper = ChatProbeStopper()
        guard let outgoing = try? discovery.start(), let transport = try? runtime.start(launch, onEvent: { event in
            if !inbox.take(event) { stopper.stop() }
        }) else { return .failed }
        stopper.own(transport)
        // In a task that nobody cancels: whoever is cancelled hears that the events are over, with the process still there.
        let listening = Task { [discovery, outgoing] in
            var discovery = discovery, outgoing = outgoing
            var answer: ChatDiscovery.Answer?, exitCode: Int32?, written: UInt64 = 0, isWriting = false
            func write() {
                guard !isWriting, answer == nil, !outgoing.isEmpty else { return }
                let next = outgoing.removeFirst()
                written += 1
                isWriting = transport.send(next.last == 10 ? Data(next.dropLast()) : next, id: written) == .queued
                if !isWriting { stopper.stop() }
            }
            write()
            for await event in inbox.events {
                switch event {
                case .line(let line) where answer == nil:
                    let step = discovery.receive(line)
                    outgoing += step.writes
                    if let found = step.answer {
                        answer = found
                        stopper.stop()
                    }
                    write()
                case .inputWritten:
                    isWriting = false
                    write()
                case .exited(let code): exitCode = code
                // The one that is asked by its arguments answers with all that it said, and its exit code may come only after that.
                case .outputClosed where discovery.provider == .antigravity: break
                case .launchFailed, .outputFailed, .oversizedLine, .inputFailed, .outputClosed:
                    if answer == nil { answer = .failed }
                    stopper.stop()
                case .line, .unterminatedLine, .finished: break
                }
                inbox.handled(event)
            }
            return answer ?? (stopper.isCancelled || inbox.overflowed ? .failed : discovery.finished(exitCode: exitCode))
        }
        return await withTaskCancellationHandler { await listening.value } onCancel: { stopper.cancel() }
    }
}
