import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

/// A fake shell: the test decides what it prints and what is in the foreground.
final class FakeProcess: TerminalProcess, @unchecked Sendable {
    let pid: pid_t
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var onOutput: ((Data) -> Void)?
    private var onFinish: (() -> Void)?
    private var _typed = Data()
    private var _terminated = false
    private var _exited = false
    private var _inForeground = Foreground.shell
    private var _foregroundGroup: pid_t?
    private var _nextGroups: [pid_t] = []
    private var _agentInFront: SeenAgent?
    private var _inBackground = false
    private var _job = Foreground.shell
    private var _jobs: Set<pid_t>? = []
    private var _ignoresHangUp = false
    private var _hidesInput = false
    private var _readsKeys = true
    private var _unread = ""
    private var _keyChecks = 0
    private var _folder: String
    private var _programFolders: Set<String>? = []
    private var changedAt = ContinuousClock.now
    private var _noticedAfter: Duration?
    private var _checks = 0
    private var _jobChecks = 0
    private var _failsNextCheck = false

    init(pid: pid_t, folder: String, queue: DispatchQueue) {
        self.pid = pid
        _foregroundGroup = pid
        _folder = folder
        self.queue = queue
    }

    var typed: String { lock.withLock { String(decoding: _typed, as: UTF8.self) } }
    var terminated: Bool { lock.withLock { _terminated } }
    var inForeground: Foreground {
        get { lock.withLock { _inForeground } }
        set {
            lock.withLock {
                _inForeground = newValue
                changedAt = .now
                _noticedAfter = nil
            }
        }
    }
    /// The process group in the foreground, which does not follow `inForeground` by itself.
    var group: pid_t? {
        get { lock.withLock { _foregroundGroup } }
        set { lock.withLock { _foregroundGroup = newValue } }
    }
    /// Which process the agent in front is. The service hears only of the ones that the test gives a process.
    func putInFront(_ seen: SeenAgent?) {
        lock.withLock { _agentInFront = seen }
        inForeground = seen.map { .program(name: $0.agent.displayName, agent: $0.agent) } ?? .shell
    }
    /// The next answers about the group, one each, before `group` again.
    func answerGroups(_ groups: [pid_t]) { lock.withLock { _nextGroups = groups } }
    /// What the shell has in the background or suspended, as with `&` or Ctrl+Z.
    var job: Foreground {
        get { lock.withLock { _job } }
        set { lock.withLock { _job = newValue } }
    }
    /// The groups of the jobs, which do not follow `job` by themselves.
    var jobGroups: Set<pid_t>? {
        get { lock.withLock { _jobs } }
        set { lock.withLock { _jobs = newValue } }
    }
    /// Something alive that is no job, as a helper of the prompt.
    var inBackground: Bool {
        get { lock.withLock { _inBackground } }
        set { lock.withLock { _inBackground = newValue } }
    }
    /// Asked to exit, it stays until this is false again, as if killed then.
    var ignoresHangUp: Bool {
        get { lock.withLock { _ignoresHangUp } }
        set { lock.withLock { _ignoresHangUp = newValue } }
    }
    /// As a program that asks for a password.
    var hidingInput: Bool {
        get { lock.withLock { _hidesInput } }
        set { lock.withLock { _hidesInput = newValue } }
    }
    /// False as in a shell that still reads its configuration.
    var readingKeys: Bool {
        get { lock.withLock { _readsKeys } }
        set { lock.withLock { _readsKeys = newValue } }
    }
    /// Printed, and still in the terminal: the service only gets it by draining.
    var unread: String {
        get { lock.withLock { _unread } }
        set { lock.withLock { _unread = newValue } }
    }
    var folder: String {
        get { lock.withLock { _folder } }
        set { lock.withLock { _folder = newValue } }
    }
    /// Where the programs of the shell are. `nil` as when the system does not tell.
    var programFolders: Set<String>? {
        get { lock.withLock { _programFolders } }
        set { lock.withLock { _programFolders = newValue } }
    }
    /// How long the service took to look at the foreground after it changed.
    var noticedAfter: Duration? { lock.withLock { _noticedAfter } }

    /// How many times the service looked at the foreground.
    var checks: Int { lock.withLock { _checks } }
    /// How many times the service looked behind the shell, which it only does to answer a request.
    var jobChecks: Int { lock.withLock { _jobChecks } }
    /// The next reading finds the shell, as between two programs of the same line.
    func failNextCheck() { lock.withLock { _failsNextCheck = true } }

    func emit(_ text: String) { queue.async { self.onOutput?(Data(text.utf8)) } }
    func exit() {
        queue.async {
            self.lock.withLock { self._exited = true }
            self.onFinish?()
        }
    }

    func monitor(onOutput: @escaping (Data) -> Void, onFinish: @escaping () -> Void) {
        self.onOutput = onOutput
        self.onFinish = onFinish
    }

    func send(_ bytes: Data) { lock.withLock { _typed += bytes } }
    func resize(_ grid: Grid) {}
    func foreground() -> Foreground {
        lock.withLock {
            _checks += 1
            if _failsNextCheck {
                _failsNextCheck = false
                return .shell
            }
            if _noticedAfter == nil { _noticedAfter = .now - changedAt }
            return _inForeground
        }
    }
    func foregroundGroup() -> pid_t? {
        lock.withLock {
            if _nextGroups.isEmpty { return _foregroundGroup }
            return _nextGroups.removeFirst()
        }
    }
    func look() -> (foreground: Foreground, agent: SeenAgent?) { (foreground(), lock.withLock { _agentInFront }) }
    func currentFolder() -> String? { folder }
    func folders() -> Set<String>? { programFolders.map { $0.union([folder]) } }
    func hidesInput() -> Bool { hidingInput }
    /// How many times the service asked who reads the keys.
    var keyChecks: Int { lock.withLock { _keyChecks } }
    func readsKeys() -> Bool {
        lock.withLock {
            _keyChecks += 1
            return _readsKeys
        }
    }
    func drain() {
        let text = unread
        unread = ""
        if !text.isEmpty { onOutput?(Data(text.utf8)) }
    }
    func hasPrograms() -> Bool { lock.withLock { _inBackground || _inForeground != .shell || _job != .shell } }
    func background() -> Foreground {
        lock.withLock {
            _jobChecks += 1
            return _job
        }
    }
    func jobs() -> Set<pid_t>? { jobGroups }
    var isGone: Bool { lock.withLock { _terminated ? !_ignoresHangUp : _exited && !_inBackground } }
    func terminate() { lock.withLock { _terminated = true } }
}

final class Factory: @unchecked Sendable {
    private let lock = NSLock()
    private var _created: [FakeProcess] = []
    var created: [FakeProcess] { lock.withLock { _created } }

    func create(_ queue: DispatchQueue, folder: String = "/private/tmp") -> FakeProcess {
        lock.withLock {
            let process = FakeProcess(pid: pid_t(1000 + _created.count), folder: folder, queue: queue)
            _created.append(process)
            return process
        }
    }
}

