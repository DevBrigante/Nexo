import AppKit
import NexoCanvas
import NexoProtocol

/// Connects the canvas to the service and to the layout file.
///
/// The service says which terminals exist. The layout says where they go. A frame appears only after the service confirms.
@MainActor
final class CanvasController {
    struct Environment {
        /// Returns a channel to the service, starting it if needed. Cancelled when the timeout expires.
        var connect: @Sendable () async throws -> Channel
        var layoutFile: LayoutFile
        var project: UUID
        var home: String
        var clipboard: any Clipboard
        var timeout: Duration = .seconds(5)
    }

    private enum Connection {
        case disconnected
        case connected(NexoClient)
        case noService
        case otherVersion
    }

    let canvasView: CanvasView
    private let environment: Environment
    private let model: CanvasModel
    private var connection = Connection.disconnected
    private var attempt: Task<NexoClient?, Never>?
    /// Each connection has a number: whatever still arrives from an old one is ignored.
    private var generation = 0
    private var notices: [CanvasNotice] = []
    private var newerLayout = false
    private var layoutPending = false
    /// The terminal that had the keyboard when the dialog opened. As in the design, it stays outlined under the dialog.
    private weak var inUseBeforeDialog: TerminalFrameView? {
        didSet {
            oldValue?.keepsOutline = false
            inUseBeforeDialog?.keepsOutline = true
        }
    }

    init(canvasView: CanvasView, environment: Environment) {
        self.canvasView = canvasView
        self.environment = environment
        model = CanvasModel(document: CanvasDocument(id: environment.project))
        canvasView.onDrawArea = { [weak self] frame in
            Task { await self?.openTerminal(at: frame) }
        }
        canvasView.onThemeChange = { [weak self] _ in self?.sendTheme() }
        canvasView.onResize = { [weak self] in self?.placeFrames() }
    }

    var document: CanvasDocument { model.document }

    /// Reads the layout and looks for the terminals that were left open.
    func start() async {
        environment.layoutFile.removeLeftovers()
        switch environment.layoutFile.read() {
        case .current(let document), .recovered(previous: let document?):
            for node in document.nodes { model.add(node.terminal, at: node.frame) }
        case .newerVersion:
            newerLayout = true
            notify(.newerLayout)
        case .missing, .recovered(previous: nil):
            break
        }
        _ = await connect()
    }

    /// The window is about to close. The terminals stay in the service, and nothing here holds back the exit.
    func shutDown() {
        if layoutPending { save() }
        generation += 1
        if case .connected(let client) = connection { client.close() }
        connection = .disconnected
    }

    // MARK: Connection

    /// The client in use, or a new one. `nil` when it failed, and the reason is already on the canvas.
    private func connect() async -> NexoClient? {
        if case .connected(let client) = connection { return client }
        if let attempt { return await attempt.value }
        let newAttempt = Task { await tryConnecting() }
        attempt = newAttempt
        defer { attempt = nil }
        return await newAttempt.value
    }

