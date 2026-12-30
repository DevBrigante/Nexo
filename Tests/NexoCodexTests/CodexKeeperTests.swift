import CNexoPosix
import Dispatch
import Foundation
@testable import NexoCodex
@testable import NexoProcess
import NexoProtocol
import NexoTestSupport
import Testing

private extension DispatchSemaphore {
    /// Blocks the thread of a task, as what is not made for tasks does.
    func waitHere() -> Int {
        wait()
        return 0
    }
}

/// Small programs in the place of Codex and of its server.
@Suite(.timeLimit(.minutes(1))) final class CodexKeeperTests {
    /// What the keeper does, as seen from outside. Each one is in its own thread.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var servers: [ProcessRun] = [], linked: [ProcessRun] = [], reports: [CodexKeeper.Report] = [], cleaned = 0, isOver = false

        func started(_ run: ProcessRun) { lock.withLock { servers.append(run) } }
        func asked(_ run: ProcessRun) { lock.withLock { linked.append(run) } }
        func reported(_ report: CodexKeeper.Report) { lock.withLock { reports.append(report) } }
        func clean() { lock.withLock { cleaned += 1 } }
        func finish() { lock.withLock { isOver = true } }
        var all: (servers: [ProcessRun], linked: [ProcessRun], reports: [CodexKeeper.Report], cleaned: Int, isOver: Bool) {
            lock.withLock { (servers, linked, reports, cleaned, isOver) }
        }
    }

    private static let staying = "while :; do sleep 0.05; done"
    private let seen = Seen(), leaving = Slot<Bool>()
    /// Right before the next server.
    private let onStart = Slot<@Sendable () -> Void>()
    private var interface: ProcessRun!

    init() throws {
        let interface = try #require(Self.spawn(Self.staying))
        self.interface = interface
    }

    deinit {
        for run in [interface!] + seen.all.servers where run.isAlive { kill(run.pid, SIGKILL) }
        waitpid(interface.pid, nil, 0)
    }

    private static func spawn(_ script: String) -> ProcessRun? {
        let command = ["sh", "-c", script]
        var arguments = command.map { strdup($0) } + [nil], pid: pid_t = 0
        defer { arguments.forEach { free($0) } }
        guard nexo_spawn_detached("/bin/sh", &arguments, nil, nil, 0, &pid) == 0 else { return nil }
        return ProcessRecord.read(pid)?.run
    }

    /// The same as the one that is asked to look after a server, with less patience.
    private func keep(
        _ script: String = staying, start: Duration = .seconds(20),
        link: @escaping @Sendable (ProcessRun) -> CodexKeeper.Report = { _ in .linked }
    ) {
        var ending = ProcessEnding()
        ending.second = .milliseconds(200)
        ending.kill = .milliseconds(200)
        let limits = CodexKeeper.Limits(crashes: 3, start: start, ending: ending), interface = interface!
        Thread.detachNewThread { [seen, leaving, onStart] in
            CodexKeeper(
                interface: interface, limits: limits,
                start: {
                    onStart.value?()
                    let run = Self.spawn(script)
                    if let run { seen.started(run) }
                    return run
                },
                link: { run in
                    seen.asked(run)
                    return link(run)
                },
                clean: { seen.clean() }, report: { seen.reported($0) }, pause: { _ in usleep(10_000) },
                isAskedToLeave: { leaving.value == true }
            ).run()
            seen.finish()
        }
    }

    private func wait(until isDone: () -> Bool) async -> Bool {
        let end = SuspendingClock.now + .seconds(30)
        while !isDone() {
            guard SuspendingClock.now < end else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    private var hasNothingLeft: Bool { seen.all.isOver && !seen.all.servers.contains(where: \.isAlive) && seen.all.cleaned > 0 }

    /// It is gone for whoever looks for it, also before its parent hears of it.
    private func killInterface(_ number: Int32) {
        kill(interface.pid, number)
        waitpid(interface.pid, nil, 0)
    }

    @Test(arguments: [SIGKILL, SIGTERM, SIGHUP]) func `the server goes away with Codex, however it left`(signal: Int32) async {
        keep()
        #expect(await wait { seen.all.reports == [.linked] })
        #expect(seen.all.servers.allSatisfy(\.isAlive) && seen.all.linked == seen.all.servers)
        killInterface(signal)
        #expect(await wait { hasNothingLeft })
        #expect(seen.all.servers.count == 1 && seen.all.reports == [.linked])
    }

    /// As one with a turn in progress, and with what it runs.
    @Test func `a server that does not want to leave is killed, and also what it started`() async throws {
        keep("trap '' TERM; (trap '' TERM; while :; do sleep 0.05; done) & while :; do sleep 0.05; done")
        #expect(await wait { seen.all.reports == [.linked] })
        let server = try #require(seen.all.servers.first)
        #expect(await wait { ProcessEnding.descendants(of: server).count >= 1 })
        let below = ProcessEnding.descendants(of: server)
        killInterface(SIGKILL)
        #expect(await wait { hasNothingLeft && !below.contains(where: \.isAlive) })
    }

    @Test func `a server that crashes gets another one in its place, up to a limit`() async throws {
        keep()
        for count in 1...4 {
            #expect(await wait { seen.all.linked.count == count })
            let last = try #require(seen.all.servers.last)
            #expect(await wait { last.isAlive })
            kill(last.pid, SIGKILL)
        }
        #expect(await wait { hasNothingLeft })
        #expect(seen.all.servers.count == 4 && seen.all.reports == [.linked] && interface.isAlive)
    }

    /// Installed by npm, what is started is a launcher, and the one with the socket is below it.
    @Test func `with only the launcher killed, what it started leaves before there is another`() async throws {
        keep("(trap '' TERM; while :; do sleep 0.05; done) & wait")
        #expect(await wait { seen.all.reports == [.linked] })
        let launcher = try #require(seen.all.servers.first)
        #expect(await wait { !ProcessEnding.descendants(of: launcher).isEmpty })
        let below = ProcessEnding.descendants(of: launcher)
        // The keeper looks every now and then.
        try await Task.sleep(for: .milliseconds(200))
        let isLeft = Slot<Bool>()
        onStart.set { isLeft.set(below.contains(where: \.isAlive)) }
        kill(launcher.pid, SIGKILL)
        #expect(await wait { seen.all.servers.count == 2 })
        #expect(isLeft.value == false)
        killInterface(SIGKILL)
        #expect(await wait { hasNothingLeft })
    }

    @Test(arguments: [CodexKeeper.Report.unchecked, .refused])
    func `without a link there is no server, and Codex stays`(answer: CodexKeeper.Report) async {
        keep { _ in answer }
        #expect(await wait { hasNothingLeft })
        #expect(seen.all.reports == [answer] && interface.isAlive)
    }

    /// Nobody answers before the test is over.
    private let answering = DispatchSemaphore(value: 0)

    @Test func `a server that leaves by itself before it is linked is of a version not checked`() async {
        // Only after it was seen: one that leaves before was never there.
        let gate = TestFolder.new("gate").path
        defer {
            answering.signal()
            rmdir(gate)
        }
        keep("while [ ! -d '\(gate)' ]; do sleep 0.02; done; exit 2") { [answering] _ in
            mkdir(gate, 0o700)
            answering.wait()
            return .linked
        }
        #expect(await wait { hasNothingLeft })
        #expect(seen.all.reports == [.unchecked])
    }

    @Test func `the wait for the link has an end`() async {
        defer { answering.signal() }
        keep(start: .milliseconds(200)) { [answering] _ in
            answering.wait()
            return .linked
        }
        #expect(await wait { hasNothingLeft })
        // Nobody said anything of the version.
        #expect(seen.all.reports == [.refused] && interface.isAlive)
    }

    /// As when the system does not say who is on the other side of the socket.
    @Test func `what is stuck does not hold who waits for it`() {
        let began = SuspendingClock.now
        let late: Int? = waiting(within: .milliseconds(100)) { [answering] in answering.waitHere() }
        #expect(late == nil)
        #expect(SuspendingClock.now - began < .seconds(20))
        answering.signal()
        let answer: Int? = waiting(within: .seconds(20)) { 7 }
        #expect(answer == 7)
    }

    @Test func `whoever answers gives up before whoever asked, and Codex opens in ten seconds at most`() {
        let limits = [CodexLimits.check, CodexLimits.serve, CodexKeeper.Limits().start, CodexLimits.keeper]
        #expect(limits == limits.sorted() && Set(limits).count == limits.count)
        #expect(CodexKeeper.Limits().start + CodexLimits.giveUp < CodexLimits.keeper)
        #expect(CodexLimits.open <= .seconds(2) && CodexLimits.open + CodexLimits.keeper < .seconds(10))
    }

    @Test func `asked to leave, it takes the server along`() async {
        keep()
        #expect(await wait { seen.all.reports == [.linked] })
        leaving.set(true)
        #expect(await wait { hasNothingLeft })
        #expect(interface.isAlive)
    }

    @Test func `another process with the number of Codex does not keep the server`() async {
        let old = ProcessRun(pid: getpid(), seconds: 1, microseconds: 0)
        killInterface(SIGKILL)
        interface = old
        keep()
        #expect(await wait { seen.all.isOver })
        #expect(seen.all.servers.isEmpty && seen.all.reports == [.refused])
    }
}
