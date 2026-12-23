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
    private let idleTimeout: Duration
    private let onFinish: @Sendable () -> Void

    private var terminals: [TerminalID: LiveTerminal] = [:]
    private var windows: [ObjectIdentifier: Window] = [:]
    private var palette: Palette?
    private var polling: Task<Void, Never>?
    private var idleCountdown: Task<Void, Never>?

    /// `onFinish` is called when the service spends `idleTimeout` with no terminal and no window.
    public init(
        shell: @escaping @Sendable () -> UserShell = { .fromAccount() },
        idleTimeout: Duration = .seconds(5),
        onFinish: @escaping @Sendable () -> Void = {}
    ) {
        self.init(shell: shell, idleTimeout: idleTimeout, onFinish: onFinish) {
            shell, folder, grid, queue throws(NexoError) in
            try PTYProcess(shell: shell, folder: folder, grid: grid, queue: queue)
        }
    }

    init(
        shell: @escaping @Sendable () -> UserShell,
        idleTimeout: Duration = .seconds(5),
        onFinish: @escaping @Sendable () -> Void = {},
        opener: sending @escaping ProcessOpener
    ) {
        queue = DispatchSerialQueue(label: "nexo.core")
        self.shell = shell
        self.opener = opener
        self.idleTimeout = idleTimeout
        self.onFinish = onFinish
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
        /// The queue filled up and was discarded. Receives again through a snapshot, once it drains.
        var lagging = false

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
            Task { await self?.recover(key) }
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
            for terminal in inOrder { _ = terminal.refresh() }
            send(.success(inOrder.map(\.state)), call.n, window)
        case .appearance(let updated):
            send(apply(updated), call.n, window)
        case .open(let id, let folder, let grid):
            send(open(id, folder, grid), call.n, window)
        case .attach(let id):
            guard let terminal = terminals[id] else {
                return send(Result<Done, NexoError>.failure(.unknownTerminal), call.n, window)
            }
            send(.success(Done()), call.n, window)
            window.attached.insert(id)
            sendSnapshot(terminal, window)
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

    private func sendSnapshot(_ terminal: LiveTerminal, _ window: Window) {
        guard !window.lagging else { return }
        window.channel.send(Frame(kind: .snapshot, terminal: terminal.state.id, bytes: terminal.emulator.snapshot()))
    }

    private func recover(_ key: ObjectIdentifier) {
        guard let window = windows[key], window.lagging else { return }
        window.lagging = false
        for id in window.attached { terminals[id].map { sendSnapshot($0, window) } }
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

    private func open(_ id: TerminalID, _ folder: String, _ grid: Grid) -> Result<TerminalState, NexoError> {
        if let existing = terminals[id] { return .success(existing.state) }
        guard grid.isValid else { return .failure(.invalidGrid) }
        var isFolder: ObjCBool = false
        guard folder.hasPrefix("/"), !folder.utf8.contains(0),
              FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue
        else { return .failure(.invalidFolder) }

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
                id: id, pid: process.pid, folder: folder, shell: CleanName.clean(shell.name), program: nil, grid: grid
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
        for window in windows.values where window.attached.contains(id) && !window.lagging {
            window.channel.send(frame)
            if window.channel.queuedBytes > Self.outputQueueLimit {
                window.lagging = true
                window.channel.discardText()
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
            _ = terminal.refresh()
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
        notify(.ended(id), about: id)
        for window in windows.values { window.attached.remove(id) }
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
            checkProcess(id)
        }
    }

    /// A `cd` with no output at all must also show in the footer. Without a window, nobody is looking.
    private func pollProcesses() {
        guard polling == nil else { return }
        polling = Task {
            while !windows.isEmpty {
                for id in terminals.keys { checkProcess(id) }
                try? await Task.sleep(for: .seconds(2))
            }
            polling = nil
        }
    }

    private func checkProcess(_ id: TerminalID) {
        guard let terminal = terminals[id], terminal.refresh() else { return }
        notify(.changed(terminal.state), about: id)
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