    private func tryConnecting() async -> NexoClient? {
        generation += 1
        let generation = generation
        let connect = environment.connect
        let receive: @Sendable (ServiceNotice) async -> Void = { [weak self] notice in await self?.receive(notice, generation) }
        let theme = canvasView.theme

        let found = await Self.withTimeout(environment.timeout) {
            while true {
                let client = NexoClient(channel: try await connect(), receive: receive)
                do {
                    let session = try await withTaskCancellationHandler {
                        try await Self.handshake(client, theme)
                    } onCancel: {
                        client.close()
                    }
                    return (client, session)
                } catch NexoError.channelClosed {
                    // The service was exiting for lack of use. The next one will answer.
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }

        guard generation == self.generation else {
            found?.0.close()
            return nil
        }
        guard let (client, session) = found else {
            connection = .noService
            notify(.noService)
            return nil
        }
        guard let session else {
            client.close()
            connection = .otherVersion
            notify(.otherVersion)
            return nil
        }
        connection = .connected(client)
        dismiss(.noService)
        if theme != canvasView.theme { sendTheme() }
        // That session stays on the disk as it is, and so do the places of its terminals.
        if session.previous == .newerVersion { newerLayout = true }
        resume(session.terminals, client)
        return client
    }

    /// The open terminals, or `nil` when the service is of another version. In that case nothing else is asked of it.
    private static func handshake(_ client: NexoClient, _ theme: Theme) async throws -> Session? {
        guard try await client.hello().version == protocolVersion else { return nil }
        _ = try await client.request(.appearance(TerminalPalette.of(theme)), as: Done.self)
        return try await client.request(.list, as: Session.self)
    }

    private static func withTimeout<R: Sendable>(
        _ timeout: Duration, _ work: @escaping @Sendable () async throws -> R
    ) async -> R? {
        await withTaskGroup(of: R?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    /// Shows again what was left open, where it was.
    private func resume(_ alive: [TerminalState], _ client: NexoClient) {
        canvasView.layoutSubtreeIfNeeded()
        let changed = model.reconcile(alive: alive.map(\.id.value), visibleArea: canvasView.bounds)
        // The window opens in its default size, and some terminal may have been placed in a larger one.
        let extent = model.document.nodes.reduce(CGRect.zero) { $0.union($1.frame) }
        (canvasView.window as? CanvasWindow)?.grow(toShow: CGSize(width: extent.maxX, height: extent.maxY))
        let frames = framesInView()
        for state in alive {
            if let frame = frames[state.id.value] { showFrameView(state, client, at: frame) }
        }
        reorder()
        if changed { save() }
        if let front = canvasView.frameViews.last { giveKeyboard(front) }
    }

    private func framesInView() -> [UUID: CGRect] {
        let current = Dictionary(uniqueKeysWithValues: canvasView.frameViews.map { ($0.id.value, $0.frame) })
        let frames = model.framesInView(canvasView.bounds, showing: current)
        return Dictionary(uniqueKeysWithValues: zip(model.document.nodes.map(\.terminal), frames))
    }

    /// In a larger window, as in full screen, each terminal goes back to its saved place. In a smaller one, none is left
    /// out of reach.
    private func placeFrames() {
        let frames = framesInView()
        for frameView in canvasView.frameViews {
            if let frame = frames[frameView.id.value] { frameView.frame = frame }
        }
    }

    private func receive(_ notice: ServiceNotice, _ sourceGeneration: Int) {
        guard sourceGeneration == generation, case .connected = connection else { return }
        switch notice {
        case .snapshot(let id, let bytes): canvasView.frameView(id)?.surface.show(snapshot: bytes)
        case .output(let id, let bytes): canvasView.frameView(id)?.surface.show(output: bytes)
        case .event(.changed(let state)): canvasView.frameView(state.id)?.update(state)
        case .event(.ended(let id)): removeTerminal(id)
        case .event(.storage): break
        case .disconnected: serviceDisconnected()
        }
    }

    private func serviceDisconnected() {
        guard case .connected = connection else { return }
        connection = .disconnected
        canvasView.show(dialog: nil)
        // The next service brings the terminals back, and the document has their places.
        canvasView.frameViews = []
        notify(.serviceStopped)
    }

    /// Goes out in the same turn as the change: a key typed next may make a program ask for the colors, and the
    /// service has to know the new ones by then.
    private func sendTheme() {
        guard case .connected(let client) = connection else { return }
        client.post(.appearance(TerminalPalette.of(canvasView.theme)))
    }

    // MARK: Open

    private func openTerminal(at frame: CGRect) async {
        switch connection {
        // In both cases the reason is still on the canvas, and drawing an area must not create anything.
        case .noService, .otherVersion: return
        case .disconnected, .connected: break
        }
        guard let client = await connect() else { return }
        let sourceGeneration = generation

        let surface = CGSize(width: frame.width, height: frame.height - Metrics.TerminalFrame.header - Metrics.TerminalFrame.footer)
        let request = Request.open(id: TerminalID(), folder: environment.home, grid: TerminalSurface.grid(for: surface))
        let state: TerminalState
        do {
            state = try await client.request(request, as: TerminalState.self)
        } catch {
            guard sourceGeneration == generation else { return }
            if error as? NexoError == .channelClosed { serviceDisconnected() } else { notify(.shellFailedToOpen) }
            return
        }
        guard sourceGeneration == generation, case .connected = connection else { return }
        dismiss(.serviceStopped)
        dismiss(.shellFailedToOpen)
        model.add(state.id.value, at: frame)
        showFrameView(state, client, at: frame)
        reorder()
        save()
        if canvasView.dialog == nil, let frameView = canvasView.frameView(state.id) { giveKeyboard(frameView) }
    }

    private func showFrameView(_ state: TerminalState, _ client: NexoClient, at frame: CGRect) {
        let id = state.id
        let frameView = TerminalFrameView(state: state, theme: canvasView.theme, home: environment.home, clipboard: environment.clipboard)
        frameView.frame = frame
        frameView.surface.onInput = { client.sendInput(id, $0) }
        frameView.surface.onClick = { [weak self] in self?.focus(id) }
        frameView.surface.cursorAbove = { [weak canvasView] in canvasView?.cursorAbove($0) }
        frameView.closeButton.onClick = { [weak self] in self?.requestClose(id) }
        frameView.closeButton.onHover = { [weak self, weak frameView] hovering in
            if let frameView { self?.canvasView.showTip(for: frameView, hovering) }
        }
        canvasView.frameViews.append(frameView)
        Task {
            // The shell may have exited between the response and this request.
            do {
                _ = try await client.request(.attach(id), as: Done.self)
            } catch NexoError.unknownTerminal {
                removeTerminal(id)
            } catch {}
        }
    }

    // MARK: Focus and order

    private func focus(_ id: TerminalID) {
        if model.bringToFront(id.value) {
            reorder()
            save()
        }
        if let frameView = canvasView.frameView(id) { giveKeyboard(frameView) }
    }

    private func giveKeyboard(_ frameView: TerminalFrameView) {
        frameView.surface.takeKeyboard()
    }

    private func reorder() {
        let byID = Dictionary(uniqueKeysWithValues: canvasView.frameViews.map { ($0.id.value, $0) })
        canvasView.frameViews = model.document.nodes.compactMap { byID[$0.terminal] }
    }

    // MARK: Close

    /// ⌘W. Without a focused terminal, does nothing.
    func closeFocused() {
        if let frameView = canvasView.frameViews.first(where: \.isFocused) { requestClose(frameView.id) }
    }

    private func requestClose(_ id: TerminalID) {
        Task { await close(id, evenIfRunning: false) }
    }

    private func close(_ id: TerminalID, evenIfRunning: Bool) async {
        guard case .connected(let client) = connection else { return }
        do {
            switch try await client.request(.close(id, evenIfRunning: evenIfRunning), as: CloseResult.self) {
            case .closed: removeTerminal(id)
            case .busy(let program, let folder): ask(id, program, folder)
            }
        } catch NexoError.unknownTerminal {
            removeTerminal(id)
        } catch {}
    }

    private func ask(_ id: TerminalID, _ program: String?, _ folder: String) {
        guard canvasView.dialog == nil, let frameView = canvasView.frameView(id) else { return }
        inUseBeforeDialog = canvasView.frameViews.first(where: \.isFocused) ?? frameView
        canvasView.show(dialog: DialogView(
            terminal: id, program: program, folder: folder, home: environment.home, theme: canvasView.theme,
            onCancel: { [weak self] in self?.dismissDialog() },
            onConfirm: { [weak self] in
                self?.dismissDialog()
                Task { await self?.close(id, evenIfRunning: true) }
            }
        ))
    }

    /// However the question ends, the keyboard goes back to the terminal in use, if it is still open.
    private func dismissDialog() {
        canvasView.show(dialog: nil)
        if let frameView = inUseBeforeDialog, frameView.window != nil { giveKeyboard(frameView) }
        inUseBeforeDialog = nil
    }

    private func removeTerminal(_ id: TerminalID) {
        canvasView.frameViews.removeAll { $0.id == id }
        if canvasView.dialog?.terminal == id { dismissDialog() }
        if model.remove(id.value) { save() }
    }

    // MARK: Layout and notices

    private func save() {
        guard !newerLayout else { return }
        do {
            try environment.layoutFile.write(model.document)
            layoutPending = false
            dismiss(.layoutNotSaved)
        } catch LayoutError.newerVersion {
            newerLayout = true
            notify(.newerLayout)
        } catch {
            layoutPending = true
            notify(.layoutNotSaved)
        }
    }

    /// The most recent notice shows. The others come back when it leaves.
    private func notify(_ notice: CanvasNotice) {
        notices.removeAll { $0 == notice }
        notices.append(notice)
        showNotice()
    }

    private func dismiss(_ notice: CanvasNotice) {
        notices.removeAll { $0 == notice }
        showNotice()
    }

    private func showNotice() {
        let current = notices.last
        canvasView.show(notice: current) { [weak self] in
            guard let self, let current else { return }
            switch current {
            case .noService:
                dismiss(current)
                connection = .disconnected
                Task { await self.connect() }
            case .layoutNotSaved:
                save()
            case .shellFailedToOpen, .serviceStopped, .newerLayout, .otherVersion:
                dismiss(current)
            }
        }
    }
}