/// Keeps everything that reaches a window.
actor Inbox {
    private(set) var text: [TerminalID: String] = [:]
    private(set) var snapshots: [TerminalID: Int] = [:]
    private(set) var events: [Event] = []
    private(set) var disconnected = false

    /// Whether this is the last thing on the screen. A window that falls behind gets a snapshot, and there the position of
    /// the cursor and the modes come after the text.
    func ends(_ id: TerminalID, with ending: String) -> Bool {
        text[id]?.suffix(400).contains(ending) == true
    }

    /// Every state told about this terminal, in order.
    func states(_ id: TerminalID) -> [TerminalState] {
        events.compactMap { if case .changed(let state) = $0, state.id == id { state } else { nil } }
    }

    func receive(_ notice: ServiceNotice) {
        switch notice {
        case .snapshot(let id, let bytes):
            text[id] = String(decoding: bytes, as: UTF8.self)
            snapshots[id, default: 0] += 1
        case .output(let id, let bytes): text[id, default: ""] += String(decoding: bytes, as: UTF8.self)
        case .event(let event): events.append(event)
        case .disconnected: disconnected = true
        }
    }
}

/// Waits for a condition, with a timeout. Returns whether it happened. The default only ends a test that is stuck: on a
/// machine with few cores, the heavy tests can hold every thread for more than 10 seconds.
/// The time the Mac spends asleep does not count: nothing runs then, and everything waiting would fail at once.
func waitUntil(_ timeout: Duration = .seconds(60), _ condition: () async throws -> Bool) async rethrows -> Bool {
    let deadline = SuspendingClock.now + timeout
    while SuspendingClock.now < deadline {
        if try await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return try await condition()
}

/// Runs a program to its end and returns what it said. Waits in a thread of its own. Those the async tests share are as many
/// as processors, and tests that block all of them stop every other one, even one that has nothing to do with them.
func runToEnd(
    _ executable: String, _ arguments: [String], environment: [String: String]? = nil
) async throws -> (code: Int32, output: String) {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue(label: "nexo.run-to-end").async {
            continuation.resume(with: Result {
                let process = Process(), output = Pipe()
                process.executableURL = URL(filePath: executable)
                process.arguments = arguments
                if let environment { process.environment = environment }
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                try process.run()
                let data = try output.fileHandleForReading.readToEnd() ?? Data()
                process.waitUntilExit()
                return (process.terminationStatus, String(decoding: data, as: UTF8.self))
            })
        }
    }
}

/// The wait for many megabytes, or for three snapshots of more than 3 MB. They take several seconds of processor in a debug
/// build, and many times that on a busy machine.
let heavyTimeout: Duration = .seconds(180)

/// How long `work` keeps the processor. On a busy machine the clock on the wall also counts the wait for it, which says
/// nothing about the work.
func processorTime(_ work: () -> Void) -> Duration {
    let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    work()
    return .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start)
}

/// The disk has more time to answer than in the app, for the same reason. And nobody gives up on Git before its time, unless
/// the test says so.
func inspector(_ git: GitCommand?, gitTimeout: Duration = .seconds(30), gitPatience: Duration? = nil) -> FolderInspector {
    FolderInspector(git: git, presenceTimeout: .seconds(60), gitTimeout: gitTimeout, gitPatience: gitPatience ?? gitTimeout)
}

/// Attaches without reading anything back. A `Channel` would read a little ahead on its own, and the service would be
/// right to take that as a window reading again.
func attachWithoutReading(_ descriptor: Int32, _ id: TerminalID) async throws {
    let bytes = try Message.encode(.attach(id), n: 1).encoded
    try #require(bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) } == bytes.count)
    // The response is there to be read, so the service already counts this window.
    try #require(await waitUntil {
        var byte: UInt8 = 0
        return recv(descriptor, &byte, 1, MSG_PEEK | MSG_DONTWAIT) == 1
    })
}

func socketPair() throws -> (Int32, Int32) {
    var ends: [Int32] = [0, 0]
    try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
    return (ends[0], ends[1])
}

let defaultGrid = Grid(columns: 62, rows: 13)

func connect(_ core: ServiceCore) throws -> Int32 {
    let (windowSide, serviceSide) = try socketPair()
    let channel = Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)
    Task { await core.serve(channel) }
    return windowSide
}

func window(_ core: ServiceCore) throws -> (NexoClient, Inbox) {
    let channel = Channel(descriptor: try connect(core), inputLimit: Frame.serviceToWindowLimit)
    let inbox = Inbox()
    return (NexoClient(channel: channel) { await inbox.receive($0) }, inbox)
}

/// `serving` ends when the service has let go of the window.
func windowToClose(_ core: ServiceCore) throws -> (NexoClient, serving: Task<Void, Never>) {
    let (windowSide, serviceSide) = try socketPair()
    let serving = Task { await core.serve(Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)) }
    return (NexoClient(channel: Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)) { _ in }, serving)
}

