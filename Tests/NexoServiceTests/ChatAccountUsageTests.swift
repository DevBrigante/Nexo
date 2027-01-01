import Foundation
@testable import NexoChat
import NexoChatStorage
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

@Suite(.timeLimit(.minutes(1))) struct ChatAccountUsageTests {
    private typealias Desk = ChatProbeDesk<String, [Int]>

    private final class Clock: Sendable {
        private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
        var now: Date { time.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { time.withLock { $0 += seconds } }

        private let onRead = Mutex<(@Sendable () -> Void)?>(nil)
        /// The next time that somebody looks at it, and only then.
        func whenRead(_ action: @escaping @Sendable () -> Void) { onRead.withLock { $0 = action } }
        func read() -> Date {
            onRead.withLock { action in
                defer { action = nil }
                return action
            }?()
            return now
        }
    }

    /// Answers only when the test says so.
    private final class Source: Sendable {
        private let state = Mutex((asked: 0, waiting: [CheckedContinuation<Result<[Int], ChatProbeProblem>, Never>]()))
        var asked: Int { state.withLock { $0.asked } }

        func ask() async -> Result<[Int], ChatProbeProblem> {
            await withCheckedContinuation { waiter in
                state.withLock { state in
                    state.asked += 1
                    state.waiting.append(waiter)
                }
            }
        }

        func answer(_ result: Result<[Int], ChatProbeProblem>) {
            state.withLock { state in
                defer { state.waiting = [] }
                return state.waiting
            }.forEach { $0.resume(returning: result) }
        }
    }

    private func desk(_ clock: Clock, timeout: Duration = .seconds(30)) -> Desk {
        Desk(policy: .init(timeout: timeout), now: { clock.now }) { values, _ in values.contains(0) ? nil : values }
    }

    // MARK: Time and who asks

    @Test func `an answer is good for five minutes, and is shown as old after that only if nothing newer comes`() async {
        let clock = Clock(), desk = desk(clock), readAt = clock.now
        #expect(await desk.read("a") { _ in .success([1]) } == .current([1], readAt: readAt))
        clock.advance(299)
        #expect(await desk.read("a") { _ in .success([2]) } == .current([1], readAt: readAt))
        clock.advance(1)
        #expect(await desk.read("a") { _ in .failure(.failed) } == .stale([1], readAt: readAt, because: .failed))
        // Nobody asks again right after it failed.
        #expect(await desk.read("a", refresh: true) { _ in .success([3]) } == .stale([1], readAt: readAt, because: .failed))
        clock.advance(10)
        #expect(await desk.read("a") { _ in .success([3]) } == .current([3], readAt: clock.now))
        clock.advance(86_400)
        #expect(await desk.read("a") { _ in .failure(.failed) } == .unavailable(.failed))
    }

    @Test func `who asks for a new one gets it, but not all the time`() async {
        let clock = Clock(), desk = desk(clock), readAt = clock.now
        _ = await desk.read("a") { _ in .success([1]) }
        #expect(await desk.read("a", refresh: true) { _ in .success([2]) } == .current([1], readAt: readAt))
        clock.advance(10)
        #expect(await desk.read("a", refresh: true) { _ in .success([2]) } == .current([2], readAt: clock.now))
        // A clock that went back proves nothing.
        clock.advance(-5)
        #expect(await desk.read("a") { _ in .success([3]) } == .current([3], readAt: clock.now))
    }

    @Test func `many that want to know ask once for each account`() async throws {
        let clock = Clock(), desk = desk(clock), source = Source(), other = Source()
        async let first = desk.read("a") { _ in await source.ask() }
        try #require(await waitUntil { source.asked == 1 })
        async let more = withTaskGroup(of: ChatProbeResult<[Int]>.self, returning: [ChatProbeResult<[Int]>].self) { tasks in
            for _ in 0..<10 { tasks.addTask { await desk.read("a", refresh: true) { _ in await source.ask() } } }
            return await tasks.reduce(into: []) { $0.append($1) }
        }
        async let another = desk.read("b") { _ in await other.ask() }
        try #require(await waitUntil { other.asked == 1 })
        other.answer(.success([9]))
        #expect(await another == .current([9], readAt: clock.now))
        // All of them are in line by the time that one more is: the desk takes one at a time.
        for _ in 0..<50 { _ = await desk.known("a", because: .failed) }
        source.answer(.success([1]))
        #expect(await first == .current([1], readAt: clock.now))
        #expect(await more == Array(repeating: .current([1], readAt: clock.now), count: 10))
        #expect(source.asked == 1)
    }

    @Test func `who is not signed in has nothing of before`() async {
        let clock = Clock(), desk = desk(clock)
        _ = await desk.read("a") { _ in .success([1]) }
        clock.advance(300)
        #expect(await desk.read("a") { _ in .failure(.signedOut) } == .unavailable(.signedOut))
        clock.advance(10)
        #expect(await desk.read("a") { _ in .failure(.failed) } == .unavailable(.failed))
    }

    @Test func `an answer that comes after the account changed is for nobody`() async throws {
        let clock = Clock(), desk = desk(clock), source = Source()
        async let reading = desk.read("a") { _ in await source.ask() }
        try #require(await waitUntil { source.asked == 1 })
        await desk.forget { $0 == "a" }
        #expect(await reading == .unavailable(.account(.unknown)))
        source.answer(.success([1]))
        #expect(await waitUntil { await desk.read("a") { _ in .success([2]) } == .current([2], readAt: clock.now) })
        #expect(await desk.known("a", because: .failed) == .stale([2], readAt: clock.now, because: .failed))
    }

    @Test func `a CLI that takes too long is a failure, and its answer comes too late`() async throws {
        let clock = Clock(), desk = desk(clock, timeout: .milliseconds(30)), source = Source()
        #expect(await desk.read("a") { _ in await source.ask() } == .unavailable(.failed))
        try #require(await waitUntil { source.asked == 1 })
        // Its process is still there. No other one starts.
        clock.advance(60)
        #expect(await desk.read("a") { _ in .success([2]) } == .unavailable(.failed))
        source.answer(.success([1]))
        #expect(await waitUntil {
            // The next one has the same little time. If it is late too, nobody asks again until later.
            clock.advance(10)
            guard case .current(let value, _) = await desk.read("a", { _ in .success([2]) }) else { return false }
            return value == [2]
        })
    }

    @Test func `a question that is stopped is over only when its process is gone`() async throws {
        let clock = Clock(), desk = desk(clock), source = Source(), other = Source()
        _ = await desk.read("a") { _ in .success([1]) }
        clock.advance(300)
        async let reading = desk.read("a") { _ in await source.ask() }
        async let another = desk.read("b") { _ in await other.ask() }
        try #require(await waitUntil { source.asked == 1 && other.asked == 1 })
        #expect(await !desk.stop(within: .milliseconds(30)) { $0 == "a" })
        #expect(await reading == .stale([1], readAt: clock.now - 300, because: .failed))
        async let isOver = desk.stop(within: .seconds(30)) { $0 == "a" }
        source.answer(.success([2]))
        #expect(await isOver)
        // It was not a failure: who asks now does not wait.
        #expect(await desk.read("a") { _ in .success([3]) } == .current([3], readAt: clock.now))
        other.answer(.success([9]))
        #expect(await another == .current([9], readAt: clock.now))
    }

    @Test func `a window that started again is not what it was`() async throws {
        let clock = Clock(), now = clock.now
        func window(_ id: String, _ seconds: TimeInterval?, used: Double = 10) throws -> ChatUsageWindow {
            try #require(ChatUsageWindow(id: id, kind: .other, usedPercent: used, resetsAt: seconds.map { now + $0 }))
        }
        var reading = ChatUsageReading([try window("a", 60), try window("b", 600), try window("c", nil)], at: now)
        #expect(reading.valid(at: now) == reading)
        #expect(reading.valid(at: now + 60)?.items.map(\.window.id) == ["b", "c"])
        reading.take(try window("b", 600, used: 20), at: now + 1)
        // One that is late does not take the place of a newer one.
        reading.take(try window("b", 600, used: 5), at: now)
        #expect(reading.items.map(\.window.usedPercent) == [10, 20, 10])
        #expect(ChatUsageReading([try window("a", 60)], at: now).valid(at: now + 61) == nil)
    }

    // MARK: With the CLI of an account

    private static let limits = #"{"rateLimits":{"limitName":null,"primary":{"usedPercent":25,"windowDurationMins":300,"resetsAt":4000000000}}}"#

    private func usage(_ scene: ChatScene, _ account: UUID, refresh: Bool = false) async throws -> ChatDTO.AccountUsage {
        let reply = try await scene.ask(.accountUsage(account, refresh: refresh))
        guard case .accountUsage(let usage) = reply else { throw ChatScene.Unexpected(reply: reply) }
        return usage
    }

    private func change(_ kind: ChatDTO.AccountChange.Kind, _ scene: ChatScene) async throws -> ChatDTO.Accounts {
        guard case .accounts(let before) = try await scene.ask(.accounts(nil)) else { throw CancellationError() }
        let reply = try await scene.ask(.accounts(.init(expecting: before.revision, kind: kind)))
        guard case .accounts(let after) = reply else { throw ChatScene.Unexpected(reply: reply) }
        return after
    }

    @Test func `one process answers for everybody, outside any folder, and ends`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true)), account = try await scene.account()
        scene.runtime.behave { $0.limits = Self.limits }
        async let one = usage(scene, account)
        async let other = usage(scene, account)
        let (first, second) = try await (one, other)
        #expect(first == second && first.freshness == .current && first.problem == nil && first.account == account)
        #expect(first.windows.map(\.usedPercent) == [25] && first.windows.map(\.kind) == [.fiveHours])
        let cli = try #require(scene.runtime.clis.first)
        #expect(scene.runtime.clis.count == 1 && cli.hasEnded && cli.prompts.isEmpty && cli.launch.directory == "/")
        #expect(cli.launch.environment["CODEX_HOME"] != nil && cli.launch.arguments.contains("features.hooks=false"))
        // Whose account it is stays in the CLI.
        #expect(!String(describing: first).contains(fakeEmail))
    }

    @Test func `each thing that may be wrong says which it is`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true)), account = try await scene.account()
        scene.runtime.behave { $0.account = #"{"account":null,"requiresOpenaiAuth":true}"# }
        #expect(try await usage(scene, account) == .init(account: account, freshness: .unavailable, problem: .signedOut))
        let other = try await scene.account()
        scene.runtime.behave { $0.account = #"{"account":{"type":"apiKey"}}"# }
        #expect(try await usage(scene, other).problem == .unsupported)
        let claude = try await scene.account(.claudeCode)
        #expect(try await usage(scene, claude).problem == .notAllowed)
        #expect(try await usage(scene, UUID()).problem == .accountUnavailable)
        let plain = try ChatScene(), unproven = try await plain.account()
        #expect(try await usage(plain, unproven).problem == .unsupported && plain.runtime.clis.isEmpty)
        let closed = try ChatScene(runtime: FakeChatRuntime(isProven: false)), none = try await closed.account()
        #expect(try await usage(closed, none).problem == .incompatibleVersion && closed.runtime.clis.isEmpty)
    }

    @Test func `an account that was turned off meanwhile hears nothing of its answer`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true)), account = try await scene.account()
        async let reading = usage(scene, account)
        try #require(await scene.until { scene.runtime.clis.first?.lines.contains { $0.contains("rateLimits") } == true })
        _ = try await change(.setEnabled(account, false), scene)
        #expect(try await reading.freshness == .unavailable)
        #expect(await scene.until { scene.runtime.clis.allSatisfy(\.hasEnded) })
        #expect(try await usage(scene, account).problem == .accountUnavailable)
    }

    @Test func `Claude Code is read only from its answers and only if the person lets it`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true)), account = try await scene.account(.claudeCode)
        let chat = try await scene.chat(.claudeCode, account: account)
        func say(_ cli: FakeChatCLI, _ used: Double) {
            cli.say(#"{"type":"rate_limit_event","session_id":"\#(cli.session)","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","utilization":\#(used),"resetsAt":4000000000}}"#)
            cli.say(#"{"type":"result","session_id":"\#(cli.session)","uuid":"r-\#(used)","subtype":"success","is_error":false,"result":""}"#)
        }
        let (_, first) = try await scene.send("Hello", to: chat)
        say(first, 0.25)
        try #require(await scene.until { first.hasEnded })
        #expect(try await change(.setUsageReading(account, true), scene).accounts.first { $0.id == account }?.readsUsage == true)
        // What was said before the person let it is not kept.
        #expect(try await usage(scene, account) == .init(account: account, freshness: .unavailable, problem: .notReadYet))
        try #require(try await scene.until { try await scene.state(chat) == .completed })
        let (_, second) = try await scene.send("Again", to: chat)
        say(second, 0.5)
        #expect(try await scene.until { try await usage(scene, account).windows.map(\.usedPercent) == [50] })
        #expect(scene.runtime.clis.count == 2)
        _ = try await change(.setUsageReading(account, false), scene)
        #expect(try await usage(scene, account) == .init(account: account, freshness: .unavailable, problem: .notAllowed))
    }

    @Test func `when the person let it be read is told by the same clock as what is said`() async throws {
        // Long before the clock of the computer.
        let clock = Clock()
        clock.advance(-800_000_000)
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true), now: { clock.read() })
        let account = try await scene.account(.claudeCode), chat = try await scene.chat(.claudeCode, account: account)
        _ = try await change(.setUsageReading(account, true), scene)
        clock.advance(1)
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.say(#"{"type":"rate_limit_event","session_id":"\#(cli.session)","rate_limit_info":{"status":"allowed","rateLimitType":"five_hour","utilization":0.5,"resetsAt":4000000000}}"#)
        #expect(try await scene.until { try await usage(scene, account).windows.map(\.usedPercent) == [50] })

        // The person takes it back while somebody is reading it.
        let hasLooked = Mutex(false), file = ChatSettingsFile(service: scene.service), id = account.uuidString.lowercased()
        clock.whenRead {
            Task { try await change(.setUsageReading(account, false), scene) }
            let end = ContinuousClock.now + .seconds(20)
            while file.read().value?.account(id)?.allowsStatusLine != false, ContinuousClock.now < end { usleep(2000) }
            hasLooked.withLock { $0 = true }
        }
        #expect(try await usage(scene, account) == .init(account: account, freshness: .unavailable, problem: .notAllowed))
        #expect(hasLooked.withLock { $0 })
    }

    // MARK: The end of the service

    @Test func `the end of the service leaves no question behind, running or in line`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true)), account = try await scene.account()
        let chat = try await scene.chat(account: account)
        async let reading = usage(scene, account)
        try #require(await scene.until { scene.runtime.clis.first?.lines.contains { $0.contains("rateLimits") } == true })
        async let skills = scene.ask(.skills(chat, refresh: false), on: FakeChatWindow())
        try #require(await scene.until { await ChatProfiles.forService(scene.service).askedFolders == [scene.folder.path] })
        await scene.desk.end()
        #expect(scene.runtime.clis.count == 1 && scene.runtime.clis.allSatisfy(\.hasEnded))
        #expect(try await reading.problem == .failed)
        #expect(try await skills == .skills(.init(freshness: .unavailable, problem: .failed)))
        #expect(scene.runtime.clis.count == 1)
    }

    @Test func `a CLI that takes long to leave is still there for whoever waits for its end`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true)), account = try await scene.account()
        scene.runtime.behave { $0.staysAfterStop = true }
        async let reading = usage(scene, account)
        try #require(await scene.until { scene.runtime.clis.first?.lines.contains { $0.contains("rateLimits") } == true })
        let cli = try #require(scene.runtime.clis.first), profiles = ChatProfiles.forService(scene.service)
        #expect(await !profiles.stopQuestions(within: .milliseconds(100)))
        #expect(try await reading.problem == .failed)
        #expect(!cli.hasEnded)
        cli.end()
        #expect(await profiles.stopQuestions(within: .seconds(30)))
        #expect(cli.hasEnded)
    }

    @Test func `a question that was on its way when the service closed starts no process`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true)), account = try await scene.account()
        scene.runtime.behave { $0.limits = Self.limits }
        let desk = scene.desk
        scene.runtime.whenLooking { _ = desk.close(seen: []) }
        #expect(try await usage(scene, account).problem == .failed)
        #expect(scene.runtime.clis.isEmpty)
    }

    @Test func `only Claude Code has something to be let`() async throws {
        let scene = try ChatScene(), account = try await scene.account()
        guard case .accounts(let accounts) = try await scene.ask(.accounts(nil)) else { throw CancellationError() }
        #expect(try await scene.ask(.accounts(.init(expecting: accounts.revision, kind: .setUsageReading(account, true)))) == .refused(.unsupported))
    }
}
