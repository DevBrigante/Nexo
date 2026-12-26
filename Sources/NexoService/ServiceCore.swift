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
    private let inspectFolder: FolderInspecting
    private let idleTimeout: Duration
    private let onFinish: @Sendable () -> Void
    private let power: PowerControl

    private var terminals: [TerminalID: LiveTerminal] = [:]
    private var windows: [ObjectIdentifier: Window] = [:]
    private var palette: Palette?
    private(set) var polling: Task<Void, Never>?
    private var idleCountdown: Task<Void, Never>?
    /// Terminals asked for whose folder is still being checked. The window may leave meanwhile, and they still open.
    private var pendingOpens = 0
    private var isShuttingDown = false

    /// `onFinish` is called when the service spends `idleTimeout` with no terminal, not even one on its way, and no window.
    /// `power` has no default, so that no test keeps the real Mac awake without asking for it.
    init(
        shell: @escaping @Sendable () -> UserShell = { .fromAccount() },
        idleTimeout: Duration = .seconds(5),
        onFinish: @escaping @Sendable () -> Void = {},
        power: any PowerSystem,
        opener: sending @escaping ProcessOpener = PTYProcess.init,
        inspectFolder: @escaping FolderInspecting = FolderInspector.local()
    ) {
        queue = DispatchSerialQueue(label: "nexo.core")
        self.shell = shell
        self.opener = opener
        self.inspectFolder = inspectFolder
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
            isShuttingDown = true
            for id in terminals.keys { remove(id, terminating: true) }
            send(.success(Done()), call.n, window)
            Task {
                // Programs have 2 s to exit before being killed, and only the service can do that.
                try? await Task.sleep(for: .seconds(3))
                onFinish()
            }
        case .list:
            checkProcesses(terminals.keys)
            send(.success(inOrder.map(\.state)), call.n, window)
        case .appearance(let updated):
            send(apply(updated), call.n, window)
        case .open(let id, let project, let folder, let grid):
            pendingOpens += 1
            Task {
                // Starting a shell waits for its folder, and a stuck disk would hold every terminal with it.
                let report = await inspectFolder(folder, .presence)
                pendingOpens -= 1
                if case .ready = report {
                    send(open(id, project, folder, grid), call.n, window)
                } else {
                    send(Result<TerminalState, NexoError>.failure(.invalidFolder), call.n, window)
                }
                // The last window may have left during the wait.
                checkIdle()
                pollProcesses()
            }
        case .attach(let id):
            guard terminals[id] != nil else {
                return send(Result<Done, NexoError>.failure(.unknownTerminal), call.n, window)
            }
            send(.success(Done()), call.n, window)
            window.attached.insert(id)
            sendSnapshots(of: [id], window)
        case .detach(let id):
            window.attached.remove(id)
            window.awaitingSnapshot.removeAll { $0 == id }
            send(.success(Done()), call.n, window)
        case .resize(let id, let grid):
            send(resize(id, grid), call.n, window)
        case .close(let id, let evenIfRunning):
            send(close(id, evenIfRunning), call.n, window)
        case .inspectFolder(let folder, let check):
            Task { send(.success(await inspectFolder(folder, check)), call.n, window) }
        }
    }

    private func send(_ result: Result<some Encodable, NexoError>, _ n: Int, _ window: Window) {
        guard let frame = try? Message.encode(result, n: n) else { return }
        window.channel.send(frame)
    }

    /// Also to the windows that do not show the terminal: they say which projects have something running.
    private func notify(_ event: Event) {
        guard let frame = try? Message.encode(event) else { return }
        for window in windows.values where !window.versionMismatch { window.channel.send(frame) }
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
            case .shell: state.program = nil
            case .program(let name): state.program = name ?? ""
            }
            if let folder = process.currentFolder() { state.folder = folder }
            return state != before
        }
    }

    private var nextOrder = 0
    private var inOrder: [LiveTerminal] { terminals.values.sorted { $0.order < $1.order } }

    private func open(
        _ id: TerminalID, _ project: UUID, _ folder: String, _ grid: Grid
    ) -> Result<TerminalState, NexoError> {
        // Nobody would be left to end the shell.
        guard !isShuttingDown else { return .failure(.serviceUnavailable) }
        if let existing = terminals[id] { return .success(existing.state) }
        guard grid.isValid else { return .failure(.invalidGrid) }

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
                id: id, project: project, pid: process.pid, folder: folder, shell: CleanName.clean(shell.name), program: nil,
                grid: grid
            )
        )
        terminals[id] = terminal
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
            notify(.changed(terminal.state))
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
            checkProcesses([id])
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
        notify(.ended(id))
        for window in windows.values {
            window.attached.remove(id)
            window.awaitingSnapshot.removeAll { $0 == id }
        }
        checkIdle()
    }

    // MARK: Folder and program in use

    /// Right after some output, because that is when a command usually starts or ends.
    private func scheduleCheck(_ terminal: LiveTerminal) {
        guard !terminal.checkScheduled else { return }
        terminal.checkScheduled = true
        let id = terminal.state.id
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            terminals[id]?.checkScheduled = false
            checkProcesses([id])
        }
    }

    /// A `cd` with no output at all must also show in the footer. Without a window, nobody is looking, but a silent
    /// program still decides whether the Mac stays awake. On battery it does not, and nothing wakes the processor.
    private func pollProcesses() {
        guard polling == nil else { return }
        polling = Task {
            while !windows.isEmpty || (power.isPluggedIn && !terminals.isEmpty) {
                checkProcesses(terminals.keys)
                try? await Task.sleep(for: .seconds(2))
            }
            polling = nil
        }
    }

    /// The only place that looks at the processes, so that no window misses a change another one asked about.
    private func checkProcesses(_ ids: some Sequence<TerminalID>) {
        for id in ids {
            guard let terminal = terminals[id], terminal.refresh() else { continue }
            notify(.changed(terminal.state))
        }
        updatePower()
    }

    // MARK: Power

    private func updatePower() {
        power.update(isBusy: terminals.values.contains { $0.state.program != nil })
    }

    private func powerSourceChanged(_ isPluggedIn: Bool) {
        power.isPluggedIn = isPluggedIn
        // Without a window, nobody looked at the programs while on battery.
        checkProcesses(terminals.keys)
        pollProcesses()
    }

    // MARK: End of the service

    private func checkIdle() {
        idleCountdown?.cancel()
        idleCountdown = nil
        guard terminals.isEmpty, windows.isEmpty, pendingOpens == 0 else { return }
        idleCountdown = Task {
            try? await Task.sleep(for: idleTimeout)
            if !Task.isCancelled { onFinish() }
        }
    }
}
