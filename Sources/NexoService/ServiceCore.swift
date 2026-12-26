import CNexoPosix
import Dispatch
import Foundation
import NexoProtocol

/// Owner of the terminals. Serves any number of windows and goes on with none.
///
/// Runs on its own queue, the same one that reads the PTYs: output is handled in the order it arrives.
public actor ServiceCore {
    /// Above this in a window's queue, it is cheaper to send a snapshot when it starts reading again.
    static let outputQueueLimit = 8 << 20

    private let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let shell: @Sendable () -> UserShell
    private let opener: ProcessOpener
    private let git: LocalGit
    private let idleTimeout: Duration
    private let onFinish: @Sendable () -> Void
    private let power: PowerControl

    private var terminals: [TerminalID: LiveTerminal] = [:]
    private var windows: [ObjectIdentifier: Window] = [:]
    private var palette: Palette?
    private(set) var polling: Task<Void, Never>?
    private var idleCountdown: Task<Void, Never>?

    /// `onFinish` is called when the service spends `idleTimeout` with no terminal and no window.
    /// `power` has no default, so that no test keeps the real Mac awake without asking for it.
    init(
        shell: @escaping @Sendable () -> UserShell = { .fromAccount() },
        idleTimeout: Duration = .seconds(5),
        onFinish: @escaping @Sendable () -> Void = {},
        git: LocalGit = LocalGit(),
        power: any PowerSystem,
        opener: sending @escaping ProcessOpener = PTYProcess.init
    ) {
        queue = DispatchSerialQueue(label: "nexo.core")
        self.shell = shell
        self.opener = opener
        self.git = git
        self.idleTimeout = idleTimeout
        self.onFinish = onFinish
        self.power = PowerControl(system: power)
        power.monitorSource(on: queue) { [weak self] isPluggedIn in
            self?.assumeIsolated { $0.powerSourceChanged(isPluggedIn) }
        }
    }

    /// Starts counting idle time. Without this, a service no window ever reaches would stay forever.
    public func start() {
        checkIdle()
    }

    // MARK: Windows

    private final class Window {
        let channel: Channel
        var attached: Set<TerminalID> = []
        var versionMismatch = false
        /// Attached, but without output until their snapshot goes out. One at a time and in this order, so that none waits
        /// forever, no matter how many there are or how much they print.
        var awaitingSnapshot: [TerminalID] = []

        init(channel: Channel) {
            self.channel = channel
        }
    }

    /// Serves a window until it closes. An invalid frame ends only this connection.
    public func serve(_ channel: Channel) async {
        let key = ObjectIdentifier(channel)
        let window = Window(channel: channel)
        windows[key] = window
        channel.whenDrained { [weak self] in
            Task { await self?.windowProgressed(key) }
        }
        checkIdle()
        pollProcesses()

        while let frame = try? await channel.next() {
            if frame.kind == .control {
                guard let call = try? Message.readCall(frame.body) else { break }
                respond(call, window)
            } else if frame.kind == .input, let (id, bytes) = frame.terminal {
                if !window.versionMismatch { terminals[id]?.process.send(bytes) }
            } else {
                break
            }
        }

        channel.close()
        windows[key] = nil
        checkIdle()
    }

    private func respond(_ call: Message.Call, _ window: Window) {
        guard let request = call.request else {
            return send(Result<Done, NexoError>.failure(.unknownRequest), call.n, window)
        }
        if window.versionMismatch {
            switch request {
            case .hello, .shutdownService: break
            default: return send(Result<Done, NexoError>.failure(.versionMismatch), call.n, window)
            }
        }

        switch request {
        case .hello(let version):
            window.versionMismatch = version != protocolVersion
            send(.success(HelloResponse(version: protocolVersion, terminals: inOrder.map {
                HelloResponse.Summary(program: $0.state.program, folder: $0.state.folder)
            })), call.n, window)
        case .shutdownService:
            for id in terminals.keys { remove(id, terminating: true) }
            send(.success(Done()), call.n, window)
            Task {
                // Programs have 2 s to exit before being killed, and only the service can do that.
                try? await Task.sleep(for: .seconds(3))
                onFinish()
            }
        case .list:
            check(terminals.keys)
            send(.success(inOrder.map(\.state)), call.n, window)
        case .appearance(let updated):
            send(apply(updated), call.n, window)
        case .inspect(let folder):
            // Reading the branch may take its time, and what the person types meanwhile must go on.
            Task { send(await inspect(folder), call.n, window) }
        case .open(let id, let folder, nil, let grid):
            send(open(id, folder, grid), call.n, window)
        case .open(let id, let folder, let expectedBranch?, let grid):
            Task { send(await open(id, folder, expecting: expectedBranch, grid), call.n, window) }
        case .attach(let id):
            guard let terminal = terminals[id] else {
                return send(Result<TerminalState, NexoError>.failure(.unknownTerminal), call.n, window)
            }
            send(.success(terminal.state), call.n, window)
            window.attached.insert(id)
            sendSnapshots(of: [id], window)
        case .resize(let id, let grid):
            send(resize(id, grid), call.n, window)
        case .close(let id, let evenIfRunning):
            send(close(id, evenIfRunning), call.n, window)
        }
    }

    private func send(_ result: Result<some Encodable, NexoError>, _ n: Int, _ window: Window) {
        guard let frame = try? Message.encode(result, n: n) else { return }
        window.channel.send(frame)
    }

    private func notify(_ event: Event, about id: TerminalID) {
        guard let frame = try? Message.encode(event) else { return }
        for window in windows.values where window.attached.contains(id) { window.channel.send(frame) }
    }

    /// Those already waiting keep their place. One that ended may still have had output in the queue, but has no snapshot,
    /// and the others would wait behind it forever.
    private func sendSnapshots(of ids: Set<TerminalID>, _ window: Window) {
        window.awaitingSnapshot += ids.intersection(window.attached).subtracting(window.awaitingSnapshot)
        sendNextSnapshot(window)
    }

    private func sendNextSnapshot(_ window: Window) {
        guard let id = window.awaitingSnapshot.first, let terminal = terminals[id], window.channel.canTakeSnapshot
        else { return }
        window.awaitingSnapshot.removeFirst()
        window.channel.send(Frame(kind: .snapshot, terminal: id, bytes: terminal.emulator.snapshot()))
    }

    private func windowProgressed(_ key: ObjectIdentifier) {
        if let window = windows[key] { sendNextSnapshot(window) }
    }

    // MARK: Terminals

    private final class LiveTerminal {
        let order: Int
        let process: any TerminalProcess
        let emulator: TerminalEmulator
        var state: TerminalState
        var checkScheduled = false
        /// The folder whose branch is being read now.
        var readingBranchOf: String?

        init(order: Int, process: any TerminalProcess, emulator: TerminalEmulator, state: TerminalState) {
            self.order = order
            self.process = process
            self.emulator = emulator
            self.state = state
        }

        /// Reads the folder and the program again. True if something changed.
        func refresh() -> Bool {
            let before = state
            switch process.foreground() {
            case .shell:
                state.program = nil
                state.agent = nil
            case .program(let name, let agent):
                state.program = name ?? ""
                state.agent = agent
            }
            if let folder = process.currentFolder(), folder != state.folder {
                state.folder = folder
                // It belongs to the folder before. The one of the new folder comes with its reading.
                state.branch = nil
            }
            return state != before
        }
    }

    private var nextOrder = 0
    private var inOrder: [LiveTerminal] { terminals.values.sorted { $0.order < $1.order } }

    private static func isFolder(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        return path.hasPrefix("/") && !path.utf8.contains(0)
            && FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private func inspect(_ folder: String) async -> Result<FolderInfo, NexoError> {
        guard Self.isFolder(folder) else { return .failure(.invalidFolder) }
        return .success(FolderInfo(branch: await git.head(of: folder)))
    }

    private func open(
        _ id: TerminalID, _ folder: String, expecting branch: String, _ grid: Grid
    ) async -> Result<TerminalState, NexoError> {
        // What needs no reading is answered by `open` itself, with the error of always.
        if terminals[id] == nil, grid.isValid, Self.isFolder(folder) {
            let current = await git.head(of: folder)
            // The same id may have opened meanwhile, and then there is nothing left to check.
            guard terminals[id] != nil || current == branch else { return .failure(.destinationChanged) }
        }
        return open(id, folder, grid)
    }

    private func open(_ id: TerminalID, _ folder: String, _ grid: Grid) -> Result<TerminalState, NexoError> {
        if let existing = terminals[id] { return .success(existing.state) }
        guard grid.isValid else { return .failure(.invalidGrid) }
        guard Self.isFolder(folder) else { return .failure(.invalidFolder) }

        let shell = shell()
        let process: any TerminalProcess
        do {
            process = try opener(shell, folder, grid, queue)
        } catch {
            return .failure(error)
        }
        nextOrder += 1
        let terminal = LiveTerminal(
            order: nextOrder,
            process: process,
            emulator: TerminalEmulator(grid: grid, palette: palette) { [weak process] in process?.send($0) },
            state: TerminalState(
                id: id, pid: process.pid, folder: folder, branch: nil, shell: CleanName.clean(shell.name), agent: nil,
                program: nil, grid: grid
            )
        )
        terminals[id] = terminal
        // The window may have left while the branch was read, and then the service was already on its way out.
        checkIdle()
        pollProcesses()
        readBranch(terminal)
        process.monitor(
            onOutput: { bytes in self.assumeIsolated { $0.didOutput(bytes, from: id) } },
            onFinish: { self.assumeIsolated { $0.remove(id, terminating: false) } }
        )
        return .success(terminal.state)
    }

    private func didOutput(_ bytes: Data, from id: TerminalID) {
        guard let terminal = terminals[id] else { return }
        let forWindows = terminal.emulator.feed(bytes)
        scheduleCheck(terminal)
        guard !forWindows.isEmpty else { return }

        let frame = Frame(kind: .output, terminal: id, bytes: forWindows)
        for window in windows.values where window.attached.contains(id) && !window.awaitingSnapshot.contains(id) {
            window.channel.send(frame)
            if window.channel.queuedBytes > Self.outputQueueLimit {
                sendSnapshots(of: window.channel.discardOutput(), window)
            }
        }
    }

    private func resize(_ id: TerminalID, _ grid: Grid) -> Result<TerminalState, NexoError> {
        guard let terminal = terminals[id] else { return .failure(.unknownTerminal) }
        guard grid.isValid else { return .failure(.invalidGrid) }
        if grid != terminal.state.grid {
            terminal.process.resize(grid)
            terminal.emulator.resize(grid)
            terminal.state.grid = grid
            notify(.changed(terminal.state), about: id)
        }
        return .success(terminal.state)
    }

    private func apply(_ updated: Palette) -> Result<Done, NexoError> {
        guard updated.isValid else { return .failure(.invalidPalette) }
        palette = updated
        for terminal in terminals.values { terminal.emulator.apply(updated) }
        return .success(Done())
    }

    private func close(_ id: TerminalID, _ evenIfRunning: Bool) -> Result<CloseResult, NexoError> {
        guard let terminal = terminals[id] else { return .failure(.unknownTerminal) }
        if !evenIfRunning {
            check([id])
            if let program = terminal.state.program {
                return .success(.busy(program: program.isEmpty ? nil : program, folder: terminal.state.folder))
            }
        }
        remove(id, terminating: true)
        return .success(.closed)
    }

    private func remove(_ id: TerminalID, terminating: Bool) {
        guard let terminal = terminals.removeValue(forKey: id) else { return }
        if terminating { terminal.process.terminate() }
        updatePower()
        notify(.ended(id), about: id)
        for window in windows.values {
            window.attached.remove(id)
            window.awaitingSnapshot.removeAll { $0 == id }
        }
        checkIdle()
    }

    // MARK: Folder, branch and program in use

    /// Right after some output, because that is when a command usually starts or ends.
    private func scheduleCheck(_ terminal: LiveTerminal) {
        guard !terminal.checkScheduled else { return }
        terminal.checkScheduled = true
        let id = terminal.state.id
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            terminals[id]?.checkScheduled = false
            check([id])
        }
    }

    /// A `cd` with no output at all must also show in the footer. Without a window, nobody is looking, but a silent
    /// program still decides whether the Mac stays awake. On battery it does not, and nothing wakes the processor.
    private func pollProcesses() {
        guard polling == nil else { return }
        polling = Task {
            while !windows.isEmpty || (power.isPluggedIn && !terminals.isEmpty) {
                check(terminals.keys)
                try? await Task.sleep(for: .seconds(2))
            }
            polling = nil
        }
    }

    /// The windows are told of every change, no matter who asked to look.
    private func check(_ ids: some Sequence<TerminalID>) {
        for id in ids {
            guard let terminal = terminals[id] else { continue }
            if terminal.refresh() { notify(.changed(terminal.state), about: id) }
            // Without a window, only the program matters, and it is no reason to keep going to the disk.
            if !windows.isEmpty { readBranch(terminal) }
        }
        updatePower()
    }

    /// One reading at a time for each folder. A new folder does not wait for the one before, whose answer is dropped.
    private func readBranch(_ terminal: LiveTerminal) {
        let id = terminal.state.id, folder = terminal.state.folder
        guard terminal.readingBranchOf != folder else { return }
        terminal.readingBranchOf = folder
        Task {
            let branch = await git.head(of: folder)
            guard let terminal = terminals[id], terminal.readingBranchOf == folder else { return }
            terminal.readingBranchOf = nil
            guard terminal.state.folder == folder, terminal.state.branch != branch else { return }
            terminal.state.branch = branch
            notify(.changed(terminal.state), about: id)
        }
    }

    // MARK: Power

    private func updatePower() {
        power.update(isBusy: terminals.values.contains { $0.state.program != nil })
    }

    private func powerSourceChanged(_ isPluggedIn: Bool) {
        power.isPluggedIn = isPluggedIn
        // Without a window, nobody looked at the programs while on battery.
        check(terminals.keys)
        pollProcesses()
    }

    // MARK: End of the service

    private func checkIdle() {
        idleCountdown?.cancel()
        idleCountdown = nil
        guard terminals.isEmpty, windows.isEmpty else { return }
        idleCountdown = Task {
            try? await Task.sleep(for: idleTimeout)
            if !Task.isCancelled { onFinish() }
        }
    }
}
