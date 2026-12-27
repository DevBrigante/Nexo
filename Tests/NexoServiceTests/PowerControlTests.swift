import Foundation
import IOKit.ps
import IOKit.pwr_mgt
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import Testing

/// A Mac whose power the test decides. It starts on battery.
final class FakePower: PowerSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var isPluggedIn: Bool
    private var notify: (@Sendable (Bool) -> Void)?
    private var _active: Set<IOPMAssertionID> = []
    private var _requests = 0
    private var refusals: Int
    private var _changedAt = ContinuousClock.now

    init(pluggedIn: Bool = false, refusals: Int = 0) {
        isPluggedIn = pluggedIn
        self.refusals = refusals
    }

    /// How many assertions exist now.
    var active: Int { lock.withLock { _active.count } }
    /// How many times the service asked for one.
    var requests: Int { lock.withLock { _requests } }
    /// When the last one was created or released.
    var changedAt: ContinuousClock.Instant { lock.withLock { _changedAt } }

    func change(pluggedIn: Bool) {
        let notify = lock.withLock {
            isPluggedIn = pluggedIn
            return self.notify
        }
        notify?(pluggedIn)
    }

    func monitorSource(on queue: DispatchQueue, onChange: @escaping @Sendable (Bool) -> Void) {
        let deliver: @Sendable (Bool) -> Void = { isPluggedIn in queue.async { onChange(isPluggedIn) } }
        deliver(lock.withLock {
            notify = deliver
            return isPluggedIn
        })
    }

    func preventIdleSleep() -> IOPMAssertionID? {
        lock.withLock {
            _requests += 1
            if refusals > 0 {
                refusals -= 1
                return nil
            }
            _active.insert(IOPMAssertionID(_requests))
            _changedAt = .now
            return IOPMAssertionID(_requests)
        }
    }

    func allowIdleSleep(_ assertion: IOPMAssertionID) {
        lock.withLock {
            _active.remove(assertion)
            _changedAt = .now
        }
    }
}