func open(_ client: NexoClient, _ id: TerminalID = TerminalID(), project: UUID = UUID()) async throws -> TerminalState {
    let state = try await client.request(
        .open(id: id, project: project, folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
    )
    _ = try await client.request(.attach(id), as: Done.self)
    return state
}

/// One at a time: some move many megabytes, and the time limit of a test also counts its wait for the others.
@Suite(.serialized, .timeLimit(.minutes(5))) struct ServiceCoreTests {
    private let factory = Factory()

    private func core(
        idleTimeout: Duration = .seconds(60), git: LocalGit = LocalGit(), power: FakePower = FakePower(),
        onFinish: @escaping @Sendable () -> Void = {}
    ) -> ServiceCore {
        let factory = factory
        return ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: idleTimeout, onFinish: onFinish, git: git,
            power: power
        ) { _, _, _, queue throws(NexoError) in factory.create(queue) } inspectFolder: { await inspector(nil).inspect($0, $1) }
    }

    @Test func `opening again with the same id returns the same terminal`() async throws {
        let (client, _) = try window(core())
        let first = try await open(client)
        let second = try await open(client, first.id)
        #expect(first == second)
        #expect(first.shell == "zsh")
        #expect(factory.created.count == 1)
        #expect(try await client.request(.list, as: Session.self).terminals.count == 1)
    }

    @Test func `the window hears that a program hides what is typed, with the output and without it`() async throws {
        let (client, inbox) = try window(core())
        let state = try await open(client), other = try await open(client), shell = factory.created[0]
        #expect(!state.hidesInput)
        func hides() async -> Bool? { await inbox.states(state.id).last?.hidesInput }

        shell.hidingInput = true
        shell.emit("Senha:")
        #expect(await waitUntil(.milliseconds(500)) { await hides() == true })
        shell.hidingInput = false
        shell.emit("\r\nfim\r\n")
        #expect(await waitUntil(.milliseconds(500)) { await hides() == false })

        // With no output at all, the regular look finds it.
        for value in [true, false] {
            try await Task.sleep(for: .milliseconds(700))
            shell.hidingInput = value
            #expect(await waitUntil(.milliseconds(2500)) { await hides() == value })
        }
        #expect(await inbox.states(state.id).map(\.hidesInput) == [true, false, true, false])
        #expect(await inbox.states(other.id).isEmpty)
    }

    /// The question goes out before the program hides the answer, while another check was already on its way.
    @Test func `a change right after the last output does not wait for the regular look`() async throws {
        let (client, inbox) = try window(core())
        let state = try await open(client), shell = factory.created[0]
        try await Task.sleep(for: .milliseconds(100))
        shell.emit("one")
        try await Task.sleep(for: .milliseconds(250))
        shell.emit("Senha:")
        try #require(await waitUntil { await inbox.text[state.id]?.contains("Senha:") == true })
        try await Task.sleep(for: .milliseconds(100))
        shell.hidingInput = true
        #expect(await waitUntil(.milliseconds(500)) { await inbox.states(state.id).last?.hidesInput == true })
    }

    @Test func `what is typed or printed in one terminal does not reach the other`() async throws {
        let (client, inbox) = try window(core())
        let a = try await open(client), b = try await open(client)
        client.sendInput(a.id, Data("só-em-A-ação".utf8))
        factory.created[0].emit("output from A")
        factory.created[1].emit("output from B")
        #expect(await waitUntil { await inbox.text[a.id]?.contains("output from A") == true })
        #expect(await waitUntil { await inbox.text[b.id]?.contains("output from B") == true })
        #expect(await waitUntil { factory.created[0].typed == "só-em-A-ação" })
        #expect(await inbox.text[b.id]?.contains("output from A") == false)
        #expect(factory.created[1].typed.isEmpty)
    }

    @Test func `without a window the terminal goes on, and the next one gets the output`() async throws {
        let core = core()
        let (first, _) = try window(core)
        let state = try await open(first)
        first.close()
        factory.created[0].emit("while it was closed")

        let (second, inbox) = try window(core)
        #expect(await waitUntil {
            _ = try? await second.request(.attach(state.id), as: TerminalState.self)
            return await inbox.text[state.id]?.contains("while it was closed") == true
        })
        #expect(!factory.created[0].terminated)
    }

    @Test func `a terminal keeps the project it was opened in`() async throws {
        let core = core(), project = UUID()
        let (first, _) = try window(core)
        let state = try await open(first, project: project)
        #expect(state.project == project)
        #expect(try await open(first, state.id, project: UUID()).project == project)
        let (second, _) = try window(core)
        #expect(try await second.request(.list, as: Session.self).terminals.map(\.project) == [project])
    }

    @Test func `after detach the text stops for that window only, and attaching again brings the last screen`() async throws {
        let core = core()
        let (client, inbox) = try window(core), (other, otherInbox) = try window(core)
        let id = try await open(client).id
        _ = try await other.request(.attach(id), as: Done.self)
        try #require(await waitUntil { await (inbox.snapshots[id], otherInbox.snapshots[id]) == (1, 1) })

        _ = try await client.request(.detach(id), as: Done.self)
        factory.created[0].emit("while away")
        try #require(await waitUntil { await otherInbox.text[id]?.hasSuffix("while away") == true })
        // What the service sent before this answer has already arrived.
        _ = try await client.request(.list, as: Session.self)
        #expect(await inbox.text[id]?.contains("while away") == false)
        #expect(!factory.created[0].terminated)

        _ = try await client.request(.attach(id), as: Done.self)
        try #require(await waitUntil { await inbox.snapshots[id] == 2 })
        #expect(await inbox.text[id]?.contains("while away") == true)
        #expect(await otherInbox.snapshots[id] == 1)
        // One that is not attached, or does not exist, is not an error.
        for id in [id, id, TerminalID()] { _ = try await client.request(.detach(id), as: Done.self) }
    }

    @Test func `a window is told about the terminals it does not show`() async throws {
        let core = core()
        let (client, inbox) = try window(core), (other, otherInbox) = try window(core)
        let state = try await open(client)
        _ = try await client.request(.detach(state.id), as: Done.self)
        factory.created[0].inForeground = .program(name: "sleep", agent: nil)
        var busy = state
        busy.program = "sleep"
        // Whoever asks first gets the change in the answer, and the others still have to hear about it.
        #expect(try await other.request(.list, as: Session.self).terminals == [busy])
        #expect(await waitUntil { await (inbox.events, otherInbox.events) == ([.changed(busy)], [.changed(busy)]) })
        factory.created[0].exit()
        #expect(await waitUntil {
            await (inbox.events.last, otherInbox.events.last) == (.ended(state.id), .ended(state.id))
        })
        #expect(await otherInbox.text.isEmpty)
    }

    @Test func `closing is refused with a program in the foreground`() async throws {
        let (client, inbox) = try window(core())
        let state = try await open(client)
        factory.created[0].inForeground = .program(name: "sleep", agent: nil)
        #expect(try await client.request(.close(state.id, evenIfRunning: false), as: CloseResult.self)
            == .busy(program: "sleep", folder: "/private/tmp"))
        factory.created[0].inForeground = .program(name: "Claude Code", agent: .claudeCode)
        #expect(try await client.request(.close(state.id, evenIfRunning: false), as: CloseResult.self)
            == .busy(program: "Claude Code", folder: "/private/tmp"))
        // The window hears of what the question found, even if the person gives up closing.
        #expect(await waitUntil { await inbox.states(state.id).last?.agent == .claudeCode })
        factory.created[0].inForeground = .unknown
        #expect(try await client.request(.close(state.id, evenIfRunning: false), as: CloseResult.self)
            == .busy(program: nil, folder: "/private/tmp"))
        #expect(!factory.created[0].terminated)

        #expect(try await client.request(.close(state.id, evenIfRunning: true), as: CloseResult.self) == .closed)
        #expect(factory.created[0].terminated)
        #expect(await waitUntil { await inbox.events.contains(.ended(state.id)) })
        #expect(try await client.request(.list, as: Session.self).terminals.isEmpty)
    }

    @Test func `when the shell exits on its own the window is told`() async throws {
        let (client, inbox) = try window(core())
        let state = try await open(client)
        factory.created[0].exit()
        #expect(await waitUntil { await inbox.events.contains(.ended(state.id)) })
        await #expect(throws: NexoError.unknownTerminal) {
            try await client.request(.attach(state.id), as: TerminalState.self)
        }
    }

    @Test func `folder and program changes arrive within 3 seconds`() async throws {
        let (client, inbox) = try window(core())
        let state = try await open(client)
        func change(to program: String) async throws -> Duration {
            factory.created[0].inForeground = .program(name: program, agent: nil)
            try #require(await waitUntil {
                await inbox.events.contains { event in
                    if case .changed(let updated) = event { updated.id == state.id && updated.program == program } else { false }
                }
            })
            return try #require(factory.created[0].noticedAfter)
        }

        // The next change comes right after the service looked, so it waits the whole interval.
        _ = try await change(to: "npm")
        // The heavy tests share this process, unlike in the app, and can hold every thread for seconds. Another try finds
        // them done, but does not help a service that takes too long by itself.
        let deadline = SuspendingClock.now + .seconds(45)
        var attempts = 0
        var delay: Duration
        repeat {
            attempts += 1
            delay = try await change(to: "program-\(attempts)")
        } while delay >= .seconds(3) && SuspendingClock.now < deadline
        #expect(delay < .seconds(3))
    }

    // MARK: Agent and branch

    /// What Git says, by folder. A folder may hold its reading until the test ends.
    private final class FakeBranches: Sendable {
        private let branches: Mutex<[String: String]>
        private let stuck: Set<String>
        private let gate = DispatchSemaphore(value: 0)
        private let _readings = Mutex(0)
        private let _finished = Mutex<Set<String>>([])
        var readings: Int { _readings.withLock { $0 } }
        /// The folders with a reading that already ended.
        var finished: Set<String> { _finished.withLock { $0 } }

        init(_ branches: [String: String], stuck: Set<String> = []) {
            self.branches = Mutex(branches)
            self.stuck = stuck
        }

        deinit { release() }

        func set(_ folder: String, _ branch: String) { branches.withLock { $0[folder] = branch } }
        func release() { for _ in 0..<8 { gate.signal() } }

        func git(timeout: Duration = .seconds(30)) -> LocalGit {
            LocalGit(timeout: timeout) { [self] folder in
                _readings.withLock { $0 += 1 }
                if stuck.contains(folder) { gate.wait() }
                defer { _finished.withLock { _ = $0.insert(folder) } }
                return branches.withLock { $0[folder] }
            }
        }
    }

    @Test func `the agent arrives with its name and leaves with it`() async throws {
        let (client, inbox) = try window(core())
        let state = try await open(client)
        #expect(state.agent == nil && state.program == nil)
        factory.created[0].inForeground = .program(name: "Codex", agent: .codex)
        #expect(await waitUntil {
            await inbox.states(state.id).contains { $0.agent == .codex && $0.program == "Codex" && $0.shell == "zsh" }
        })
        // What the program prints, and the title it asks for, do not count.
        factory.created[0].emit("Claude Code\u{1B}]0;Claude Code\u{07}")
        factory.created[0].inForeground = .shell
        #expect(await waitUntil { await inbox.states(state.id).last.map { $0.agent == nil && $0.program == nil } == true })
        #expect(await !inbox.states(state.id).contains { $0.agent == .claudeCode })
    }

    @Test func `the branch comes as an event and with attaching, and so does each change`() async throws {
        let branches = FakeBranches(["/private/tmp": "main"])
        let (client, inbox) = try window(core(git: branches.git()))
        let id = TerminalID()
        _ = try await client.request(
            .open(id: id, project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
        )
        // Also a window that does not show the terminal hears of it.
        try #require(await waitUntil { try await client.request(.list, as: Session.self).terminals.first?.branch == "main" })
        #expect(await waitUntil { await inbox.states(id).map(\.branch) == ["main"] })
        #expect(try await client.request(.attach(id), as: TerminalState.self).branch == "main")

        branches.set("/private/tmp", "feature/login")
        #expect(await waitUntil { await inbox.states(id).last?.branch == "feature/login" })
    }

    @Test func `without a window, checking for the power does not read the branch, and the next window gets the new one`() async throws {
        let branches = FakeBranches(["/private/tmp": "main"]), power = FakePower(pluggedIn: true)
        let core = core(git: branches.git(), power: power)
        let (windowSide, serviceSide) = try socketPair()
        let serving = Task { await core.serve(Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)) }
        let first = NexoClient(channel: Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)) { _ in }
        let id = try await open(first).id
        try #require(await waitUntil { try await first.request(.list, as: Session.self).terminals.first?.branch == "main" })
        first.close()
        await serving.value

        let process = factory.created[0]
        process.inForeground = .program(name: "Claude Code", agent: .claudeCode)
        #expect(await waitUntil { power.active == 1 })
        // One reading may still have been on its way when the window closed.
        let readings = branches.readings, checks = process.checks
        #expect(await waitUntil { process.checks >= checks + 2 })
        #expect(branches.readings == readings)

        branches.set("/private/tmp", "feature/login")
        let (second, inbox) = try window(core)
        #expect(try await second.request(.attach(id), as: TerminalState.self).agent == .claudeCode)
        #expect(await waitUntil { await inbox.states(id).last?.branch == "feature/login" })
        second.close()
    }

    @Test func `the branch of a folder is never told next to another folder`() async throws {
        let branches = FakeBranches(["/private/tmp": "main", "/private/var": "fix/timeout"], stuck: ["/private/etc"])
        let (client, inbox) = try window(core(git: branches.git()))
        let id = try await open(client).id
        for folder in ["/private/var", "/private/etc", "/private/tmp", "/private/var"] {
            factory.created[0].folder = folder
            let branch = ["/private/tmp": "main", "/private/var": "fix/timeout"][folder]
            #expect(await waitUntil { await inbox.states(id).last.map { $0.folder == folder && $0.branch == branch } == true })
        }
        // Even the one that got stuck, if it ends after the person has left.
        branches.set("/private/etc", "late")
        branches.release()
        try #require(await waitUntil { branches.finished.contains("/private/etc") })
        // A reading that starts now ends after that one, and tells its answer after whatever that one had to tell.
        branches.set("/private/var", "after")
        try #require(await waitUntil { await inbox.states(id).last?.branch == "after" })
        let expected: [String: Set<String>] = ["/private/tmp": ["main"], "/private/var": ["fix/timeout", "after"]]
        for state in await inbox.states(id) {
            if let branch = state.branch { #expect(expected[state.folder]?.contains(branch) == true) }
        }
    }

    @Test func `leaving a folder and coming back leaves behind what was being read of it`() async throws {
        let readings = Atomic(0), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let git = LocalGit(timeout: .seconds(60)) { folder in
            guard folder == "/private/etc" else { return "main" }
            guard readings.add(1, ordering: .relaxed).newValue == 1 else { return "new" }
            gate.wait()
            return "old"
        }
        let (client, inbox) = try window(core(git: git))
        let id = try await open(client).id
        for folder in ["/private/etc", "/private/tmp", "/private/etc"] {
            factory.created[0].folder = folder
            try #require(await waitUntil { await inbox.states(id).last?.folder == folder })
            try #require(await waitUntil { readings.load(ordering: .relaxed) == 1 })
        }
        // The service does one thing at a time, and noticing the folder and asking for its branch is one of them.
        _ = try await client.request(.list, as: Session.self)
        gate.signal()
        #expect(await waitUntil { await inbox.states(id).last?.branch == "new" })
        #expect(await !inbox.states(id).contains { $0.branch == "old" })
    }

    @Test func `with no window to see it, leaving a folder also leaves behind what was being read of it`() async throws {
        let readings = Atomic(0), gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let git = LocalGit(timeout: .seconds(60)) { folder in
            guard folder == "/private/etc" else { return "main" }
            guard readings.add(1, ordering: .relaxed).newValue == 1 else { return "new" }
            gate.wait()
            return "old"
        }
        let core = core(git: git)
        let (first, serving) = try windowToClose(core)
        let id = try await open(first).id, shell = factory.created[0]
        shell.folder = "/private/etc"
        try #require(await waitUntil { readings.load(ordering: .relaxed) == 1 })
        first.close()
        await serving.value
        for folder in ["/private/tmp", "/private/etc"] {
            shell.folder = folder
            // The service looks again after some output, at the program and then at the folder. When it looks for the second
            // time, the first one is over.
            let checks = shell.checks
            try #require(await waitUntil {
                shell.emit(".")
                return shell.checks >= checks + 2
            })
        }

        let (second, inbox) = try window(core)
        #expect(try await second.request(.list, as: Session.self).terminals.map(\.folder) == ["/private/etc"])
        gate.signal()
        #expect(await waitUntil { await inbox.states(id).last?.branch == "new" })
        #expect(await !inbox.states(id).contains { $0.branch == "old" })
        second.close()
    }

    @Test func `a stuck reading does not hold the other terminals`() async throws {
        let branches = FakeBranches(["/private/var": "main"], stuck: ["/private/tmp"])
        let (client, inbox) = try window(core(git: branches.git()))
        let stuck = try await open(client)
        let id = TerminalID()
        _ = try await client.request(
            .open(id: id, project: UUID(), folder: "/private/var", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
        )
        factory.created[1].folder = "/private/var"
        _ = try await client.request(.attach(id), as: TerminalState.self)
        // These two wait for the same stuck folder, and what comes after them does not.
        let inspection = Task { try await client.request(.inspect(folder: "/private/tmp"), as: FolderInfo.self) }
        let opening = Task {
            try await client.request(
                .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: "main", grid: defaultGrid), as: TerminalState.self
            )
        }
        client.sendInput(id, Data("echo ok".utf8))
        #expect(await waitUntil { factory.created[1].typed == "echo ok" })
        factory.created[1].emit("ok")
        #expect(await waitUntil { await inbox.text[id]?.contains("ok") == true })
        #expect(try await waitUntil { try await client.request(.attach(id), as: TerminalState.self).branch == "main" })
        #expect(try await client.request(.attach(stuck.id), as: TerminalState.self).branch == nil)
        #expect(factory.created.count == 2)

        branches.set("/private/tmp", "main")
        branches.release()
        #expect(try await inspection.value == FolderInfo(branch: "main"))
        #expect(try await opening.value.folder == "/private/tmp")
    }

    @Test func `a disk that takes too long does not take away the branch already known of the folder`() async throws {
        let isStuck = Flag(), wasAsked = Flag(), gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<8 { gate.signal() } }
        let git = LocalGit(timeout: .milliseconds(100)) { _ in
            guard isStuck.isSet else { return "main" }
            wasAsked.set()
            gate.wait()
            return "main"
        }
        let (client, inbox) = try window(core(git: git))
        let id = try await open(client).id
        try #require(await waitUntil { await inbox.states(id).last?.branch == "main" })
        isStuck.set()
        try #require(await waitUntil { wasAsked.isSet })
        // Each of these waits for the same disk, for as long as the reading of the terminal, and starts after it.
        for _ in 0..<2 {
            #expect(try await client.request(.inspect(folder: "/private/tmp"), as: FolderInfo.self) == FolderInfo(branch: nil))
        }
        #expect(try await client.request(.list, as: Session.self).terminals.first?.branch == "main")
        #expect(await inbox.states(id).allSatisfy { $0.branch == "main" })
    }

    @Test func `opening on a branch that changed creates no process`() async throws {
        let branches = FakeBranches(["/private/tmp": "main"])
        let (client, _) = try window(core(git: branches.git()))
        func open(_ id: TerminalID, _ folder: String, _ branch: String?) async throws -> TerminalState {
            try await client.request(.open(id: id, project: UUID(), folder: folder, expectedBranch: branch, grid: defaultGrid), as: TerminalState.self)
        }
        #expect(try await client.request(.inspect(folder: "/private/tmp"), as: FolderInfo.self) == FolderInfo(branch: "main"))
        let outside = FolderInfo(branch: nil, usesGit: false)
        #expect(try await client.request(.inspect(folder: "/private/var"), as: FolderInfo.self) == outside)
        branches.set("/private/tmp", "other")
        await #expect(throws: NexoError.destinationChanged) { try await open(TerminalID(), "/private/tmp", "main") }
        // A folder that left Git changed too.
        await #expect(throws: NexoError.destinationChanged) { try await open(TerminalID(), "/private/var", "main") }
        #expect(factory.created.isEmpty)

        let id = TerminalID()
        let opened = try await open(id, "/private/tmp", "other")
        // Once it exists, the same id is only a repeated request.
        branches.set("/private/tmp", "third")
        #expect(try await open(id, "/private/tmp", "other").pid == opened.pid)
        #expect(try await open(TerminalID(), "/private/tmp", nil).pid != opened.pid)
        #expect(factory.created.count == 2)
    }

    @Test func `the same id asked twice during the reading opens one shell`() async throws {
        let branches = FakeBranches(["/private/tmp": "main"], stuck: ["/private/tmp"])
        let channel = Channel(descriptor: try connect(core(git: branches.git())), inputLimit: Frame.serviceToWindowLimit)
        defer { channel.close() }
        func answer() async throws -> (n: Int, body: Data) {
            let body = try #require(try await channel.next()).body
            return (try Message.readNumber(body), body)
        }
        let request = Request.open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: "main", grid: defaultGrid)
        for n in 1...2 { channel.send(try Message.encode(request, n: n)) }
        // The service takes the requests of a window in order and does one thing at a time. Two answers to what was sent
        // after these, one after the other, and none to these mean that both are already waiting for the reading.
        for n in 3...4 {
            channel.send(try Message.encode(.list, n: n))
            #expect(try await answer().n == n)
        }
        try #require(await waitUntil { branches.readings == 1 })
        #expect(factory.created.isEmpty)

        branches.release()
        let answers = [try await answer(), try await answer()]
        #expect(Set(answers.map(\.n)) == [1, 2])
        let states = try answers.map { try Message.readResponse($0.body, as: TerminalState.self) }
        #expect(states[0].pid == states[1].pid)
        #expect(factory.created.count == 1)
    }

    @Test func `the same grid is accepted, one out of range is refused, and neither changes the terminal`() async throws {
        let (client, inbox) = try window(core())
        let state = try await open(client)
        factory.created[0].emit("漢字 ✅ ok")
        try #require(await waitUntil { await inbox.text[state.id]?.contains("ok") == true })
        for (columns, rows) in [(62, 13), (1, 13), (501, 13), (62, 0), (62, 301)] {
            let grid = Grid(columns: columns, rows: rows)
            if grid == defaultGrid {
                #expect(try await client.request(.resize(state.id, grid), as: TerminalState.self).grid == defaultGrid)
            } else {
                await #expect(throws: NexoError.invalidGrid) {
                    try await client.request(.resize(state.id, grid), as: TerminalState.self)
                }
            }
            #expect(try await client.request(.list, as: Session.self).terminals.map(\.grid) == [defaultGrid])
            // Attaching again brings the text, with the cursor after it.
            let before = await inbox.snapshots[state.id] ?? 0
            _ = try await client.request(.attach(state.id), as: Done.self)
            try #require(await waitUntil { await (inbox.snapshots[state.id] ?? 0) > before })
            let snapshot = await inbox.text[state.id] ?? ""
            #expect(snapshot.hasPrefix("漢字 ✅ ok\r\n") && snapshot.hasSuffix("\u{1B}[1;11H"))
        }
    }

    @Test func `out of range values get an error and change nothing`() async throws {
        let (client, _) = try window(core())
        _ = try await client.request(.appearance(light), as: Done.self)
        let state = try await open(client)
        for (columns, rows) in [(1, 1), (2, 0), (-1, 5), (501, 30), (80, 301)] {
            let grid = Grid(columns: columns, rows: rows)
            await #expect(throws: NexoError.invalidGrid) {
                try await client.request(.resize(state.id, grid), as: TerminalState.self)
            }
            await #expect(throws: NexoError.invalidGrid) {
                try await client.request(.open(id: TerminalID(), project: UUID(), folder: "/", expectedBranch: nil, grid: grid), as: TerminalState.self)
            }
        }
        var short = dark
        short.ansi.removeLast()
        await #expect(throws: NexoError.invalidPalette) { try await client.request(.appearance(short), as: Done.self) }
        await #expect(throws: NexoError.invalidPalette) {
            try await client.request(
                .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid, palette: short),
                as: TerminalState.self
            )
        }
        for folder in ["/does/not/exist", "relative", "/etc/hosts", "/private/tmp\0"] {
            for branch in [nil, "main"] {
                await #expect(throws: NexoError.invalidFolder) {
                    try await client.request(
                        .open(id: TerminalID(), project: UUID(), folder: folder, expectedBranch: branch, grid: defaultGrid), as: TerminalState.self
                    )
                }
            }
            await #expect(throws: NexoError.invalidFolder) {
                try await client.request(.inspect(folder: folder), as: FolderInfo.self)
            }
        }

        #expect(try await client.request(.list, as: Session.self).terminals.map(\.grid) == [defaultGrid])
        factory.created[0].emit("\u{1B}]11;?\u{07}")
        #expect(await waitUntil { factory.created[0].typed == "\u{1B}]11;rgb:ffff/ffff/ffff\u{07}" })
    }

    @Test func `changing the theme changes the responses, and they hold with the window closed`() async throws {
        let (client, _) = try window(core())
        _ = try await client.request(.appearance(light), as: Done.self)
        _ = try await open(client)
        _ = try await client.request(.appearance(dark), as: Done.self)
        client.close()
        factory.created[0].emit("\u{1B}]11;?\u{1B}\\")
        #expect(await waitUntil { factory.created[0].typed == "\u{1B}]11;rgb:1c1c/1d1d/2020\u{1B}\\" })
    }

    @Test func `a terminal with colors of its own answers with them, whatever the theme`() async throws {
        let (client, _) = try window(core())
        _ = try await client.request(.appearance(dark), as: Done.self)
        for palette in [light, nil] {
            let request = Request.open(
                id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid, palette: palette
            )
            _ = try await client.request(request, as: TerminalState.self)
        }
        let own = "\u{1B}]11;rgb:ffff/ffff/ffff\u{07}", ofDark = "\u{1B}]11;rgb:1c1c/1d1d/2020\u{07}"
        func ask() { factory.created.forEach { $0.emit("\u{1B}]11;?\u{07}") } }
        ask()
        #expect(await waitUntil { factory.created.map(\.typed) == [own, ofDark] })
        _ = try await client.request(.appearance(light), as: Done.self)
        _ = try await client.request(.appearance(dark), as: Done.self)
        ask()
        #expect(await waitUntil { factory.created.map(\.typed) == [own + own, ofDark + ofDark] })
    }

    @Test func `a color the program redefined survives reopening in the same theme, but not a theme change`() async throws {
        let core = core()
        let (first, _) = try window(core)
        _ = try await first.request(.appearance(light), as: Done.self)
        let state = try await open(first)
        let redefined = "\u{1B}]11;rgb:1212/3434/5656\u{07}"
        factory.created[0].emit("\u{1B}]11;#123456\u{07}\u{1B}]11;?\u{07}")
        try #require(await waitUntil { factory.created[0].typed == redefined })
        first.close()

        let (second, inbox) = try window(core)
        _ = try await second.request(.appearance(light), as: Done.self)
        _ = try await second.request(.attach(state.id), as: TerminalState.self)
        #expect(await waitUntil { await inbox.text[state.id]?.contains("11;rgb:1212/3434/5656") == true })
        factory.created[0].emit("\u{1B}]11;?\u{07}")
        #expect(await waitUntil { factory.created[0].typed == redefined + redefined })

        _ = try await second.request(.appearance(dark), as: Done.self)
        factory.created[0].emit("\u{1B}]11;?\u{07}")
        #expect(await waitUntil { factory.created[0].typed.hasSuffix("\u{1B}]11;rgb:1c1c/1d1d/2020\u{07}") })
    }

    // MARK: Bad connections

    @Test(arguments: [[0x00, 0x10, 0x00, 0x01, 0x01], [0x00, 0x00, 0x00, 0x01, 0x01, 0x7B]] as [[UInt8]])
    func `an invalid frame closes only the connection that sent it`(bytes: [UInt8]) async throws {
        let core = core()
        let (good, _) = try window(core)
        let state = try await open(good)
        let bad = try connect(core)
        defer { close(bad) }
        #expect(write(bad, bytes, bytes.count) == bytes.count)
        var byte: UInt8 = 0
        #expect(await waitUntil { recv(bad, &byte, 1, MSG_DONTWAIT) == 0 })
        #expect(try await good.request(.list, as: Session.self).terminals.map(\.pid) == [state.pid])
    }

    @Test func `an unknown request gets an error and the connection goes on`() async throws {
        let raw = try connect(core())
        let channel = Channel(descriptor: raw, inputLimit: Frame.serviceToWindowLimit)
        channel.send(Frame(kind: .control, body: Data(#"{"n":1,"body":{"nonexistent":{}}}"#.utf8)))
        channel.send(try Message.encode(.hello(version: protocolVersion), n: 2))
        #expect(try await channel.next()?.body == Data(#"{"body":{"error":"unknownRequest"},"n":1}"#.utf8))
        #expect(try await channel.next()?.body
            == Data(#"{"body":{"ok":{"terminals":[],"version":\#(protocolVersion)}},"n":2}"#.utf8))
        channel.close()
    }

    @Test func `a window of another version is refused without touching the terminals`() async throws {
        let core = core()
        let (good, _) = try window(core)
        let state = try await open(good)
        let (other, _) = try window(core)
        #expect(try await other.request(.hello(version: protocolVersion + 1), as: HelloResponse.self).terminals.count == 1)
        await #expect(throws: NexoError.versionMismatch) {
            try await other.request(.close(state.id, evenIfRunning: true), as: CloseResult.self)
        }
        #expect(!factory.created[0].terminated)
    }

    /// A PTY delivers around 1 KB at a time, and a socket takes chunks that small whole or not at all.
    @Test(arguments: [1, 64])
    func `a window that does not read loses its queue and gets a new snapshot`(linesPerChunk: Int) async throws {
        let core = core()
        let (other, otherInbox) = try window(core)
        let state = try await open(other)
        let stalled = try connect(core)
        try await attachWithoutReading(stalled, state.id)

        let line = String(repeating: "x", count: 1022) + "\r\n"
        let block = String(repeating: line, count: linesPerChunk)
        for _ in 0..<(20 << 10) / linesPerChunk { factory.created[0].emit(block) }
        // The rest comes only after the queue was discarded: a service that took the stalled window for a recovered one
        // would already have sent the snapshot, without the end.
        factory.created[0].emit("20MIB")
        #expect(await waitUntil(heavyTimeout) { await otherInbox.ends(state.id, with: "20MIB") })
        factory.created[0].emit("\r\nEND-20MIB")
        #expect(await waitUntil(heavyTimeout) { await otherInbox.ends(state.id, with: "END-20MIB") })

        let slow = Channel(descriptor: stalled, inputLimit: Frame.serviceToWindowLimit)
        #expect(try await slow.next()?.kind == .control)
        #expect(try await slow.next()?.kind == .snapshot)
        var snapshots = 0, outputBytes = 0, last = Data(), lastKind = Frame.Kind.output
        while !String(decoding: last.suffix(64), as: UTF8.self).contains("END-20MIB") {
            let frame = try #require(try await slow.next())
            guard let (_, bytes) = frame.terminal else { continue }
            if frame.kind == .snapshot { snapshots += 1 } else { outputBytes += bytes.count }
            last = bytes
            lastKind = frame.kind
        }
        #expect(snapshots == 1)
        // It is taken when the window reads again, not while it is still stalled.
        #expect(lastKind == .snapshot)
        #expect(outputBytes < 12 << 20)

        factory.created[0].emit("afterwards")
        #expect(try await slow.next()?.terminal?.bytes == Data("afterwards".utf8))
        slow.close()
    }

    @Test func `every terminal gets its snapshot, even with large histories and one that never stops printing`() async throws {
        let core = core()
        let (other, _) = try window(core)
        // Two colors per cell make each snapshot pass 3 MB: the three do not fit in the queue together.
        let line = (0..<61).map { "\u{1B}[38;2;200;100;\(100 + $0);48;2;100;100;100mx" }.joined() + "\r\n"
        let block = String(repeating: line, count: 50)
        let ids = [TerminalID(), TerminalID(), TerminalID()]
        for (index, id) in ids.enumerated() {
            _ = try await other.request(.open(id: id, project: UUID(), folder: "/private/tmp", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self)
            for _ in 0..<28 { factory.created[index].emit(block) }
        }

        let descriptor = try connect(core)
        for id in ids { try await attachWithoutReading(descriptor, id) }
        let slow = Channel(descriptor: descriptor, inputLimit: Frame.serviceToWindowLimit)
        var snapshots: [TerminalID: Int] = [:]
        // Gives up when one repeats too much.
        while snapshots.count < ids.count, snapshots.values.allSatisfy({ $0 < 4 }) {
            // Before each read, the service queues all it has to send, and only then the first terminal prints more.
            try await Task.sleep(for: .milliseconds(20))
            _ = try await other.request(.list, as: Session.self).terminals
            factory.created[0].emit("more\r\n")
            _ = try await other.request(.list, as: Session.self).terminals
            let frame = try #require(try await slow.next())
            guard frame.kind == .snapshot, let (id, bytes) = frame.terminal else { continue }
            #expect(bytes.count > 3 << 20)
            snapshots[id, default: 0] += 1
        }
        #expect(snapshots.count == ids.count)
        // The quiet ones lost nothing, so nothing is sent to them again.
        for id in ids.dropFirst() { #expect(snapshots[id] == 1) }
        slow.close()
    }

    @Test func `a terminal that ended with output still queued does not hold the snapshots of the others`() async throws {
        let core = core()
        let (other, otherInbox) = try window(core)
        let a = try await open(other).id, b = try await open(other).id, c = try await open(other).id
        let slow = Channel(descriptor: try connect(core), inputLimit: Frame.serviceToWindowLimit)
        defer { slow.close() }
        for id in [a, b] {
            slow.send(try Message.encode(.attach(id), n: 1))
            #expect(try await slow.next()?.kind == .control)
            #expect(try await slow.next()?.kind == .snapshot)
        }

        // From here on nobody reads. The channel takes about 1 MB ahead, and the rest stays in the service.
        let block = String(repeating: String(repeating: "x", count: 1022) + "\r\n", count: 64)
        for _ in 0..<32 { factory.created[0].emit(block) }
        factory.created[0].exit()
        #expect(await waitUntil(heavyTimeout) { await otherInbox.events.contains(.ended(a)) })
        for _ in 0..<128 { factory.created[1].emit(block) }
        factory.created[1].emit("END-B")
        #expect(await waitUntil(heavyTimeout) { await otherInbox.ends(b, with: "END-B") })

        let inbox = Inbox()
        Task {
            while let frame = try? await slow.next() {
                guard let (id, bytes) = frame.terminal else { continue }
                await inbox.receive(frame.kind == .snapshot ? .snapshot(id, bytes) : .output(id, bytes))
            }
        }
        slow.send(try Message.encode(.attach(c), n: 2))
        try #require(await waitUntil(heavyTimeout) { await inbox.snapshots == [b: 1, c: 1] })
        #expect(await inbox.text[b]?.contains("END-B") == true)
        for index in [1, 2] { factory.created[index].emit("afterwards") }
        for id in [b, c] { #expect(await waitUntil { await inbox.text[id]?.hasSuffix("afterwards") == true }) }
    }

    // MARK: End of the service

    @Test func `shutting down the service closes every terminal before exiting`() async throws {
        let (ended, notify) = AsyncStream.makeStream(of: Void.self)
        let factory = factory
        let (client, _) = try window(core { notify.yield() })
        _ = try await open(client)
        _ = try await open(client)
        _ = try await client.request(.shutdownService, as: Done.self)
        #expect(factory.created.allSatisfy { $0.terminated })
        for await _ in ended { break }
    }

    @Test func `exits only after having no terminal and no window`() async throws {
        let (ended, notify) = AsyncStream.makeStream(of: Void.self)
        let core = core(idleTimeout: .milliseconds(200)) { notify.yield() }
        let finished = Task { for await _ in ended { return ContinuousClock.now }; return ContinuousClock.now }
        await core.start()

        let (client, _) = try window(core)
        _ = try await open(client)
        client.close()
        // With a live terminal, going past the timeout is not enough.
        try await Task.sleep(for: .milliseconds(600))
        let exitedAt = ContinuousClock.now
        factory.created[0].exit()
        #expect(await finished.value >= exitedAt + .milliseconds(200))
    }

    // MARK: A terminal still waiting for its folder

    /// A service where a window asked for a terminal, and the disk only answers once `answered` is set.
    private struct Waiting {
        let core: ServiceCore
        let client: NexoClient
        let serving: Task<Void, Never>
        let id = TerminalID()
        let power = FakePower(pluggedIn: true)
        let answered = Flag(), finished = Flag()
        let opening: Task<TerminalState, any Error>

        init(_ factory: Factory, idleTimeout: Duration = .milliseconds(200), answer: FolderReport) async throws {
            let asked = Flag(), answered = answered, finished = finished, id = id
            core = ServiceCore(
                shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: idleTimeout,
                onFinish: { finished.set() }, power: power,
                opener: { _, _, _, queue throws(NexoError) in factory.create(queue) },
                inspectFolder: { _, _ in
                    asked.set()
                    while !answered.isSet { try? await Task.sleep(for: .milliseconds(5)) }
                    return answer
                }
            )
            let (client, serving) = try windowToClose(core)
            self.client = client
            self.serving = serving
            opening = Task {
                try await client.request(
                    .open(id: id, project: UUID(), folder: "/slow", expectedBranch: nil, grid: defaultGrid), as: TerminalState.self
                )
            }
            try #require(await waitUntil { asked.isSet })
        }

        func closeWindow() async {
            client.close()
            await serving.value
        }
    }

    @Test(arguments: [true, false])
    func `the last window closes while the folder of a terminal is checked, and its shell stays`(quickDisk: Bool) async throws {
        let waiting = try await Waiting(factory, answer: .ready(path: "/slow", git: .notChecked))
        await waiting.closeWindow()
        if !quickDisk {
            // Longer than the timeout. What was asked for is still on its way.
            try await Task.sleep(for: .milliseconds(600))
            #expect(!waiting.finished.isSet)
        }
        waiting.answered.set()
        try #require(await waitUntil { factory.created.count == 1 })
        try await Task.sleep(for: .milliseconds(600))
        #expect(!waiting.finished.isSet)

        let (second, serving) = try windowToClose(waiting.core)
        #expect(try await second.request(.list, as: Session.self).terminals.map(\.id) == [waiting.id])
        second.close()
        await serving.value
        #expect(!factory.created[0].terminated)
        factory.created[0].exit()
        #expect(await waitUntil { waiting.finished.isSet })
    }

    @Test func `half an hour with nothing running does not end a service with a terminal on its way`() async throws {
        let asked = Flag(), answered = Flag(), finished = Flag(), factory = factory
        let core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .milliseconds(50),
            timing: .init(quietLimit: .milliseconds(400), quietCheck: .milliseconds(20)), onFinish: { finished.set() },
            power: FakePower(), opener: { _, _, _, queue throws(NexoError) in factory.create(queue) },
            inspectFolder: { folder, _ in
                if folder == "/slow" {
                    asked.set()
                    while !answered.isSet { try? await Task.sleep(for: .milliseconds(5)) }
                }
                return .ready(path: folder, git: .notChecked)
            }
        )
        let (client, serving) = try windowToClose(core)
        _ = try await open(client)
        client.post(.open(id: TerminalID(), project: UUID(), folder: "/slow", expectedBranch: nil, grid: defaultGrid))
        try #require(await waitUntil { asked.isSet })
        client.close()
        await serving.value
        // Twice as long as an idle shell keeps the service.
        try await Task.sleep(for: .milliseconds(800))
        #expect(!finished.isSet && !factory.created[0].terminated)

        let opened = ContinuousClock.now
        answered.set()
        try #require(await waitUntil { finished.isSet })
        #expect(factory.created.count == 2 && factory.created.allSatisfy(\.terminated))
        // The time starts over with the new terminal.
        #expect(ContinuousClock.now - opened >= .milliseconds(400))
    }

    @Test func `a folder that turns out bad with no window left does not hold the service`() async throws {
        let waiting = try await Waiting(factory, answer: .missing)
        await waiting.closeWindow()
        waiting.answered.set()
        #expect(await waitUntil { waiting.finished.isSet })
        #expect(factory.created.isEmpty)
    }

    @Test func `no shell opens after the service was told to shut down`() async throws {
        let waiting = try await Waiting(factory, idleTimeout: .seconds(60), answer: .ready(path: "/slow", git: .notChecked))
        _ = try await waiting.client.request(.shutdownService, as: Done.self)
        waiting.answered.set()
        await #expect(throws: NexoError.serviceUnavailable) { try await waiting.opening.value }
        #expect(factory.created.isEmpty)
        #expect(await waitUntil { waiting.finished.isSet })
    }

    @Test func `a silent program in a terminal that opened after the window left holds the Mac awake`() async throws {
        let waiting = try await Waiting(factory, answer: .ready(path: "/slow", git: .notChecked))
        await waiting.closeWindow()
        try #require(await waitUntil { await waiting.core.polling == nil })
        waiting.answered.set()
        try #require(await waitUntil { factory.created.count == 1 })
        factory.created[0].inForeground = .program(name: "sleep", agent: nil)
        #expect(await waitUntil(.seconds(20)) { waiting.power.active == 1 })
    }

    /// A window asks to open, and leaves while the branch is still being read.
    private func leaveWhileOpening(_ id: TerminalID, _ core: ServiceCore, _ branches: FakeBranches) async throws {
        let (windowSide, serviceSide) = try socketPair()
        let serving = Task { await core.serve(Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)) }
        let channel = Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)
        let request = Request.open(id: id, project: UUID(), folder: "/private/tmp", expectedBranch: "main", grid: defaultGrid)
        channel.send(try Message.encode(request, n: 1))
        try #require(await waitUntil { branches.readings == 1 })
        channel.close()
        await serving.value
        #expect(factory.created.isEmpty)
    }

    @Test(arguments: [false, true])
    func `a shell that opens after its window left keeps the service alive`(reconnecting: Bool) async throws {
        final class Exits: Sendable {
            let count = Mutex(0)
        }
        let branches = FakeBranches(["/private/tmp": "main"], stuck: ["/private/tmp"])
        let factory = factory, exits = Exits()
        let core = core(idleTimeout: .seconds(1), git: branches.git()) {
            // On a slow machine the time may run out before there is a shell, and then exiting is right.
            if !factory.created.isEmpty { exits.count.withLock { $0 += 1 } }
        }
        let id = TerminalID()
        try await leaveWhileOpening(id, core, branches)
        let second = reconnecting ? try window(core).0 : nil
        branches.release()
        try #require(await waitUntil { factory.created.count == 1 })
        if let second {
            // The window that comes back finds the shell the other one asked for.
            #expect(try await open(second, id).pid == factory.created[0].pid)
            second.close()
        }

        // Longer than the time the service waits while idle.
        try await Task.sleep(for: .seconds(3))
        #expect(exits.count.withLock { $0 } == 0)
        factory.created[0].exit()
        #expect(await waitUntil { exits.count.withLock { $0 } == 1 })
    }

    @Test func `no shell opens when everything ended while the branch was read`() async throws {
        let branches = FakeBranches(["/private/tmp": "main"], stuck: ["/private/tmp"])
        let core = core(git: branches.git())
        let (client, _) = try window(core), (other, _) = try window(core)
        let opening = Task {
            try await client.request(
                .open(id: TerminalID(), project: UUID(), folder: "/private/tmp", expectedBranch: "main", grid: defaultGrid), as: TerminalState.self
            )
        }
        try #require(await waitUntil { branches.readings == 1 })
        #expect(try await other.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        branches.release()
        await #expect(throws: NexoError.serviceUnavailable) { try await opening.value }
        #expect(factory.created.isEmpty)
    }

    @Test func `a shell that opens after its window left still keeps the Mac awake while busy`() async throws {
        let branches = FakeBranches(["/private/tmp": "main"], stuck: ["/private/tmp"]), power = FakePower(pluggedIn: true)
        let core = core(git: branches.git(), power: power)
        try await leaveWhileOpening(TerminalID(), core, branches)
        // With no window and no terminal, the service stops looking at the programs.
        try #require(await waitUntil { await core.polling == nil })
        branches.release()
        try #require(await waitUntil { factory.created.count == 1 })
        factory.created[0].inForeground = .program(name: "npm", agent: nil)
        #expect(await waitUntil(.seconds(20)) { power.active == 1 })
    }
}
