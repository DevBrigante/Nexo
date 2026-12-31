import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

/// What a service leaves on the disk and the next one brings back, with fake shells.
@Suite(.timeLimit(.minutes(2))) final class SessionTests {
    private let folder = StoreFolder()
    /// Two folders the terminals may be in, and that a test may rename or delete.
    private let place = TestFolder.new("place")
    private var api: String { place.appending(path: "api").path }
    private var docs: String { place.appending(path: "docs").path }

    init() throws {
        for path in [api, docs] { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) }
    }

    deinit {
        folder.cleanUp()
        try? FileManager.default.removeItem(at: place)
    }

    /// 09:18 in this Mac's time zone.
    private static let morning = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9, minute: 18))!

    private final class Shells: @unchecked Sendable {
        let factory = Factory()
        private let lock = NSLock()
        private var _refuses = false
        var refuses: Bool {
            get { lock.withLock { _refuses } }
            set { lock.withLock { _refuses = newValue } }
        }
        private var _exitsAtOnce = false
        /// The shell opens, complains and exits, as one whose configuration ends with an `exec` that fails.
        var exitsAtOnce: Bool {
            get { lock.withLock { _exitsAtOnce } }
            set { lock.withLock { _exitsAtOnce = newValue } }
        }
        var created: [FakeProcess] { factory.created }
    }

    /// One life of the service.
    private struct Service {
        let core: ServiceCore
        let store: TerminalStore
        let shells = Shells()
        let ended: AsyncStream<Void>

        init(
            _ folder: StoreFolder, idleTimeout: Duration = .seconds(60), timing: ServiceCore.Timing = .init(listLimit: .seconds(60)),
            power: FakePower = FakePower(), inspectFolder: @escaping FolderInspecting = FolderInspector.local(),
            using store: TerminalStore? = nil,
            shell: @escaping @Sendable () -> UserShell = { UserShell(path: "/bin/zsh", environment: [:]) }
        ) {
            let (ended, notify) = AsyncStream.makeStream(of: Void.self)
            self.ended = ended
            let shells = shells
            let store = store ?? TerminalStore(folder: folder.url)
            self.store = store
            core = ServiceCore(
                shell: shell, store: store,
                idleTimeout: idleTimeout, timing: timing, now: { morning }, onFinish: { notify.yield() }, power: power,
                opener: { _, path, _, queue throws(NexoError) in
                    if shells.refuses { throw .shellFailedToOpen }
                    let shell = shells.factory.create(queue, folder: path)
                    if shells.exitsAtOnce {
                        shell.emit("no server running\r\n")
                        shell.exit()
                    }
                    return shell
                },
                inspectFolder: inspectFolder
            )
        }

        func window() throws -> (client: NexoClient, inbox: Inbox) {
            let (windowSide, serviceSide) = try socketPair()
            let core = core
            Task { await core.serve(Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit)) }
            let inbox = Inbox()
            let channel = Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)
            return (NexoClient(channel: channel) { await inbox.receive($0) }, inbox)
        }

        func hasEnded() async { for await _ in ended { break } }
    }

    private func list(_ client: NexoClient) async throws -> Session {
        try await client.request(.list, as: Session.self)
    }

    private func open(_ client: NexoClient, _ path: String? = nil, _ grid: Grid = defaultGrid) async throws -> TerminalID {
        let id = TerminalID()
        _ = try await client.request(.open(id: id, project: UUID(), folder: path ?? api, expectedBranch: nil, grid: grid), as: TerminalState.self)
        _ = try await client.request(.attach(id), as: TerminalState.self)
        return id
    }

    private func attach(_ client: NexoClient, _ ids: [TerminalID]) async throws {
        for id in ids { _ = try await client.request(.attach(id), as: TerminalState.self) }
    }

    private func quit(_ client: NexoClient, _ confirmed: [TerminalID] = [], saving: Bool = true) async throws -> QuitResult {
        try await client.request(.quit(confirmed: confirmed, saving: saving), as: QuitResult.self)
    }

    /// Prints and waits until the service has read it.
    private func emit(_ text: String, _ shell: FakeProcess, _ inbox: Inbox, _ id: TerminalID) async throws {
        shell.emit(text)
        let last = try #require(text.split(whereSeparator: \.isNewline).last)
        try #require(await waitUntil { await inbox.text[id]?.contains(last) == true })
    }

    /// What the terminal shows, line by line, and the cells that are not in the gray of the restored text.
    private func lines(_ inbox: Inbox, _ id: TerminalID, _ grid: Grid = defaultGrid) async -> [String] {
        let screen = TerminalEmulator(grid: grid, palette: nil) { _ in }
        _ = screen.feed(Data((await inbox.text[id] ?? "").utf8))
        return String(decoding: screen.savedText(), as: UTF8.self).components(separatedBy: "\n")
    }

    @Test func `a project set aside keeps its entries and text while other shells come and go`() async throws {
        let service = Service(folder), project = UUID(), id = TerminalID()
        let entry = TerminalStore.Entry(id: id, project: project, folder: api, grid: defaultGrid)
        let text = Data("previous session\n".utf8)
        try service.store.saveAll([entry], texts: [id: text])
        let (client, _) = try service.window()
        let held = Request.listKeeping(projects: [project], terminals: [:])
        #expect(try await client.request(held, as: Session.self).terminals.map(\.id) == [id])
        #expect(service.shells.created.isEmpty)
        let other = try await open(client)
        let only = Request.listKeeping(projects: [], terminals: [project: [id]])
        #expect(try await client.request(only, as: Session.self).terminals.map(\.id) == [id, other])
        #expect(service.shells.created.count == 1)
        await #expect(throws: NexoError.unknownTerminal) {
            try await client.request(.reopen(id, folder: self.api), as: TerminalState.self)
        }
        #expect(try await client.request(.close(other, evenIfRunning: true), as: CloseResult.self) == .closed)
        #expect(try await quit(client) == .ended)
        await service.hasEnded()
        let next = Service(folder)
        #expect(next.store.load().entries == [entry])
        #expect(try Data(contentsOf: folder.textFile(id)) == text)
        let (again, inbox) = try next.window()
        _ = try await again.request(only, as: Session.self)
        #expect(next.shells.created.isEmpty)
        #expect(try await list(again).terminals.map(\.situation) == [.live])
        try await attach(again, [id])
        #expect(await waitUntil { await inbox.text[id]?.contains("previous session") == true })
        #expect(next.shells.created.count == 1 && next.shells.created[0].typed.isEmpty)
    }

    @Test func `setting a live terminal aside keeps its program in the quit question and never stops it`() async throws {
        let service = Service(folder)
        let (client, _) = try service.window()
        let id = try await open(client)
        let project = try #require(try await list(client).terminals.first?.project)
        let shell = service.shells.created[0]
        shell.job = .program(name: "build", agent: nil)
        let held = Request.listKeeping(projects: [project], terminals: [:])
        #expect(try await client.request(held, as: Session.self).terminals.first?.program == "build")
        #expect(try await quit(client) == .busy([RunningProgram(id: id, program: "build", folder: api)]))
        #expect(!shell.terminated)
        shell.job = .shell
        #expect(try await client.request(held, as: Session.self).terminals.first?.program == nil)
        #expect(try await list(client).terminals.first?.pid == shell.pid)
        #expect(!shell.terminated && service.shells.created.count == 1)
    }

    @Test(arguments: [true, false])
    func `a kept shell saves pending and later output without moving its entry`(exits: Bool) async throws {
        let service = Service(folder, timing: .init(firstSave: .seconds(60)))
        let (client, inbox) = try service.window()
        let id = try await open(client), shell = service.shells.created[0]
        let state = try #require(try await list(client).terminals.first)
        try #require(await waitUntil { self.folder.text(id) == "" })
        try await emit("pending\r\n", shell, inbox, id)
        shell.inForeground = .program(name: "build", agent: nil)
        let hold = Request.listKeeping(projects: [], terminals: [state.project: [id]])
        _ = try await client.request(hold, as: Session.self)
        shell.folder = docs
        try await emit("finished", shell, inbox, id)
        shell.inForeground = .shell
        #expect(try await client.request(hold, as: Session.self).terminals.first?.folder == docs)
        if exits {
            shell.exit()
            try #require(await waitUntil {
                await inbox.events.contains { if case .changed(let state) = $0 { state.id == id && state.pid == 0 } else { false } }
            })
            #expect(try await client.request(hold, as: Session.self).terminals.map(\.id) == [id])
            #expect(service.shells.created.count == 1)
        }
        #expect(self.folder.text(id) == "")
        #expect(try await quit(client) == .ended)
        await service.hasEnded()
        #expect(folder.text(id) == "pending\nfinished")
        let next = Service(folder)
        let (again, shown) = try next.window()
        let kept = try await again.request(hold, as: Session.self)
        #expect(kept.terminals.map(\.folder) == [api])
        #expect(kept.terminals.first?.grid == state.grid && next.shells.created.isEmpty)
        #expect(try await list(again).terminals.map(\.id) == [id])
        try await attach(again, [id])
        try #require(await waitUntil { await shown.snapshots.count == 1 })
        #expect(await lines(shown, id).prefix(2) == ["pending", "finished"])
        #expect(next.shells.created[0].typed.isEmpty)
    }

    @Test func `a failed exit keeps the saved text and the live shell until the next attempt`() async throws {
        let service = Service(folder, timing: .init(firstSave: .seconds(60), retry: .seconds(60), listLimit: .seconds(60)))
        let project = UUID(), id = TerminalID()
        let entry = TerminalStore.Entry(id: id, project: project, folder: api, grid: defaultGrid)
        try service.store.saveAll([entry], texts: [id: Data("before".utf8)])
        let (client, inbox) = try service.window()
        _ = try await list(client)
        try await attach(client, [id])
        let shell = service.shells.created[0]
        _ = try await client.request(.listKeeping(projects: [project], terminals: [:]), as: Session.self)
        try await emit("after", shell, inbox, id)
        setTextsWritable(false)
        defer { setTextsWritable(true) }
        await #expect(throws: NexoError.storageFailed) { try await self.quit(client) }
        #expect(await waitUntil { await inbox.events.contains(.storage(saved: false)) })
        #expect(folder.text(id) == "before" && !shell.terminated)
        setTextsWritable(true)
        #expect(try await quit(client) == .ended)
        await service.hasEnded()
        let text = try #require(folder.text(id))
        #expect(text.contains("before") && text.contains("after"))
    }

    @Test func `a second window cannot set aside a terminal attached to the first`() async throws {
        let service = Service(folder)
        let (first, inbox) = try service.window()
        let id = try await open(first), shell = service.shells.created[0]
        let project = try #require(try await list(first).terminals.first?.project)
        let (second, _) = try service.window()
        let hold = Request.listKeeping(projects: [project], terminals: [:])
        _ = try await second.request(hold, as: Session.self)
        first.sendInput(id, Data("hello".utf8))
        let grid = Grid(columns: 72, rows: 19)
        #expect(try await first.request(.resize(id, grid), as: TerminalState.self).grid == grid)
        #expect(shell.typed == "hello" && !shell.terminated)
        try await emit("still here", shell, inbox, id)
        _ = try await first.request(.detach(id), as: Done.self)
        _ = try await second.request(hold, as: Session.self)
        await #expect(throws: NexoError.unknownTerminal) {
            try await second.request(.attach(id), as: TerminalState.self)
        }
        #expect(!shell.terminated)
    }

    // MARK: Quit and come back

    @Test func `after quitting, each terminal comes back with its folder, its text in gray, the mark and a new shell`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let wide = try await open(client, api, Grid(columns: 80, rows: 24)), narrow = try await open(client, docs, Grid(columns: 30, rows: 10))
        try await emit("\u{1B}[32mgreen\u{1B}[m\r\nlast one", first.shells.created[0], inbox, wide)
        // A `cd` the window never saw.
        first.shells.created[0].folder = docs
        #expect(try await quit(client) == .ended)
        #expect(first.shells.created.allSatisfy { $0.terminated })
        await first.hasEnded()
        // The window must keep the places of terminals that are coming back.
        #expect(await inbox.events.contains(.ended(wide)) == false)

        let second = Service(folder)
        let (again, shown) = try second.window()
        let session = try await list(again)
        #expect(session.previous == .ok && session.lost == 0)
        #expect(session.terminals.map(\.id) == [wide, narrow])
        #expect(session.terminals.map(\.folder) == [docs, docs])
        #expect(session.terminals.map(\.grid) == [Grid(columns: 80, rows: 24), Grid(columns: 30, rows: 10)])
        #expect(session.terminals.map(\.situation) == [.live, .live])
        #expect(session.terminals.map(\.pid) == second.shells.created.map(\.pid))

        try await attach(again, [wide, narrow])
        #expect(await waitUntil { await shown.snapshots.count == 2 })
        #expect(await lines(shown, wide) == [
            "green", "last one", "", "── Sessão restaurada  ·  09:18 " + String(repeating: "─", count: 12),
        ])
        #expect(await lines(shown, narrow, Grid(columns: 30, rows: 10)) == ["", "── Sessão restaurada  ·  09:18"])
        let bytes = try #require(await shown.text[wide])
        #expect(bytes.contains("90mgreen") && !bytes.contains("32m"))
        // Nothing is typed in the new shell.
        #expect(second.shells.created.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `a zero deadline only reports programs even on an empty service or an idle shell`() async throws {
        let service = Service(folder)
        let (client, _) = try service.window()
        let probe = Request.quit(confirmed: [], saving: false, until: 0)
        await #expect(throws: NexoError.tooLate) { try await client.request(probe, as: QuitResult.self) }
        let a = try await open(client, api), b = try await open(client, docs)
        await #expect(throws: NexoError.tooLate) { try await client.request(probe, as: QuitResult.self) }
        let shells = service.shells.created
        shells[0].job = .program(name: "npm", agent: nil)
        shells[1].inForeground = .program(name: "vim", agent: nil)
        #expect(try await client.request(probe, as: QuitResult.self) == .busy([
            RunningProgram(id: a, program: "npm", folder: api), RunningProgram(id: b, program: "vim", folder: docs),
        ]))
        #expect(shells.allSatisfy { !$0.terminated })
        #expect(try await list(client).terminals.map(\.id) == [a, b])
        #expect(try await quit(client, [a, b]) == .ended)
    }

    @Test func `quitting stops for a program that was not confirmed, and lists all of them`() async throws {
        let service = Service(folder)
        let (client, _) = try service.window()
        let a = try await open(client, api), b = try await open(client, docs), c = try await open(client, docs)
        let shells = service.shells.created
        shells[0].inForeground = .program(name: "claude", agent: nil)
        shells[1].inForeground = .unknown
        // A helper of the prompt does not count.
        shells[2].inBackground = true
        let running = [
            RunningProgram(id: a, program: "claude", folder: api), RunningProgram(id: b, program: nil, folder: docs),
        ]
        #expect(try await quit(client) == .busy(running))

        shells[2].inForeground = .program(name: "vim", agent: nil)
        #expect(try await quit(client, [a, b]) == .busy(running + [RunningProgram(id: c, program: "vim", folder: docs)]))
        #expect(shells.allSatisfy { !$0.terminated })
        #expect(try await list(client).terminals.count == 3)

        // The name may change; what counts is the terminal.
        shells[0].inForeground = .program(name: "node", agent: nil)
        #expect(try await quit(client, [a, b, c]) == .ended)
        #expect(shells.allSatisfy { $0.terminated })
        await service.hasEnded()
    }

    @Test func `a job behind the shell is asked about too, and only the question tells of it`() async throws {
        let service = Service(folder)
        let (client, inbox) = try service.window()
        let a = try await open(client, api), b = try await open(client, docs), c = try await open(client, docs)
        let shells = service.shells.created
        shells[0].job = .program(name: "npm", agent: nil)
        // The one in front is the one the person sees.
        shells[1].inForeground = .program(name: "vim", agent: nil)
        shells[1].job = .program(name: "npm", agent: nil)
        // The system did not tell, and that is not a free shell.
        shells[2].job = .unknown
        func close(_ id: TerminalID, evenIfRunning: Bool = false) async throws -> CloseResult {
            try await client.request(.close(id, evenIfRunning: evenIfRunning), as: CloseResult.self)
        }
        #expect(try await close(a) == .busy(program: "npm", folder: api))
        #expect(try await close(b) == .busy(program: "vim", folder: docs))
        #expect(try await close(c) == .busy(program: nil, folder: docs))
        #expect(try await quit(client, [a, b]) == .busy([
            RunningProgram(id: a, program: "npm", folder: api), RunningProgram(id: b, program: "vim", folder: docs),
            RunningProgram(id: c, program: nil, folder: docs),
        ]))
        #expect(try await client.hello(as: protocolVersion + 1).terminals.map(\.program) == ["npm", "vim", ""])
        // Who is of this version drops the summary, and it says only what is already known.
        #expect(try await client.hello().terminals.map(\.program) == [nil, "vim", nil])
        #expect(try await list(client).terminals.map(\.program) == [nil, "vim", nil])
        #expect(await inbox.states(a).allSatisfy { $0.program == nil })
        #expect(shells.allSatisfy { !$0.terminated })

        // The answer is of the moment of the request.
        shells[0].job = .shell
        #expect(try await close(a) == .closed)
        #expect(try await close(c, evenIfRunning: true) == .closed)
        #expect(try await quit(client, [b]) == .ended)
    }

    /// The text of a closed terminal, which stays on the disk until the test holds the next attempt to delete it. On the way
    /// out that attempt is the last wait for the disk, and it tells the test that the service got there.
    private final class StuckText: Sendable {
        private let state = Mutex((isHeld: false, isWaiting: false))
        private let gate = DispatchSemaphore(value: 0)
        var isWaiting: Bool { state.withLock { $0.isWaiting } }

        func hold() { state.withLock { $0.isHeld = true } }
        func letGo() { gate.signal() }

        func store(in folder: StoreFolder) -> TerminalStore {
            TerminalStore(folder: folder.url, delete: { [self] place, file in passes() && place.remove(file) })
        }

        private func passes() -> Bool {
            let waits = state.withLock { value in
                value.isWaiting = value.isHeld
                return value.isHeld
            }
            if waits {
                gate.wait()
                gate.signal()
            }
            return waits
        }
    }

    /// Only the way out tries again to delete what `closeOne` leaves.
    private func startService(with text: StuckText, quietLimit: Duration = .seconds(600)) -> Service {
        let timing = ServiceCore.Timing(
            retry: .seconds(600), quietLimit: quietLimit, quietCheck: .milliseconds(50), listLimit: .seconds(60)
        )
        return Service(folder, timing: timing, using: text.store(in: folder))
    }

    private func closeOne(_ client: NexoClient, _ inbox: Inbox) async throws {
        let id = try await open(client)
        #expect(try await client.request(.close(id, evenIfRunning: true), as: CloseResult.self) == .closed)
        try #require(await waitUntil { await removals(inbox) == [false] })
    }

    /// The disk may take a while, also when only a text to delete is left for it, and what starts meanwhile was not in the
    /// question.
    @Test(arguments: [true, false], [true, false])
    func `a program that starts while the disk is busy stops the end, and nothing ends`(
        saving: Bool, isBehind: Bool
    ) async throws {
        let text = StuckText(), service = startService(with: text)
        let (client, inbox) = try service.window()
        let a = try await open(client, api), b = try await open(client, docs)
        let shells = service.shells.created
        shells[0].inForeground = .program(name: "npm", agent: nil)
        try await emit("important", shells[1], inbox, b)
        try await closeOne(client, inbox)

        text.hold()
        let quitting = Task { try await client.quit(confirmed: [a], saving: saving, before: .now + .seconds(60)) }
        try #require(await waitUntil { text.isWaiting })
        let vim = Foreground.program(name: "vim", agent: nil)
        if isBehind { shells[1].job = vim } else { shells[1].inForeground = vim }
        text.letGo()
        let running = [
            RunningProgram(id: a, program: "npm", folder: api), RunningProgram(id: b, program: "vim", folder: docs),
        ]
        #expect(try await quitting.value == .busy(running))
        #expect(shells.allSatisfy { !$0.terminated })
        #expect(try await list(client).terminals.map(\.id) == [a, b])
        if saving { #expect(folder.text(b) == "important") }

        #expect(try await quit(client, [a, b], saving: saving) == .ended)
        #expect(shells.allSatisfy { $0.terminated })
    }

    /// macOS gives no time for a question.
    @Test(arguments: [Request.systemExit, .shutdownService])
    func `without a question, a program that starts while the disk is busy ends with the others`(request: Request) async throws {
        let service = Service(folder)
        let (client, _) = try service.window()
        let id = try await open(client)
        let shell = service.shells.created[0]
        let disk = DispatchSemaphore(value: 0)
        service.store.save(text: Data(), of: id) { _ in disk.wait() }
        let checks = shell.checks
        let ending = Task { try await client.request(request, as: IgnoredBody.self) }
        try #require(await waitUntil { shell.checks > checks })
        shell.inForeground = .program(name: "vim", agent: nil)
        disk.signal()
        _ = try await ending.value
        #expect(shell.terminated)
        await service.hasEnded()
    }

    /// Whatever the service answers, as long as it is not an error.
    private struct IgnoredBody: Decodable {
        init(from decoder: any Decoder) {}
    }

    /// The window has already told the person that the service did not answer.
    @Test(arguments: [true, false])
    func `after the time the window gave it, quitting ends nothing`(saving: Bool) async throws {
        let text = StuckText(), service = startService(with: text)
        let (client, inbox) = try service.window()
        let id = try await open(client)
        let shell = service.shells.created[0]
        try await emit("important", shell, inbox, id)
        shell.inForeground = .program(name: "npm", agent: nil)
        try await closeOne(client, inbox)
        // It was waiting in the queue.
        let clock = try await client.request(.clock, as: Int.self)
        await #expect(throws: NexoError.tooLate) {
            try await client.request(.quit(confirmed: [id], saving: saving, until: clock), as: QuitResult.self)
        }
        // The time runs out during the last wait for the disk, so it only helps to look at the clock after it.
        shell.emit("\r\nand more")
        text.hold()
        let limit = ContinuousClock.now + .seconds(1)
        let quitting = Task { try await client.quit(confirmed: [id], saving: saving, before: limit) }
        try #require(await waitUntil { text.isWaiting })
        try await Task.sleep(until: limit)
        text.letGo()
        await #expect(throws: NexoError.tooLate) { try await quitting.value }
        if saving { #expect(folder.text(id) == "important\nand more") }
        #expect(!shell.terminated)
        #expect(try await list(client).terminals.map(\.id) == [id])

        #expect(try await client.quit(confirmed: [id], saving: saving, before: .now + .seconds(60)) == .ended)
        #expect(shell.terminated)
    }

    @Test func `while it ends, the service opens nothing and refuses new windows`() async throws {
        let service = Service(folder)
        let (client, _) = try service.window()
        _ = try await open(client)
        #expect(try await quit(client) == .ended)
        await #expect(throws: NexoError.serviceUnavailable) { try await self.open(client) }
        let (late, inbox) = try service.window()
        await #expect(throws: NexoError.channelClosed) { try await self.list(late) }
        #expect(await waitUntil { await inbox.disconnected })
        #expect(folder.listed.count == 1)
    }

    /// How the service ends right after a terminal was closed.
    enum Ending: CaseIterable {
        case quit, signal, signalWhileQuitting
    }

    /// Only the service kills what ignores the request to exit, and it cannot do that after it has exited.
    @Test(arguments: Ending.allCases)
    func `the service waits for a terminal closed just before it ends`(ending: Ending) async throws {
        // Far longer than the test: only the closed terminal may end the wait.
        let service = Service(folder, timing: .init(endLimit: .seconds(600)))
        let (client, _) = try service.window()
        let closed = try await open(client), stays = try await open(client)
        let stubborn = service.shells.created[0]
        stubborn.ignoresHangUp = true
        #expect(try await client.request(.close(closed, evenIfRunning: true), as: CloseResult.self) == .closed)

        if ending != .signal { #expect(try await quit(client) == .ended) }
        let hasLeft = Mutex(false)
        async let leaving: Void = {
            if ending == .quit { await service.hasEnded() } else { await service.core.prepareToExit() }
            hasLeft.withLock { $0 = true }
        }()
        #expect(await waitUntil { service.shells.created[1].terminated })
        try await Task.sleep(for: .milliseconds(300))
        #expect(!hasLeft.withLock { $0 })
        stubborn.ignoresHangUp = false
        await leaving
        #expect(folder.listed == [stays])
    }

    @Test func `a closed terminal that never exits does not hold the service`() async throws {
        let service = Service(folder, timing: .init(endLimit: .milliseconds(200)))
        let (client, _) = try service.window()
        let closed = try await open(client)
        service.shells.created[0].ignoresHangUp = true
        #expect(try await client.request(.close(closed, evenIfRunning: true), as: CloseResult.self) == .closed)
        #expect(try await quit(client) == .ended)
        await service.hasEnded()
    }

    @Test func `the request every version understands also saves before ending`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let id = try await open(client)
        try await emit("to keep", first.shells.created[0], inbox, id)
        first.shells.created[0].inForeground = .program(name: "npm", agent: nil)
        _ = try await client.request(.shutdownService, as: Done.self)
        await first.hasEnded()
        #expect(folder.text(id) == "to keep")
        #expect(folder.listed == [id])
    }

    @Test func `opening before asking for the list keeps the last session`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let old = try await open(client)
        #expect(try await quit(client) == .ended)

        // One that nobody asked anything leaves the disk alone.
        let ignored = Service(folder)
        await ignored.core.prepareToExit()
        #expect(folder.listed == [old])

        let second = Service(folder)
        let (again, _) = try second.window()
        let new = try await open(again)
        #expect(try await list(again).terminals.map(\.id) == [old, new])
        #expect(await waitUntil { self.folder.listed == [old, new] })
    }

    // MARK: Closed terminals

    @Test func `a closed terminal leaves the disk at once, and one that exited a little later`() async throws {
        let service = Service(folder, timing: .init(exitDelay: .milliseconds(400)))
        let (client, inbox) = try service.window()
        let closed = try await open(client), exited = try await open(client), stays = try await open(client)
        #expect(await waitUntil { self.folder.listed == [closed, exited, stays] })
        // There is a text from the start, even without output.
        #expect(folder.text(closed) == "")
        #expect(try await client.request(.close(closed, evenIfRunning: false), as: CloseResult.self) == .closed)
        #expect(await waitUntil { self.folder.listed == [exited, stays] && self.folder.text(closed) == nil })

        service.shells.created[1].exit()
        #expect(await waitUntil { await inbox.events.contains(.ended(exited)) })
        #expect(try await list(client).terminals.map(\.id) == [stays])
        #expect(folder.listed == [exited, stays])
        #expect(await waitUntil { self.folder.listed == [stays] && self.folder.text(exited) == nil })
    }

    /// The window makes a new id for each terminal, but nothing obliges a client to. Neither the wait after the `exit` nor
    /// the Mac shutting down during it may take the new terminal for the old one.
    @Test(arguments: [true, false])
    func `a terminal that opens with the id of one that has just exited keeps its own text`(shutsDown: Bool) async throws {
        let exitDelay = Duration.seconds(shutsDown ? 60 : 1)
        let service = Service(folder, timing: .init(firstSave: .milliseconds(shutsDown ? 60_000 : 50), exitDelay: exitDelay))
        let (client, inbox) = try service.window()
        let id = try await open(client, api)
        try await emit("old text", service.shells.created[0], inbox, id)
        service.shells.created[0].exit()
        try #require(await waitUntil { await inbox.events.contains(.ended(id)) })

        let state = try await client.request(.open(id: id, project: UUID(), folder: docs, expectedBranch: nil, grid: defaultGrid), as: TerminalState.self)
        _ = try await client.request(.attach(id), as: TerminalState.self)
        try await emit("new text", service.shells.created[1], inbox, id)
        if shutsDown {
            await service.core.prepareToExit()
        } else {
            #expect(await waitUntil { self.folder.text(id) == "new text" })
            try await Task.sleep(for: exitDelay + .milliseconds(200))
            #expect(try await list(client).terminals.map(\.pid) == [state.pid])
        }
        #expect(folder.listed == [id])
        #expect(folder.text(id) == "new text")
    }

    /// The Mac shuts down through the window, when it is open, and through a signal to the service.
    enum ExitCause: CaseIterable {
        case systemExit, signal, quit
    }

    @Test(arguments: ExitCause.allCases)
    func `after an exit, shutting down the Mac keeps the terminal and quitting does not`(cause: ExitCause) async throws {
        let service = Service(folder)
        let (client, inbox) = try service.window()
        let exited = try await open(client), stays = try await open(client)
        try await emit("end of the work", service.shells.created[0], inbox, exited)
        service.shells.created[0].exit()
        try #require(await waitUntil { await inbox.events.contains(.ended(exited)) })
        if cause != .quit {
            if cause == .signal {
                await service.core.prepareToExit()
            } else {
                service.shells.created[1].inForeground = .program(name: "npm", agent: nil)
                #expect(try await client.request(.systemExit, as: QuitResult.self) == .ended)
                await service.hasEnded()
            }
            #expect(folder.listed == [exited, stays])
            #expect(folder.text(exited) == "end of the work")
        } else {
            #expect(try await quit(client) == .ended)
            #expect(folder.listed == [stays])
            #expect(await waitUntil { self.folder.text(exited) == nil })
        }
    }

    // MARK: Saving while in use

    @Test func `the text is saved while the output goes on, and a still terminal is not`() async throws {
        let timing = ServiceCore.Timing(firstSave: .milliseconds(100), saveInterval: .milliseconds(300))
        let service = Service(folder, timing: timing)
        let (client, _) = try service.window()
        let busy = try await open(client), still = try await open(client)
        var line = 0
        for wanted in [1, 20, 40] {
            #expect(await waitUntil {
                line += 1
                service.shells.created[0].emit("line-\(line)\r\n")
                return self.folder.text(busy)?.contains("line-\(wanted)\n") == true
            })
        }
        #expect(folder.text(still) == "")
        // The last line goes too, with no other output after it.
        service.shells.created[0].emit("the end")
        #expect(await waitUntil { self.folder.text(busy)?.hasSuffix("the end") == true })
    }

    @Test func `when the Mac shuts down everything the service read is saved`() async throws {
        let service = Service(folder)
        let (client, inbox) = try service.window()
        let id = try await open(client)
        service.shells.created[0].inForeground = .program(name: "npm", agent: nil)
        // What a full-screen program shows goes below the ordinary text.
        try await emit("one\r\n\u{1B}[?1049h\u{1B}[Htwo", service.shells.created[0], inbox, id)
        await service.core.prepareToExit()
        #expect(folder.text(id) == "one\ntwo")
        #expect(folder.listed == [id])
        #expect(service.shells.created[0].terminated)
        // The shell exits now, and the window must keep its place.
        service.shells.created[0].exit()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await inbox.events.contains(.ended(id)) == false)
    }

    @Test func `a failure to save ends nothing, is told to the windows, and recovers by itself`() async throws {
        let timing = ServiceCore.Timing(firstSave: .milliseconds(50), saveInterval: .milliseconds(50), retry: .milliseconds(100))
        let service = Service(folder, timing: timing)
        let (client, inbox) = try service.window()
        let id = try await open(client)
        #expect(await waitUntil { self.folder.text(id) == "" && self.folder.listed == [id] })
        folder.setWritable(false)
        try await emit("important", service.shells.created[0], inbox, id)
        #expect(await waitUntil { await inbox.events.contains(.storage(saved: false)) })
        await #expect(throws: NexoError.storageFailed) { try await self.quit(client) }
        await #expect(throws: NexoError.storageFailed) { try await client.request(.shutdownService, as: Done.self) }
        #expect(!service.shells.created[0].terminated)
        #expect(try await list(client).terminals.map(\.id) == [id])

        // A window that arrives later hears about it too.
        let (other, told) = try service.window()
        _ = try await list(other)
        #expect(await waitUntil { await told.events == [.storage(saved: false)] })

        folder.setWritable(true)
        #expect(await waitUntil { await inbox.events.last == .storage(saved: true) })
        #expect(await waitUntil { await told.events == [.storage(saved: false), .storage(saved: true)] })
        #expect(folder.text(id) == "important")
        #expect(try await quit(client) == .ended)
    }

    // MARK: Ending for a window of another build

    enum ReplacementChange: CaseIterable {
        case newProgram, changedGroup, changedWhileReading, newTerminal, unknownBefore, unknownAfter, unchanged, programEnded
        case newJob, jobsUnknownBefore, jobsUnknownAfter, jobEnded, idleGainedJob, suspended, inPlaceOfShell
    }

    /// The system does not tell the name of some programs, such as `sudo`.
    @Test(arguments: ReplacementChange.allCases, [Foreground.program(name: "sleep", agent: nil), .unknown])
    func `another build ends only what was open at its hello`(change: ReplacementChange, program: Foreground) async throws {
        let service = Service(folder)
        let (client, inbox) = try service.window()
        let id = try await open(client)
        let shell = service.shells.created[0]
        try await emit("important", shell, inbox, id)
        if change != .newProgram, change != .idleGainedJob {
            shell.inForeground = program
            shell.group = change == .unknownBefore ? nil : 600
        }
        switch change {
        case .jobsUnknownBefore: shell.jobGroups = nil
        case .idleGainedJob: shell.jobGroups = []
        case .suspended: shell.jobGroups = [600]
        default: shell.jobGroups = [700, 701]
        }
        // As after an `exec`.
        if change == .inPlaceOfShell { shell.group = shell.pid }
        // One group before the look at the program, and another after it.
        if change == .changedWhileReading { shell.answerGroups([600, 601]) }
        let snapshot = await service.core.replacementSnapshot()

        switch change {
        case .newProgram:
            shell.inForeground = program
            shell.group = 600
        case .changedGroup: shell.group = 601
        case .newTerminal: _ = try await open(client, docs)
        case .unknownBefore: shell.group = 600
        case .unknownAfter: shell.group = nil
        case .newJob: shell.jobGroups = [700, 702]
        case .jobsUnknownBefore: shell.jobGroups = []
        case .jobsUnknownAfter: shell.jobGroups = nil
        case .jobEnded: shell.jobGroups = [701]
        case .idleGainedJob:
            shell.job = program
            shell.jobGroups = [700]
        case .suspended:
            shell.inForeground = .shell
            shell.group = shell.pid
            shell.job = program
        // What the program starts comes and goes, and is part of it.
        case .inPlaceOfShell: shell.jobGroups = [702]
        case .changedWhileReading, .unchanged: break
        case .programEnded:
            shell.inForeground = .shell
            shell.group = shell.pid
        }

        let result = await service.core.endForReplacement(authorizedBy: { [snapshot] })
        if [.unchanged, .programEnded, .jobEnded, .suspended, .inPlaceOfShell].contains(change) {
            #expect(result == .ended)
            #expect(shell.terminated)
            #expect(folder.text(id) == "important")
            await service.hasEnded()
        } else {
            #expect(result == .notAuthorized)
            #expect(service.shells.created.allSatisfy { !$0.terminated })
            #expect(try await list(client).terminals.contains { $0.id == id })
        }
    }

    enum MeanwhileSaving: CaseIterable { case newProgram, windowGaveUp }

    /// Saving may take a while, and the answer from before is not enough.
    @Test(arguments: MeanwhileSaving.allCases)
    func `what happens while the disk is busy stops the end for another build`(change: MeanwhileSaving) async throws {
        let service = Service(folder), core = service.core, gate = StrangerGate(limit: .seconds(120))
        let (client, inbox) = try service.window()
        let id = try await open(client)
        let shell = service.shells.created[0]
        try await emit("important", shell, inbox, id)

        let (windowSide, serviceSide) = try socketPair()
        let other = Channel(descriptor: windowSide, inputLimit: Frame.serviceToWindowLimit)
        defer { other.close() }
        Task { await gate.serve(Channel(descriptor: serviceSide, inputLimit: Frame.windowToServiceLimit), at: core) }
        other.send(try Message.encode(.hello(version: 8), n: 1))
        try #require(try await other.next() != nil)
        try #require(gate.snapshots().count == 1)

        let disk = DispatchSemaphore(value: 0)
        service.store.save(text: Data(), of: id) { _ in disk.wait() }
        // The service has compared with the hello by the first time it asks. From there to the disk nothing else runs in it, so
        // the next look at the program is the one right before saving.
        let checksAtFirst = Mutex<Int?>(nil)
        let ending = Task {
            await core.endForReplacement(authorizedBy: {
                checksAtFirst.withLock { $0 = $0 ?? shell.checks }
                return gate.snapshots()
            })
        }
        let isSaving = await waitUntil {
            guard let checks = checksAtFirst.withLock({ $0 }) else { return false }
            return shell.checks > checks
        }
        switch change {
        case .newProgram:
            shell.inForeground = .program(name: "sleep", agent: nil)
            shell.group = 600
        case .windowGaveUp:
            other.close()
            #expect(await waitUntil { gate.snapshots().isEmpty })
        }
        disk.signal()

        #expect(isSaving)
        #expect(await ending.value == .notAuthorized)
        #expect(!shell.terminated)
        #expect(try await list(client).terminals.map(\.id) == [id])
        #expect(folder.text(id) == "important")
        #expect(await !inbox.events.contains(.storage(saved: false)))
    }

    /// It has no process yet, and is in no snapshot.
    @Test func `a terminal on its way stops the end for another build`() async throws {
        let disk = StuckDisk()
        defer { disk.isStuck = false }
        let service = Service(folder, inspectFolder: disk.inspecting(docs))
        let (client, _) = try service.window()
        _ = try await open(client, api)
        let snapshot = await service.core.replacementSnapshot()

        disk.isStuck = true
        let late = TerminalID()
        let request = Request.open(id: late, project: UUID(), folder: docs, expectedBranch: nil, grid: defaultGrid)
        let opening = Task { try await client.request(request, as: TerminalState.self) }
        try #require(await waitUntil { disk.asked == 1 })
        #expect(await service.core.endForReplacement(authorizedBy: { [snapshot] }) == .notAuthorized)
        #expect(!service.shells.created[0].terminated)

        disk.isStuck = false
        #expect(try await opening.value.id == late)
        let updated = await service.core.replacementSnapshot()
        #expect(await service.core.endForReplacement(authorizedBy: { [updated] }) == .ended)
        #expect(service.shells.created.count == 2 && service.shells.created.allSatisfy { $0.terminated })
    }

    @Test func `another terminal with the same id is not the one from the hello`() async throws {
        let service = Service(folder)
        let (client, _) = try service.window()
        let id = TerminalID()
        let request = Request.open(id: id, project: UUID(), folder: api, expectedBranch: nil, grid: defaultGrid)
        _ = try await client.request(request, as: TerminalState.self)
        let snapshot = await service.core.replacementSnapshot()
        #expect(try await client.request(.close(id, evenIfRunning: true), as: CloseResult.self) == .closed)
        _ = try await client.request(request, as: TerminalState.self)
        try #require(service.shells.created.count == 2)

        #expect(await service.core.endForReplacement(authorizedBy: { [snapshot] }) == .notAuthorized)
        #expect(!service.shells.created[1].terminated)
        let updated = await service.core.replacementSnapshot()
        #expect(await service.core.endForReplacement(authorizedBy: { [updated] }) == .ended)
        #expect(service.shells.created[1].terminated)
    }

    @Test func `for another build, a refusal saves nothing, and a failure to save is another answer`() async throws {
        let service = Service(folder, timing: .init(firstSave: .seconds(60), retry: .seconds(60)))
        let (client, inbox) = try service.window()
        let id = try await open(client)
        let shell = service.shells.created[0]
        try #require(await waitUntil { self.folder.text(id) == "" && self.folder.listed == [id] })
        let snapshot = await service.core.replacementSnapshot()
        try await emit("important", shell, inbox, id)

        // It is refused before anything goes to the disk.
        shell.inForeground = .program(name: "sleep", agent: nil)
        shell.group = 600
        #expect(await service.core.endForReplacement(authorizedBy: { [snapshot] }) == .notAuthorized)
        #expect(folder.text(id) == "")

        shell.inForeground = .shell
        shell.group = shell.pid
        folder.setWritable(false)
        #expect(await service.core.endForReplacement(authorizedBy: { [snapshot] }) == .notSaved)
        #expect(!shell.terminated)
        #expect(try await list(client).terminals.map(\.id) == [id])

        folder.setWritable(true)
        #expect(await service.core.endForReplacement(authorizedBy: { [snapshot] }) == .ended)
        #expect(shell.terminated)
        #expect(folder.text(id) == "important")
        await service.hasEnded()
    }

    @Test func `a terminal closed right before the end for another build does not come back`() async throws {
        let service = Service(folder, timing: .init(exitDelay: .seconds(60), listLimit: .seconds(60)))
        let (client, inbox) = try service.window()
        let closed = try await open(client), stays = try await open(client)
        let snapshot = await service.core.replacementSnapshot()
        service.shells.created[0].exit()
        try #require(await waitUntil { await inbox.events.contains(.ended(closed)) })
        #expect(await service.core.endForReplacement(authorizedBy: { [snapshot] }) == .ended)
        await service.hasEnded()
        #expect(folder.listed == [stays])
        #expect(!folder.exists(folder.textFile(closed)))
    }

    // MARK: Text of closed terminals

    private func removals(_ inbox: Inbox) async -> [Bool] {
        await inbox.events.compactMap { if case .textRemoval(let done) = $0 { done } else { nil } }
    }

    private func setTextsWritable(_ writable: Bool) { chmod(folder.texts.path, writable ? 0o700 : 0o500) }

    @Test func `a text that cannot be deleted is told for each terminal, and once more when none is left`() async throws {
        let service = Service(folder, timing: .init(retry: .milliseconds(300)))
        let (client, inbox) = try service.window()
        let ids = [try await open(client), try await open(client), try await open(client)]
        try #require(await waitUntil { ids.allSatisfy { folder.exists(folder.textFile($0)) } })
        setTextsWritable(false)
        for (count, id) in ids.prefix(2).enumerated() {
            #expect(try await client.request(.close(id, evenIfRunning: true), as: CloseResult.self) == .closed)
            #expect(await waitUntil { await removals(inbox).count == count + 1 })
        }
        // Another window hears of it right after the list, and the attempts in between say nothing.
        let (other, told) = try service.window()
        _ = try await list(other)
        #expect(await waitUntil { await removals(told) == [false] })
        try await Task.sleep(for: .milliseconds(900))
        #expect(await removals(inbox) == [false, false])

        setTextsWritable(true)
        #expect(await waitUntil(.seconds(12)) { await removals(inbox) == [false, false, true] })
        #expect(await waitUntil { await removals(told) == [false, true] })
        #expect(folder.exists(folder.textFile(ids[2])))
        for id in ids.prefix(2) { #expect(!folder.exists(folder.textFile(id))) }
        // It is over: a later window hears nothing.
        let (late, silent) = try service.window()
        _ = try await list(late)
        _ = try await list(late)
        #expect(await removals(silent).isEmpty)
    }

    @Test(arguments: [true, false])
    func `leaving with a text still to delete works, with one last attempt, and the next opening deletes it`(lastWorks: Bool) async throws {
        let first = Service(folder, timing: .init(retry: .seconds(60)))
        let (client, inbox) = try first.window()
        let closed = try await open(client), stays = try await open(client)
        try #require(await waitUntil { [closed, stays].allSatisfy { folder.exists(folder.textFile($0)) } })
        setTextsWritable(false)
        #expect(try await client.request(.close(closed, evenIfRunning: true), as: CloseResult.self) == .closed)
        #expect(await waitUntil { await removals(inbox) == [false] })
        if lastWorks { setTextsWritable(true) }
        #expect(try await quit(client) == .ended)
        await first.hasEnded()
        #expect(folder.exists(folder.textFile(closed)) == !lastWorks)

        // Still without permission, the next one says so.
        if !lastWorks {
            let second = Service(folder, timing: .init(retry: .seconds(60)))
            let (window, told) = try second.window()
            #expect(try await list(window).terminals.map(\.id) == [stays])
            #expect(await waitUntil { await removals(told) == [false] })
            setTextsWritable(true)
            #expect(try await quit(window) == .ended)
            await second.hasEnded()
        }
        let last = Service(folder)
        let (window, told) = try last.window()
        #expect(try await list(window).terminals.map(\.id) == [stays])
        #expect(!folder.exists(folder.textFile(closed)) && folder.exists(folder.textFile(stays)))
        #expect(await removals(told).isEmpty)
    }

    /// The list cannot be read at first, so only a later save finds that the terminal of this text was closed.
    @Test(arguments: [true, false])
    func `a text still to delete that is found late is told and tried again, also on the way out`(isLeaving: Bool) async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let old = try await open(client), closed = TerminalID()
        #expect(try await quit(client) == .ended)
        try Data("closed".utf8).write(to: folder.textFile(closed))
        try #require(chmod(folder.list.path, 0) == 0)

        let name = folder.textFile(closed).lastPathComponent, attempts = Mutex(0), isStuck = Mutex(true)
        let timing = ServiceCore.Timing(retry: isLeaving ? .seconds(600) : .milliseconds(50), listLimit: .seconds(60))
        let store = TerminalStore(folder: folder.url, delete: { place, file in
            guard file == name else { return place.remove(file) }
            let count = attempts.withLock { value in
                value += 1
                return value
            }
            // The first two are of who finds it.
            let refuses = isLeaving ? count <= 2 : isStuck.withLock { $0 }
            return !refuses && place.remove(file)
        })
        let second = Service(folder, timing: timing, using: store)
        let (window, inbox) = try second.window()
        #expect(try await list(window).previous == .unreadable)
        let new = try await open(window)
        #expect(await waitUntil { await inbox.events.contains(.storage(saved: false)) })
        #expect(await removals(inbox).isEmpty)

        chmod(folder.list.path, 0o600)
        if isLeaving {
            #expect(try await quit(window) == .ended)
            await second.hasEnded()
            #expect(attempts.withLock { $0 } == 3)
        } else {
            #expect(await waitUntil { await removals(inbox) == [false] })
            #expect(folder.exists(folder.textFile(closed)))
            isStuck.withLock { $0 = false }
            #expect(await waitUntil { await removals(inbox) == [false, true] })
        }
        #expect(!folder.exists(folder.textFile(closed)))
        #expect(folder.listed == [old, new] && folder.exists(folder.textFile(old)))
    }

    /// The attempt worked, and its answer waits while the service, saving everything, finds another text that stays.
    @Test func `an attempt that worked does not hide a text that was found after it`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let old = try await open(client), found = folder.textFile(TerminalID())
        #expect(try await quit(client) == .ended)
        try Data("closed".utf8).write(to: found)
        let list = folder.list.path
        try #require(chmod(list, 0) == 0)

        let name = found.lastPathComponent, isStuck = Mutex(true), disk = DispatchSemaphore(value: 0)
        let attempts = Mutex((closed: 0, found: 0))
        let store = TerminalStore(folder: folder.url, delete: { place, file in
            if file == name {
                attempts.withLock { $0.found += 1 }
                return !isStuck.withLock { $0 } && place.remove(file)
            }
            let count = attempts.withLock { value in
                value.closed += 1
                return value.closed
            }
            // The first two are of who closes it, and the third is the attempt.
            if count == 3 { disk.wait() }
            return count > 2 && place.remove(file)
        }, pause: {})
        let second = Service(folder, timing: .init(retry: .milliseconds(50), listLimit: .seconds(60)), using: store)
        let (window, inbox) = try second.window()
        #expect(try await self.list(window).previous == .unreadable)
        let closed = try await open(window)
        #expect(try await window.request(.close(closed, evenIfRunning: true), as: CloseResult.self) == .closed)
        try #require(await waitUntil { attempts.withLock { $0.closed } == 3 })
        #expect(await waitUntil { await removals(inbox) == [false] })

        // Its list goes to the disk before the last session can be read, so only quitting finds the other text.
        let new = try await open(window), shell = second.shells.created[1]
        store.save(text: Data(), of: new) { _ in
            chmod(list, 0o600)
            shell.inForeground = .program(name: "vim", agent: nil)
        }
        let checks = shell.jobChecks
        let quitting = Task { try await window.quit(confirmed: [], saving: true, before: .now + .seconds(60)) }
        // Only quitting looks behind the shell. From there to the disk nothing else runs in the service, and the program is
        // found by its second look, after saving.
        try #require(await waitUntil { shell.jobChecks > checks })
        disk.signal()
        #expect(try await quitting.value == .busy([RunningProgram(id: new, program: "vim", folder: api)]))

        let count = attempts.withLock { $0.found }
        #expect(await waitUntil { attempts.withLock { $0.found } >= count + 2 })
        #expect(await removals(inbox).last == false)
        #expect(folder.exists(found))
        isStuck.withLock { $0 = false }
        #expect(await waitUntil { await removals(inbox).last == true })
        #expect(!folder.exists(found))
        #expect(folder.listed == [old, new])
    }

    @Test func `after quitting fails, saving only the list does not count as recovered`() async throws {
        let service = Service(folder, timing: .init(retry: .milliseconds(50)))
        let (client, inbox) = try service.window()
        let id = try await open(client)
        try #require(await waitUntil { self.folder.text(id) == "" && self.folder.listed == [id] })
        chmod(folder.texts.path, 0o500)
        try await emit("important", service.shells.created[0], inbox, id)
        await #expect(throws: NexoError.storageFailed) { try await self.quit(client) }
        try await Task.sleep(for: .milliseconds(400))
        #expect(await inbox.events.filter { if case .storage = $0 { true } else { false } } == [.storage(saved: false)])
        chmod(folder.texts.path, 0o700)
        #expect(await waitUntil { await inbox.events.last == .storage(saved: true) })
        #expect(folder.text(id) == "important")
    }

    @Test func `quitting without saving keeps what was already on the disk`() async throws {
        let service = Service(folder)
        let (client, inbox) = try service.window()
        let id = try await open(client)
        try #require(await waitUntil { self.folder.text(id) == "" && self.folder.listed == [id] })
        let before = try Data(contentsOf: folder.list)
        folder.setWritable(false)
        try await emit("to lose", service.shells.created[0], inbox, id)
        service.shells.created[0].inForeground = .program(name: "npm", agent: nil)
        #expect(try await quit(client, saving: false) == .busy([RunningProgram(id: id, program: "npm", folder: api)]))
        #expect(try await quit(client, [id], saving: false) == .ended)
        await service.hasEnded()
        #expect(service.shells.created[0].terminated)
        #expect(try Data(contentsOf: folder.list) == before)
        #expect(folder.text(id) == "")
    }

    // MARK: Folder or shell missing

    @Test func `a terminal that comes back has the branch of its folder, and of the one it moves to`() async throws {
        func setBranch(_ name: String, _ path: String) throws {
            let git = URL(filePath: path).appending(path: ".git")
            try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)
            try Data("ref: refs/heads/\(name)\n".utf8).write(to: git.appending(path: "HEAD"))
        }
        try setBranch("main", api)
        try setBranch("fix/timeout", docs)
        let first = Service(folder)
        let (client, _) = try first.window()
        let kept = try await open(client, api), lost = try await open(client, docs)
        #expect(try await quit(client) == .ended)
        let moved = place.appending(path: "docs-new").path
        try FileManager.default.moveItem(atPath: docs, toPath: moved)
        try setBranch("feature/login", moved)

        let (again, shown) = try Service(folder).window()
        func branch(_ id: TerminalID) async throws -> String? {
            try await list(again).terminals.first { $0.id == id }?.branch
        }
        #expect(await waitUntil { (try? await branch(kept)) == "main" })
        #expect(try await branch(lost) == nil)
        try await attach(again, [kept, lost])
        let state = try await again.request(.reopen(lost, folder: moved), as: TerminalState.self)
        #expect(state.situation == .live)
        #expect(await waitUntil { await shown.states(lost).last?.branch == "feature/login" })
    }

    @Test func `without its folder a terminal shows only the text until it gets one`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let lost = try await open(client, api), kept = try await open(client, docs)
        try await emit("from before", first.shells.created[0], inbox, lost)
        #expect(try await quit(client) == .ended)
        let moved = place.appending(path: "api-new").path
        try FileManager.default.moveItem(atPath: api, toPath: moved)

        let second = Service(folder)
        let (again, shown) = try second.window()
        let session = try await list(again)
        #expect(session.terminals.map(\.situation) == [.folderMissing, .live])
        #expect(session.terminals[0].pid == 0 && session.terminals[0].folder == api)
        #expect(second.shells.created.map(\.folder) == [docs])
        try await attach(again, [lost])
        #expect(await waitUntil { await shown.snapshots[lost] == 1 })
        #expect(await lines(shown, lost) == ["from before"])
        #expect(await shown.text[lost]?.contains("\u{1B}[?25l") == true)

        // It still takes a new size, and typing goes nowhere.
        again.sendInput(lost, Data("x".utf8))
        let grid = Grid(columns: 40, rows: 10)
        #expect(try await again.request(.resize(lost, grid), as: TerminalState.self).grid == grid)
        await #expect(throws: NexoError.invalidFolder) {
            try await again.request(.reopen(lost, folder: self.api), as: TerminalState.self)
        }
        let state = try await again.request(.reopen(lost, folder: moved), as: TerminalState.self)
        #expect(state.situation == .live && state.folder == moved && state.pid == second.shells.created[1].pid)
        #expect(await waitUntil { await shown.events.contains(.changed(state)) })
        #expect(await waitUntil { await shown.text[lost]?.contains("Sessão restaurada  ·  09:18") == true })
        #expect(await shown.text[lost]?.contains("\u{1B}[?25h") == true)
        #expect(second.shells.created[1].typed.isEmpty)
        // With a shell, asking again changes nothing.
        #expect(try await again.request(.reopen(lost, folder: docs), as: TerminalState.self) == state)
        await #expect(throws: NexoError.unknownTerminal) {
            try await again.request(.reopen(TerminalID(), folder: self.docs), as: TerminalState.self)
        }

        #expect(try await quit(again) == .ended)
        let third = Service(folder)
        #expect(try await list(try third.window().client).terminals.map(\.folder) == [moved, docs])
        #expect(folder.listed == [lost, kept])
    }

    @Test func `a folder that comes back opens the shell on the next list, and closing without one works`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let a = try await open(client), b = try await open(client)
        #expect(try await quit(client) == .ended)
        try FileManager.default.removeItem(atPath: api)

        let second = Service(folder)
        let (again, _) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.folderMissing, .folderMissing])
        #expect(try await again.request(.close(b, evenIfRunning: false), as: CloseResult.self) == .closed)
        try FileManager.default.createDirectory(atPath: api, withIntermediateDirectories: true)
        #expect(try await list(again).terminals.map(\.situation) == [.live])
        #expect(await waitUntil { self.folder.listed == [a] })
    }

    /// The disk of one folder, which stops answering while `isStuck`.
    private final class StuckDisk: Sendable {
        private let state = Mutex((isStuck: false, asked: 0))
        var isStuck: Bool {
            get { state.withLock { $0.isStuck } }
            set { state.withLock { $0.isStuck = newValue } }
        }
        /// How many questions had to wait.
        var asked: Int { state.withLock { $0.asked } }

        func inspecting(_ stuck: String) -> FolderInspecting {
            let local = FolderInspector.local()
            return { [self] folder, check in
                if folder == stuck, isStuck {
                    state.withLock { $0.asked += 1 }
                    while isStuck { try? await Task.sleep(for: .milliseconds(5)) }
                }
                return await local(folder, check)
            }
        }
    }

    /// The panel of the projects asks for the list every time it opens, and so does each window that arrives.
    @Test(arguments: [true, false])
    func `a disk that does not answer holds only the terminals in it`(sinceStart: Bool) async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let b = try await open(client, api), a = try await open(client, docs)
        #expect(try await quit(client) == .ended)
        if !sinceStart { try FileManager.default.removeItem(atPath: api) }

        let disk = StuckDisk()
        disk.isStuck = sinceStart
        let second = Service(folder, timing: .init(listLimit: .seconds(2)), inspectFolder: disk.inspecting(api))
        let (again, shown) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.folderMissing, .live])
        try await attach(again, [a, b])
        if !sinceStart {
            disk.isStuck = true
            try FileManager.default.createDirectory(atPath: api, withIntermediateDirectories: true)
        }

        let asked = disk.asked
        let panel = Task { try await again.request(.list, as: Session.self) }
        try #require(await waitUntil { disk.asked > asked })
        let shell = second.shells.created[0]
        again.sendInput(a, Data("echo ok\r".utf8))
        #expect(await waitUntil { shell.typed == "echo ok\r" })
        try await emit("ok", shell, shown, a)
        // The list does not wait forever either.
        #expect(try await panel.value.terminals.map(\.situation) == [.folderMissing, .live])
        #expect(disk.isStuck && second.shells.created.count == 1)

        // Late, but it answered.
        disk.isStuck = false
        #expect(await waitUntil { await shown.states(b).last?.situation == .live })
        #expect(second.shells.created.map(\.folder) == [docs, api])
        #expect(try await list(again).terminals.map(\.id) == [b, a])
    }

    @Test func `a shell that waits for its folder opens even if the last window leaves`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let id = try await open(client)
        #expect(try await quit(client) == .ended)

        let disk = StuckDisk()
        disk.isStuck = true
        let second = Service(folder, idleTimeout: .milliseconds(100), inspectFolder: disk.inspecting(api))
        let (again, _) = try second.window()
        let listing = Task { try? await again.request(.list, as: Session.self) }
        try #require(await waitUntil { disk.asked == 1 })
        again.close()
        _ = await listing.value
        // Longer than a service without terminals stays.
        try await Task.sleep(for: .milliseconds(500))
        disk.isStuck = false
        try #require(await waitUntil { second.shells.created.count == 1 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(!second.shells.created[0].terminated)
        #expect(try await list(try second.window().client).terminals.map(\.id) == [id])
    }

    @Test func `quitting while the list waits for a folder opens nothing, and does not say that the terminals are gone`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let id = try await open(client)
        #expect(try await quit(client) == .ended)

        let disk = StuckDisk()
        disk.isStuck = true
        let second = Service(folder, timing: .init(listLimit: .seconds(60)), inspectFolder: disk.inspecting(api))
        let (again, _) = try second.window()
        let listing = Task { try await again.request(.list, as: Session.self) }
        try #require(await waitUntil { disk.asked == 1 })
        #expect(try await quit(again) == .ended)
        disk.isStuck = false
        await #expect(throws: NexoError.serviceUnavailable) { try await listing.value }
        #expect(second.shells.created.isEmpty && folder.listed == [id])
    }

    @Test func `when the shell does not open the text stays, and trying again opens it`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let id = try await open(client)
        try await emit("from before", first.shells.created[0], inbox, id)
        #expect(try await quit(client) == .ended)

        let second = Service(folder)
        second.shells.refuses = true
        let (again, shown) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.shellFailed])
        await #expect(throws: NexoError.shellFailedToOpen) {
            try await again.request(.reopen(id, folder: self.api), as: TerminalState.self)
        }
        try await attach(again, [id])
        #expect(await waitUntil { await shown.snapshots[id] == 1 })
        #expect(await lines(shown, id) == ["from before"])
        second.shells.refuses = false
        #expect(try await again.request(.reopen(id, folder: api), as: TerminalState.self).situation == .live)
        #expect(folder.text(id) == "from before")
    }

    @Test func `a shell that exits by itself over the last session takes no terminal away`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        var ids: [TerminalID] = []
        for index in 0..<3 {
            ids.append(try await open(client))
            try await emit("work \(index)", first.shells.created[index], inbox, ids[index])
        }
        #expect(try await quit(client) == .ended)

        let timing = ServiceCore.Timing(firstSave: .milliseconds(20), saveInterval: .milliseconds(20), exitDelay: .milliseconds(50))
        let second = Service(folder, timing: timing)
        second.shells.exitsAtOnce = true
        let (again, shown) = try second.window()
        _ = try await list(again)
        #expect(await waitUntil { (try? await self.list(again).terminals.map(\.situation)) == [.shellFailed, .shellFailed, .shellFailed] })
        // The window that attaches only now still has the answer that said it was alive.
        for id in ids {
            let state = try await again.request(.attach(id), as: TerminalState.self)
            #expect(state.situation == .shellFailed && state.pid == 0 && state.program == nil)
        }
        #expect(await waitUntil { await shown.snapshots.count == 3 })
        let mark = "── Sessão restaurada  ·  09:18 " + String(repeating: "─", count: 12)
        #expect(await lines(shown, ids[0]) == ["work 0", "", mark, "", "no server running"])
        #expect(await shown.text[ids[0]]?.contains("\u{1B}[?25l") == true)

        // Trying again with the same shell changes nothing, and typing where there is none does not count.
        _ = try await again.request(.reopen(ids[0], folder: api), as: TerminalState.self)
        #expect(await waitUntil { (try? await self.list(again).terminals.first?.situation) == .shellFailed })
        again.sendInput(ids[0], Data("x".utf8))
        try await Task.sleep(for: .milliseconds(300))
        #expect(await !shown.events.contains { if case .ended = $0 { true } else { false } })
        #expect(folder.listed == ids)
        #expect(ids.indices.allSatisfy { folder.text(ids[$0])?.hasPrefix("work \($0)\n") == true })

        second.shells.exitsAtOnce = false
        let state = try await again.request(.reopen(ids[0], folder: api), as: TerminalState.self)
        #expect(state.situation == .live && state.pid == second.shells.created.last?.pid)
        #expect(try await quit(again) == .ended)
        #expect(try await list(try Service(folder).window().client).terminals.map(\.situation) == [.live, .live, .live])
    }

    @Test func `restarts with a shell that clears the screen keep the text once, in every window and on the disk`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let id = try await open(client)
        try await emit("one\r\ntwo", first.shells.created[0], inbox, id)
        #expect(try await quit(client) == .ended)

        let mark = "── Sessão restaurada  ·  09:18 " + String(repeating: "─", count: 12)
        var expected = ["one", "two"]
        for opening in 1...3 {
            let service = Service(folder)
            let (window, shown) = try service.window()
            _ = try await list(window)
            try await attach(window, [id])
            service.shells.created[0].emit("\u{1B}[H\u{1B}[2J\u{1B}[3Jready \(opening)")
            try #require(await waitUntil { await shown.text[id]?.contains("ready \(opening)") == true })
            expected += ["", mark, "", "ready \(opening)"]
            #expect(await lines(shown, id) == expected)

            let (late, seen) = try service.window()
            try await attach(late, [id])
            try #require(await waitUntil { await seen.snapshots[id] == 1 })
            #expect(await lines(seen, id) == expected)
            #expect(try await quit(window) == .ended)
            #expect(folder.text(id) == expected.joined(separator: "\n"))
        }
    }

    @Test func `what is typed before the prompt does not give up the previous text, and a clear at the prompt does`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let id = try await open(client)
        client.sendInput(id, Data("x".utf8))
        try #require(await waitUntil { first.shells.created[0].typed == "x" })
        try await emit("one\r\ntwo", first.shells.created[0], inbox, id)
        #expect(try await quit(client) == .ended)

        let second = Service(folder)
        let (again, shown) = try second.window()
        _ = try await list(again)
        try await attach(again, [id])
        let shell = second.shells.created[0], clear = "\u{1B}[H\u{1B}[2J\u{1B}[3J"
        func press(_ key: String, thenPrint text: String) async throws {
            let typed = shell.typed + key
            again.sendInput(id, Data(key.utf8))
            try #require(await waitUntil { shell.typed == typed })
            shell.emit(clear + text)
            try #require(await waitUntil { await shown.text[id]?.contains(text) == true })
        }
        shell.readingKeys = false
        try await press("a", thenPrint: "opening")
        let mark = "── Sessão restaurada  ·  09:18 " + String(repeating: "─", count: 12)
        #expect(await lines(shown, id) == ["one", "two", "", mark, "", "opening"])
        shell.readingKeys = true
        try await press("b", thenPrint: "in use")
        #expect(await lines(shown, id) == ["in use"])
        // From then on, and in a terminal that was not restored, a key costs nothing more.
        #expect(shell.keyChecks == 2)
        try await press("c", thenPrint: "again")
        #expect(shell.keyChecks == 2)
        #expect(first.shells.created[0].keyChecks == 0)
    }

    /// The shell clears the screen and goes to the prompt, and the first key gets to the service before that output.
    @Test func `a clear still unread when the first key arrives keeps the previous text`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let id = try await open(client)
        try await emit("one\r\ntwo", first.shells.created[0], inbox, id)
        #expect(try await quit(client) == .ended)

        let second = Service(folder)
        let (again, shown) = try second.window()
        _ = try await list(again)
        try await attach(again, [id])
        let shell = second.shells.created[0]
        shell.unread = "\u{1B}[H\u{1B}[2J\u{1B}[3Jprompt"
        again.sendInput(id, Data("a".utf8))
        try #require(await waitUntil { shell.typed == "a" })
        // One already read by then is not delivered by the key.
        shell.emit(shell.unread + " in use")
        try #require(await waitUntil { await shown.text[id]?.contains(" in use") == true })
        let mark = "── Sessão restaurada  ·  09:18 " + String(repeating: "─", count: 12)
        #expect(await lines(shown, id) == ["one", "two", "", mark, "", "prompt in use"])
    }

    @Test func `what a shell leaves on when it exits by itself does not reach the next one`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let id = try await open(client)
        #expect(try await quit(client) == .ended)

        let second = Service(folder)
        let (again, shown) = try second.window()
        _ = try await list(again)
        try await attach(again, [id])
        let shell = second.shells.created[0]
        shell.inForeground = .program(name: "tool", agent: nil)
        try await emit("\u{1B}[?1049h\u{1B}[?1000h\u{1B}[?2004hfull screen", shell, shown, id)
        #expect(try await list(again).terminals.first?.program == "tool")
        // The window sends these by itself when it gets or loses the keyboard. They are not typing.
        again.sendInput(id, Data("\u{1B}[I".utf8))
        again.sendInput(id, Data("\u{1B}[O".utf8))
        #expect(await waitUntil { shell.typed == "\u{1B}[I\u{1B}[O" })
        shell.exit()
        #expect(await waitUntil { await shown.snapshots[id] == 2 })
        #expect(await lines(shown, id).last == "full screen")
        let bytes = try #require(await shown.text[id])
        #expect(!["\u{1B}[?1049h", "\u{1B}[?47h", "\u{1B}[?1000h", "\u{1B}[?2004h"].contains { bytes.contains($0) })
        // Nothing is running there anymore.
        #expect(try await quit(again) == .ended)
        #expect(folder.listed == [id])
    }

    @Test func `an exit typed in a restored terminal closes it, also after a shell that did not stay`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let id = try await open(client), other = try await open(client)
        #expect(try await quit(client) == .ended)

        let second = Service(folder, timing: .init(exitDelay: .milliseconds(50)))
        second.shells.exitsAtOnce = true
        let (again, shown) = try second.window()
        _ = try await list(again)
        try await attach(again, [id, other])
        #expect(await waitUntil { (try? await self.list(again).terminals.map(\.situation)) == [.shellFailed, .shellFailed] })
        second.shells.exitsAtOnce = false
        _ = try await again.request(.reopen(id, folder: api), as: TerminalState.self)
        again.sendInput(id, Data("exit\r".utf8))
        let shell = try #require(second.shells.created.last)
        #expect(await waitUntil { shell.typed == "exit\r" })
        shell.exit()
        #expect(await waitUntil { await shown.events.contains(.ended(id)) })
        #expect(await waitUntil { self.folder.listed == [other] && self.folder.text(id) == nil })
    }

    @Test func `without a window, a service whose shells all exited by themselves does not stay`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let id = try await open(client)
        #expect(try await quit(client) == .ended)

        let second = Service(folder, idleTimeout: .milliseconds(100))
        let (again, _) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.live])
        again.close()
        try await Task.sleep(for: .milliseconds(200))
        second.shells.created[0].exit()
        await second.hasEnded()
        #expect(folder.listed == [id])
    }

    // MARK: Damaged, edited or newer

    @Test func `a session that cannot be read is told once`() async throws {
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.list)
        let service = Service(folder)
        let (client, _) = try service.window()
        #expect(try await list(client) == Session(terminals: [], previous: .unreadable))
        #expect(try await list(client) == Session(terminals: []))
        // The next service finds a good list.
        #expect(await waitUntil { (try? Data(contentsOf: self.folder.list)) != Data("{".utf8) })
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded())
    }

    /// The previous copy only has the first one, and the service stops before there is room on the disk.
    @Test func `a damaged record on a full disk does not take the good terminals away`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let a = try await open(client)
        try #require(await waitUntil { self.folder.listed == [a] })
        let b = try await open(client)
        for (index, id) in [a, b].enumerated() { try await emit("text \(index)", first.shells.created[index], inbox, id) }
        #expect(try await quit(client) == .ended)
        try #require(!String(contentsOf: folder.previous, encoding: .utf8).contains(b.value.uuidString))
        let damaged = try folder.addDamagedRecord()

        // The shell is asked for between reading the list and saving it. Before that, the disk would let the list move.
        let timing = ServiceCore.Timing(firstSave: .seconds(600), retry: .seconds(600), listLimit: .seconds(60))
        let second = Service(folder, timing: timing, shell: { [folder] in
            folder.setWritable(false)
            return UserShell(path: "/bin/zsh", environment: [:])
        })
        let (window, told) = try second.window()
        let session = try await list(window)
        #expect(session.terminals.map(\.id) == [a, b] && session.lost == 1)
        #expect(await waitUntil { await told.events.contains(.storage(saved: false)) })
        #expect(try Data(contentsOf: folder.list) == damaged)
        folder.setWritable(true)

        let third = Service(folder)
        let (again, shown) = try third.window()
        #expect(try await list(again).terminals.map(\.id) == [a, b])
        try await attach(again, [a, b])
        for (index, id) in [a, b].enumerated() {
            #expect(await waitUntil { await shown.text[id]?.contains("text \(index)") == true })
        }
        #expect(try await quit(again) == .ended)
        #expect(folder.listed == [a, b])
        #expect(try Data(contentsOf: folder.corrupted) == damaged)
    }

    /// The disk refuses for longer than the service insists. What the person opens meanwhile cannot be saved, and says so.
    @Test func `a session that cannot be read for a while comes back whole in the next service`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let old = try await open(client)
        try await emit("before", first.shells.created[0], inbox, old)
        #expect(try await quit(client) == .ended)
        let before = try Data(contentsOf: folder.list)
        try #require(chmod(folder.list.path, 0) == 0)

        // Nothing opens, and nothing is left to ask on the way out.
        let second = Service(folder)
        let (idle, _) = try second.window()
        #expect(try await list(idle) == Session(terminals: [], previous: .unreadable))
        #expect(try await quit(idle) == .ended)

        // Only a click tries again.
        let third = Service(folder, timing: .init(retry: .seconds(600), listLimit: .seconds(60)))
        let (busy, told) = try third.window()
        #expect(try await list(busy) == Session(terminals: [], previous: .unreadable))
        let new = try await open(busy)
        #expect(await waitUntil { await told.events.contains(.storage(saved: false)) })
        await #expect(throws: NexoError.storageFailed) { try await self.quit(busy) }
        #expect(!third.shells.created[0].terminated)
        let (other, _) = try third.window()
        #expect(try await list(other).previous == .unreadable)
        #expect(!folder.exists(folder.corrupted))

        chmod(folder.list.path, 0o600)
        #expect(try Data(contentsOf: folder.list) == before && folder.text(old) == "before")
        #expect(try await quit(busy) == .ended)
        #expect(folder.listed == [old, new])

        let last = Service(folder)
        let (again, shown) = try last.window()
        let session = try await list(again)
        #expect(session.previous == .ok && session.lost == 0 && session.terminals.map(\.id) == [old, new])
        try await attach(again, [old])
        #expect(await waitUntil { await shown.text[old]?.contains("before") == true })
        #expect(last.shells.created.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `a text that cannot be read for a while is not replaced by the one of the new shell`() async throws {
        let first = Service(folder)
        let (client, inbox) = try first.window()
        let id = try await open(client)
        try await emit("before", first.shells.created[0], inbox, id)
        #expect(try await quit(client) == .ended)
        let file = folder.textFile(id)
        try #require(chmod(file.path, 0) == 0)

        let second = Service(folder, timing: .init(retry: .seconds(600), listLimit: .seconds(60)))
        let (again, shown) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.live])
        try await attach(again, [id])
        try await emit("after", second.shells.created[0], shown, id)
        await #expect(throws: NexoError.storageFailed) { try await self.quit(again) }
        #expect(!second.shells.created[0].terminated)

        chmod(file.path, 0o600)
        #expect(folder.text(id) == "before")
        #expect(try await quit(again) == .ended)
        let text = try #require(folder.text(id))
        #expect(text.hasPrefix("before\n") && text.contains("Sessão restaurada") && text.hasSuffix("after"))
    }

    @Test func `the terminals whose records are good come back, and the window hears how many did not`() async throws {
        let id = UUID()
        let good = #"{"id":"\#(id)","folder":"\#(docs)","grid":{"columns":62,"rows":13}}"#
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try Data(#"{"version":1,"terminals":[{"id":"x"},\#(good),7]}"#.utf8).write(to: folder.list)
        let session = try await list(try Service(folder).window().client)
        #expect(session.terminals.map(\.id) == [TerminalID(id)])
        #expect(session.previous == .ok && session.lost == 2)
    }

    @Test func `a session of a newer version is never written, not even with terminals in use`() async throws {
        try FileManager.default.createDirectory(at: folder.texts, withIntermediateDirectories: true)
        let newer = Data(#"{"version":99,"terminals":"other"}"#.utf8), text = folder.textFile(TerminalID())
        try newer.write(to: folder.list)
        try Data("old".utf8).write(to: text)
        let timing = ServiceCore.Timing(firstSave: .milliseconds(10), saveInterval: .milliseconds(10), exitDelay: .milliseconds(10))
        let service = Service(folder, timing: timing)
        let (client, inbox) = try service.window()
        for _ in 1...2 { #expect(try await list(client).previous == .newerVersion) }
        let closed = try await open(client), id = try await open(client)
        _ = try await client.request(.close(closed, evenIfRunning: true), as: CloseResult.self)
        try await emit("new", service.shells.created[1], inbox, id)
        try await Task.sleep(for: .milliseconds(200))
        // Another build would promise that they come back.
        let snapshot = await service.core.replacementSnapshot()
        #expect(await service.core.endForReplacement(authorizedBy: { [snapshot] }) == .notSaved)
        #expect(!service.shells.created[1].terminated)
        #expect(try await quit(client) == .ended)
        #expect(try Data(contentsOf: folder.list) == newer)
        #expect(try Data(contentsOf: text) == Data("old".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.texts.path).count == 1)
    }

    @Test func `an edited text is only text, and a missing one leaves only the mark`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let edited = try await open(client), missing = try await open(client)
        #expect(try await quit(client) == .ended)
        try Data("hi\u{1B}]11;?\u{07}\u{1B}[6n\u{1B}[31mred\u{1B}]8;;https://example.com\u{07}link\u{03}".utf8).write(to: folder.textFile(edited))
        try FileManager.default.removeItem(at: folder.textFile(missing))

        let second = Service(folder)
        let (again, shown) = try second.window()
        _ = try await again.request(.appearance(light), as: Done.self)
        _ = try await list(again)
        try await attach(again, [edited, missing])
        #expect(await waitUntil { await shown.snapshots.count == 2 })
        let bytes = try #require(await shown.text[edited])
        #expect(bytes.contains("90mhi") && !bytes.contains("\u{1B}[31m") && !bytes.contains("\u{1B}]"))
        #expect(await lines(shown, missing).count == 2)
        #expect(second.shells.created.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `a terminal with colors of its own has them in the next service too`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let request = Request.open(
            id: TerminalID(), project: UUID(), folder: api, expectedBranch: nil, grid: defaultGrid, palette: light
        )
        _ = try await client.request(request, as: TerminalState.self)
        #expect(try await quit(client) == .ended)

        let second = Service(folder)
        let (again, _) = try second.window()
        _ = try await again.request(.appearance(dark), as: Done.self)
        _ = try await list(again)
        try #require(await waitUntil { second.shells.created.count == 1 })
        second.shells.created[0].emit("\u{1B}]11;?\u{07}")
        #expect(await waitUntil { second.shells.created[0].typed == "\u{1B}]11;rgb:ffff/ffff/ffff\u{07}" })
    }

    @Test func `there are at most 256 terminals, counting those that have just exited`() async throws {
        let service = Service(folder)
        let (client, inbox) = try service.window()
        let first = try await open(client)
        for _ in 1..<256 {
            let request = Request.open(id: TerminalID(), project: UUID(), folder: api, expectedBranch: nil, grid: Grid(columns: 20, rows: 5))
            _ = try await client.request(request, as: TerminalState.self)
        }
        await #expect(throws: NexoError.shellFailedToOpen) { try await self.open(client) }
        #expect(try await list(client).terminals.count == 256)
        #expect(service.shells.created.allSatisfy { !$0.terminated })

        service.shells.created[0].exit()
        try #require(await waitUntil { await inbox.events.contains(.ended(first)) })
        let last = try await open(client)
        #expect(await waitUntil { self.folder.listed.count == 256 && self.folder.listed.last == last })
        #expect(TerminalStore(folder: folder.url).load().entries.count == 256)
    }

    // MARK: Ending by itself

    @Test func `with no window and no program for long enough, the service saves and ends`() async throws {
        let service = Service(folder, timing: .init(quietLimit: .milliseconds(600), quietCheck: .milliseconds(50)))
        let finished = Task { await service.hasEnded(); return ContinuousClock.now }
        let (client, inbox) = try service.window()
        let id = try await open(client)
        let shell = service.shells.created[0]
        try await emit("the work", shell, inbox, id)
        // With a window it never counts.
        try await Task.sleep(for: .milliseconds(900))
        #expect(!shell.terminated)

        shell.inBackground = true
        client.close()
        try await Task.sleep(for: .milliseconds(900))
        #expect(!shell.terminated)
        let quiet = ContinuousClock.now
        shell.inBackground = false
        #expect(await finished.value >= quiet + .milliseconds(550))
        #expect(shell.terminated)
        #expect(folder.text(id) == "the work" && folder.listed == [id])
    }

    @Test func `a program that starts while the disk is busy keeps the service from ending by itself`() async throws {
        let text = StuckText(), service = startService(with: text, quietLimit: .milliseconds(100))
        let (client, inbox) = try service.window()
        let id = try await open(client)
        let shell = service.shells.created[0]
        try await closeOne(client, inbox)
        text.hold()
        client.close()
        try #require(await waitUntil { text.isWaiting })
        shell.inBackground = true
        text.letGo()
        // While it ends, it refuses new windows.
        let (again, _) = try service.window()
        #expect(try await list(again).terminals.map(\.id) == [id])
        #expect(!shell.terminated)

        shell.inBackground = false
        again.close()
        await service.hasEnded()
        #expect(shell.terminated)
    }

    @Test func `without being able to save, it does not end by itself and tries later`() async throws {
        let service = Service(folder, timing: .init(quietLimit: .milliseconds(100), quietCheck: .milliseconds(50)))
        let (client, inbox) = try service.window()
        let id = try await open(client)
        try #require(await waitUntil { self.folder.text(id) == "" && self.folder.listed == [id] })
        folder.setWritable(false)
        try await emit("the work", service.shells.created[0], inbox, id)
        client.close()
        try await Task.sleep(for: .milliseconds(600))
        #expect(!service.shells.created[0].terminated)
        folder.setWritable(true)
        await service.hasEnded()
        #expect(folder.text(id) == "the work")
    }

    @Test func `a terminal without a shell does not keep the service, and stays on the disk`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let id = try await open(client)
        #expect(try await quit(client) == .ended)
        try FileManager.default.removeItem(atPath: api)

        let second = Service(folder, idleTimeout: .milliseconds(100))
        let (again, _) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.folderMissing])
        again.close()
        await second.hasEnded()
        #expect(folder.listed == [id])
    }

    // MARK: Power

    @Test func `a program in a terminal that came back holds the Mac awake, and quitting lets go`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        let id = try await open(client)
        #expect(try await quit(client) == .ended)

        let power = FakePower(pluggedIn: true), second = Service(folder, power: power)
        let (again, _) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.live])
        second.shells.created[0].inForeground = .program(name: "sleep", agent: nil)
        #expect(await waitUntil { power.active == 1 })
        #expect(try await quit(again) == .busy([RunningProgram(id: id, program: "sleep", folder: api)]))
        #expect(power.active == 1)
        #expect(try await quit(again, [id]) == .ended)
        #expect(power.active == 0)
    }

    @Test func `without a window, a terminal without a shell is not checked, not even with the Mac plugged in`() async throws {
        let first = Service(folder)
        let (client, _) = try first.window()
        _ = try await open(client)
        #expect(try await quit(client) == .ended)
        try FileManager.default.removeItem(atPath: api)

        let second = Service(folder, power: FakePower(pluggedIn: true))
        let (again, _) = try second.window()
        #expect(try await list(again).terminals.map(\.situation) == [.folderMissing])
        #expect(await second.core.polling != nil)
        again.close()
        #expect(await waitUntil(.seconds(20)) { await second.core.polling == nil })
    }
}