@Suite(.timeLimit(.minutes(2))) struct PowerControlTests {
    private let factory = Factory()

    private func core(_ power: FakePower) -> ServiceCore {
        let factory = factory
        return ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .seconds(60), power: power
        ) { _, _, _, queue throws(NexoError) in factory.create(queue) }
    }

    /// Two more checks of a terminal that prints nothing: only the periodic one does that.
    private func checkedTwice(_ process: FakeProcess) async -> Bool {
        let before = process.checks
        return await waitUntil { process.checks >= before + 2 }
    }

    /// `serving` ends when the service has let go of the window.
    private func windowToClose(_ core: ServiceCore) throws -> (NexoClient, serving: Task<Void, Never>) {
        let (windowSide, serviceSide) = try socketPair()
        let serving = Task { await core.serve(Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)) }
        return (NexoClient(channel: Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)) { _ in }, serving)
    }

    @Test(arguments: [true, false])
    func `a silent program holds the Mac awake within 3 seconds, and its end lets go within 3`(withWindow: Bool) async throws {
        let power = FakePower(pluggedIn: true), core = core(power)
        let (client, serving) = try windowToClose(core)
        _ = try await open(client)
        if !withWindow {
            client.close()
            await serving.value
        }
        let process = factory.created[0]
        #expect(await checkedTwice(process))
        #expect(power.requests == 0)

        func delay(_ foreground: Foreground, _ active: Int) async throws -> Duration {
            let start = ContinuousClock.now
            process.inForeground = foreground
            try #require(await waitUntil { power.active == active })
            return power.changedAt - start
        }
        // As in the test of folder and program changes: the heavy tests can hold every thread for seconds.
        let deadline = ContinuousClock.now + .seconds(45)
        var held: Duration, released: Duration
        repeat {
            held = try await delay(.program(name: "sleep", agent: nil), 1)
            let requests = power.requests
            #expect(await checkedTwice(process))
            // The same one goes on: it is not created again at each check.
            #expect(power.requests == requests && power.active == 1)
            released = try await delay(.shell, 0)
        } while max(held, released) >= .seconds(3) && ContinuousClock.now < deadline
        #expect(held < .seconds(3))
        #expect(released < .seconds(3))
        client.close()
    }

    @Test func `two busy terminals share one assertion, which lasts until the last program ends`() async throws {
        let power = FakePower(pluggedIn: true)
        let (client, _) = try window(core(power))
        _ = try await open(client)
        _ = try await open(client)
        for process in factory.created { process.inForeground = .program(name: "sleep", agent: nil) }
        #expect(await waitUntil { power.active == 1 })
        #expect(await checkedTwice(factory.created[1]))
        factory.created[1].inForeground = .shell
        #expect(await checkedTwice(factory.created[1]))
        #expect(power.active == 1)
        #expect(power.requests == 1)
        factory.created[0].inForeground = .shell
        #expect(await waitUntil { power.active == 0 })
    }

    @Test(arguments: [true, false])
    func `on battery there is none, and plugging in brings back only what is still running`(withWindow: Bool) async throws {
        let power = FakePower(pluggedIn: true), core = core(power)
        let (client, serving) = try windowToClose(core)
        _ = try await open(client)
        let process = factory.created[0]
        process.inForeground = .program(name: "sleep", agent: nil)
        #expect(await waitUntil { power.active == 1 })
        if !withWindow {
            client.close()
            await serving.value
        }

        power.change(pluggedIn: false)
        #expect(await waitUntil { power.active == 0 })
        if withWindow { #expect(await checkedTwice(process)) } else { #expect(await waitUntil { await core.polling == nil }) }
        #expect(power.requests == 1)
        power.change(pluggedIn: true)
        #expect(await waitUntil { power.active == 1 })
        #expect(power.requests == 2)

        power.change(pluggedIn: false)
        #expect(await waitUntil { power.active == 0 })
        process.inForeground = .shell
        power.change(pluggedIn: true)
        #expect(await checkedTwice(process))
        #expect(power.requests == 2)
        client.close()
    }

    @Test func `the periodic check runs without a window only when plugged in and with a terminal`() async throws {
        let power = FakePower(), core = core(power)
        let (client, serving) = try windowToClose(core)
        _ = try await open(client)
        let process = factory.created[0]
        #expect(await checkedTwice(process)) // window, battery

        client.close()
        await serving.value
        #expect(await waitUntil { await core.polling == nil })
        let checks = process.checks
        // Longer than the interval between two checks.
        try await Task.sleep(for: .seconds(5))
        #expect(process.checks == checks) // no window, battery

        power.change(pluggedIn: true)
        #expect(await checkedTwice(process)) // no window, plugged in
        process.exit()
        #expect(await waitUntil { await core.polling == nil }) // no window, no terminal
    }

    @Test func `closing the terminal, the end of the shell and the shutdown let go without waiting for a check`() async throws {
        let power = FakePower(pluggedIn: true)
        let (client, inbox) = try window(core(power))
        func openBusy() async throws -> TerminalID {
            let id = try await open(client).id
            factory.created.last?.inForeground = .program(name: "sleep", agent: nil)
            try #require(await waitUntil {
                await inbox.events.contains { if case .changed(let state) = $0 { state.id == id } else { false } }
            })
            try #require(await waitUntil { power.active == 1 })
            return id
        }

        let first = try await openBusy(), second = try await openBusy()
        _ = try await client.request(.close(first, evenIfRunning: true), as: CloseResult.self)
        #expect(power.active == 1)
        _ = try await client.request(.close(second, evenIfRunning: true), as: CloseResult.self)
        #expect(power.active == 0)

        let third = try await openBusy()
        factory.created.last?.exit()
        #expect(await waitUntil { await inbox.events.contains(.ended(third)) })
        #expect(power.active == 0)

        _ = try await openBusy()
        _ = try await client.request(.shutdownService, as: Done.self)
        #expect(power.active == 0)
    }

    @Test func `a program without a name counts, and a reading that fails is corrected by the next`() async throws {
        let power = FakePower(pluggedIn: true)
        let (client, _) = try window(core(power))
        _ = try await open(client)
        let process = factory.created[0]
        process.inForeground = .unknown
        #expect(await waitUntil { power.active == 1 })
        process.failNextCheck()
        #expect(await waitUntil { power.requests == 2 && power.active == 1 })
    }

    @Test func `a refusal of the system is tried again, and the window hears nothing about it`() async throws {
        let power = FakePower(pluggedIn: true, refusals: 1)
        let (client, inbox) = try window(core(power))
        let busy = try await open(client), other = try await open(client)
        factory.created[0].inForeground = .program(name: "sleep", agent: nil)
        factory.created[1].emit("ok")
        #expect(await waitUntil { power.active == 1 })
        #expect(power.requests == 2)
        #expect(await waitUntil { await inbox.text[other.id]?.contains("ok") == true })
        var expected = busy
        expected.program = "sleep"
        #expect(await inbox.events == [.changed(expected)])
        #expect(try await client.request(.list, as: Session.self).terminals.count == 2)
    }

    @Test func `only a Mac with every source on AC is plugged in`() {
        func source(_ type: String, _ state: String) -> [String: Any] {
            [kIOPSTypeKey: type, kIOPSPowerSourceStateKey: state]
        }
        let battery = kIOPSInternalBatteryType, ups = kIOPSUPSType
        #expect(MacPower.isPluggedIn([])) // no battery
        #expect(MacPower.isPluggedIn([source(battery, "AC Power")]))
        #expect(MacPower.isPluggedIn([source(ups, "AC Power")]))
        #expect(!MacPower.isPluggedIn([source(battery, "Battery Power")]))
        #expect(!MacPower.isPluggedIn([source(ups, "Battery Power")]))
        #expect(!MacPower.isPluggedIn([source(battery, "AC Power"), source(ups, "Battery Power")]))
        #expect(!MacPower.isPluggedIn(nil))
        #expect(!MacPower.isPluggedIn([[:]]))
    }
}

/// With the shell of macOS, and the power still simulated.
@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: hasPTY, "the system refused to open a PTY"))
struct PowerWithRealShellTests {
    private let power = FakePower(pluggedIn: true)
    private let core: ServiceCore

    init() {
        var shell = UserShell.fromAccount()
        shell.path = "/bin/zsh"
        shell.options = ["-f"]
        core = ServiceCore(shell: { [shell] in shell }, power: power)
    }

    private func end(_ id: TerminalID, _ session: Connection) async throws {
        _ = try await session.client.request(.close(id, evenIfRunning: true), as: CloseResult.self)
        session.client.close()
    }

    @Test func `the second program of a line holds the Mac awake after the window closed`() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "nexo-power-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let first = Connection(try connect(core))
        let state = try await open(first.client)
        first.sendInput(state.id, "sleep 4; /bin/sh -c 'echo $$ > \"$0\"; exec sleep 600' '\(file.path)'\n")
        try #require(await waitUntil { power.active == 1 })
        first.client.close()

        func second() -> pid_t? {
            (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        try #require(await waitUntil { second() != nil })
        let program = try #require(second())
        // Whatever happened between the two programs is corrected by the next check, and then nothing changes.
        try await Task.sleep(for: .seconds(3))
        #expect(power.active == 1)
        let requests = power.requests
        try await Task.sleep(for: .seconds(3))
        #expect(power.active == 1 && power.requests == requests)

        kill(program, SIGTERM)
        #expect(await waitUntil { power.active == 0 })
        let next = Connection(try connect(core))
        #expect(try await next.client.request(.list, as: Session.self).terminals.map(\.pid) == [state.pid])
        try await end(state.id, next)
    }

    @Test func `a job in the background or suspended does not count`() async throws {
        let session = Connection(try connect(core))
        let id = try await open(session.client).id
        session.sendInput(id, "sleep 600 &\n")
        session.sendInput(id, "echo laun''ched\n")
        try #require(await session.saw(id, "launched"))
        try await Task.sleep(for: .seconds(3))
        #expect(power.active == 0)

        session.sendInput(id, "sleep 601\n")
        #expect(await waitUntil { power.active == 1 })
        session.sendInput(id, "\u{1A}")
        #expect(await waitUntil { power.active == 0 })
        session.sendInput(id, "fg\n")
        #expect(await waitUntil { power.active == 1 })
        session.sendInput(id, "\u{03}")
        #expect(await waitUntil { power.active == 0 })
        try await end(id, session)
    }
}

/// What macOS lists for a process, the same as `pmset -g assertions`.
private struct SystemAssertion: Equatable {
    var type: String?
    var name: String?

    static let ours = SystemAssertion(type: "PreventUserIdleSystemSleep", name: "Nexo: programa em uso no terminal")

    /// `nil` when the system refuses.
    static func list(of pid: pid_t) -> [SystemAssertion]? {
        var list: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&list) == kIOReturnSuccess else { return nil }
        let processes = list?.takeRetainedValue() as? [Int: [[String: Any]]] ?? [:]
        return (processes[Int(pid)] ?? []).map {
            SystemAssertion(type: $0[kIOPMAssertionTypeKey] as? String, name: $0[kIOPMAssertionNameKey] as? String)
        }
    }

    static let isSupported: Bool = {
        guard let assertion = MacPower().preventIdleSleep() else { return false }
        defer { MacPower().allowIdleSleep(assertion) }
        return list(of: getpid())?.isEmpty == false
    }()
}

/// With the power management of macOS, and the source informed as plugged in.
@Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: SystemAssertion.isSupported, "the system refused the assertion"))
struct MacPowerTests {
    @Test func `macOS lists a single assertion with the fixed name, and none after it is released`() {
        let control = PowerControl(system: MacPower())
        control.isPluggedIn = true
        control.update(isBusy: true)
        control.update(isBusy: true)
        #expect(SystemAssertion.list(of: getpid()) == [.ours])
        control.update(isBusy: false)
        #expect(SystemAssertion.list(of: getpid()) == [])
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"))
    func `the service has a single assertion for two terminals, and none is left when it is killed`() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "nexo-power-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let (windowSide, serviceSide) = try socketPair()
        let service = try RealService(channels: [serviceSide], options: ["--plugged-in"])
        let session = Connection(windowSide)
        var ids: [TerminalID] = []
        for name in ["projeto-a", "projeto-b"] {
            let folder = base.appending(path: name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            ids.append(TerminalID())
            _ = try await session.client.request(
                .open(id: ids.last!, folder: folder.path, expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
            )
        }
        func run() async throws {
            for id in ids { session.sendInput(id, "sleep 600\n") }
            try #require(await waitUntil {
                try await session.client.request(.list, as: Session.self).terminals.map(\.program) == ["sleep", "sleep"]
            })
            #expect(await waitUntil(.seconds(3)) { SystemAssertion.list(of: service.pid) == [.ours] })
        }

        try await run()
        for id in ids { session.sendInput(id, "\u{03}") }
        #expect(await waitUntil(.seconds(3)) { SystemAssertion.list(of: service.pid) == [] })

        try await run()
        kill(service.pid, SIGKILL)
        #expect(await waitUntil(.seconds(3)) { SystemAssertion.list(of: service.pid) == [] })
        session.client.close()
    }
}
