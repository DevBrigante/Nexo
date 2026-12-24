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
        var versionSwitchTimeout: Duration = .seconds(10)
        var quit: @MainActor () -> Void = { NSApplication.shared.terminate(nil) }
    }

    private enum Connection {
        case disconnected
        case connected(NexoClient)
        case noService
        case otherVersion(NexoClient)
        case replacingVersion(NexoClient)
        case otherVersionFailed
    }

    private enum Handshake: Sendable {
        case ready([TerminalState])
        case otherVersion(HelloResponse)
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
    /// Terminals that already received a live `.changed` event; a late `attach` response must not overwrite it.
    private var receivedChange: Set<TerminalID> = []
    /// Inspection state for the dashed preview and `expectedBranch`.
    private var inspectGeneration = 0
    private var drawingBranch: String?
    /// Signalled when an old-version service closes the connection during replacement.
    private var replacingDisconnected = false
    private var onReplacingDisconnect: (() -> Void)?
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
        canvasView.setPreviewDestination(folder: abbreviatedHome, branch: nil)
        canvasView.onDrawArea = { [weak self] frame in
            guard let self else { return }
            let expectedBranch = self.drawingBranch
            self.drawingBranch = nil
            Task { await self.openTerminal(at: frame, expectedBranch: expectedBranch) }
        }
        canvasView.onToolChange = { [weak self] active in
            self?.toolChanged(active)
        }
        canvasView.onStartDrawing = { [weak self] in
            self?.startDrawing()
        }
        canvasView.onThemeChange = { [weak self] _ in self?.sendTheme() }
        canvasView.onResize = { [weak self] in self?.placeFrames() }
    }

    private var abbreviatedHome: String {
        CleanName.withoutControls(TerminalFrameView.abbreviate(environment.home, home: environment.home))
    }

    var document: CanvasDocument { model.document }

    /// Reads the layout and looks for the terminals that stayed alive.
    func start() async {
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
        switch connection {
        case .connected(let client), .otherVersion(let client), .replacingVersion(let client):
            client.close()
        case .disconnected, .noService, .otherVersionFailed:
            break
        }
        connection = .disconnected
        let wake = onReplacingDisconnect
        onReplacingDisconnect = nil
        wake?()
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
        while true {
            generation += 1
            let sourceGeneration = generation
            let connect = environment.connect
            let receive: @Sendable (ServiceNotice) async -> Void = { [weak self] notice in await self?.receive(notice, sourceGeneration) }
            let theme = canvasView.theme

            let found = await Self.withTimeout(environment.timeout) {
                while true {
                    let client = NexoClient(channel: try await connect(), receive: receive)
                    do {
                        let result = try await withTaskCancellationHandler {
                            try await Self.handshake(client, theme)
                        } onCancel: {
                            client.close()
                        }
                        return (client, result)
                    } catch NexoError.channelClosed {
                        // The service was exiting for lack of use. The next one will answer.
                        try await Task.sleep(for: .milliseconds(50))
                    }
                }
            }

            guard sourceGeneration == generation else {
                found?.0.close()
                return nil
            }
            guard let (client, result) = found else {
                connection = .noService
                notify(.noService)
                return nil
            }
            switch result {
            case .ready(let alive):
                connection = .connected(client)
                dismiss(.noService)
                dismiss(.otherVersion)
                if theme != canvasView.theme { sendTheme() }
                resume(alive, client)
                return client
            case .otherVersion(let hello):
                if hello.terminals.isEmpty {
                    guard await replaceOtherVersion(client, generation: sourceGeneration) else { return nil }
                    continue
                }
                connection = .otherVersion(client)
                showOtherVersionDialog(client: client, terminals: hello.terminals, generation: sourceGeneration)
                return nil
            }
        }
    }

    private static func handshake(_ client: NexoClient, _ theme: Theme) async throws -> Handshake {
        let hello = try await client.hello()
        guard hello.version == protocolVersion else { return .otherVersion(hello) }
        _ = try await client.request(.appearance(TerminalPalette.of(theme)), as: Done.self)
        return .ready(try await client.request(.list, as: [TerminalState].self))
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

    private func showOtherVersionDialog(client: NexoClient, terminals: [HelloResponse.Summary], generation sourceGeneration: Int) {
        var shownText = DialogView.describeOtherVersion(terminals, home: environment.home)
        var checking = false
        let dialog = DialogView.otherVersion(
            terminals: terminals, home: environment.home, theme: canvasView.theme,
            onCancel: { [weak self] in self?.environment.quit() },
            onConfirm: { [weak self] in
                guard let self, !checking else { return }
                checking = true
                Task { @MainActor in
                    defer { checking = false }
                    guard sourceGeneration == self.generation, case .otherVersion = self.connection else { return }
                    let latest: HelloResponse
                    do {
                        latest = try await client.hello()
                    } catch {
                        guard sourceGeneration == self.generation, case .otherVersion = self.connection else { return }
                        self.canvasView.show(dialog: nil)
                        client.close()
                        self.connection = .disconnected
                        _ = await self.connect()
                        return
                    }
                    guard sourceGeneration == self.generation, case .otherVersion = self.connection else { return }
                    if latest.version == protocolVersion {
                        self.canvasView.show(dialog: nil)
                        client.close()
                        self.connection = .disconnected
                        _ = await self.connect()
                        return
                    }
                    if !latest.terminals.isEmpty {
                        let latestText = DialogView.describeOtherVersion(latest.terminals, home: self.environment.home)
                        if latestText != shownText {
                            shownText = latestText
                            self.canvasView.dialog?.update(text: latestText)
                            return
                        }
                    }
                    if await self.replaceOtherVersion(client, generation: sourceGeneration) {
                        _ = await self.connect()
                    }
                }
            }
        )
        canvasView.show(dialog: dialog)
    }

    /// Asks the old-version service to exit and waits for its channel to close. Returns `true` when ready to reconnect.
    private func replaceOtherVersion(_ client: NexoClient, generation sourceGeneration: Int) async -> Bool {
        connection = .replacingVersion(client)
        canvasView.show(dialog: nil)
        replacingDisconnected = false
        _ = try? await client.request(.shutdownService, as: Done.self)
        guard sourceGeneration == generation else {
            client.close()
            return false
        }
        if !replacingDisconnected {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if replacingDisconnected || sourceGeneration != generation {
                    continuation.resume()
                    return
                }
                var resumed = false
                @MainActor func finish() {
                    guard !resumed else { return }
                    resumed = true
                    self.onReplacingDisconnect = nil
                    continuation.resume()
                }
                onReplacingDisconnect = finish
                Task { @MainActor [timeout = environment.versionSwitchTimeout] in
                    try? await Task.sleep(for: timeout)
                    finish()
                }
            }
        }
        guard sourceGeneration == generation else {
            client.close()
            return false
        }
        client.close()
        if replacingDisconnected {
            connection = .disconnected
            return true
        }
        connection = .otherVersionFailed
        notify(.otherVersion)
        return false
    }

    /// Shows again what was left open, where it was.
    private func resume(_ alive: [TerminalState], _ client: NexoClient) {
        canvasView.layoutSubtreeIfNeeded()
        receivedChange.removeAll()
        let changed = model.reconcile(
            alive: alive.map { ($0.id.value, TerminalFrameView.size(for: $0.grid)) },
            visibleArea: canvasView.bounds
        )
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
        guard sourceGeneration == generation else { return }
        if case .disconnected = notice {
            switch connection {
            case .connected:
                serviceDisconnected()
            case .otherVersion:
                canvasView.show(dialog: nil)
                connection = .disconnected
                Task { _ = await self.connect() }
            case .replacingVersion:
                replacingDisconnected = true
                let wake = onReplacingDisconnect
                onReplacingDisconnect = nil
                wake?()
            case .disconnected, .noService, .otherVersionFailed:
                break
            }
            return
        }
        guard case .connected = connection else { return }
        switch notice {
        case .snapshot(let id, let bytes): canvasView.frameView(id)?.surface.show(snapshot: bytes)
        case .output(let id, let bytes): canvasView.frameView(id)?.surface.show(output: bytes)
        case .event(.changed(let state)):
            receivedChange.insert(state.id)
            canvasView.frameView(state.id)?.update(state)
        case .event(.ended(let id)): removeTerminal(id)
        case .disconnected: break
        }
    }

    private func serviceDisconnected() {
        guard case .connected = connection else { return }
        connection = .disconnected
        receivedChange.removeAll()
        canvasView.show(dialog: nil)
        model.removeAll()
        canvasView.frameViews = []
        notify(.serviceStopped)
    }

    /// Goes out in the same turn as the change: a key typed next may make a program ask for the colors, and the
    /// service has to know the new ones by then.
    private func sendTheme() {
        guard case .connected(let client) = connection else { return }
        client.post(.appearance(TerminalPalette.of(canvasView.theme)))
    }

    // MARK: Preview inspection

    private func toolChanged(_ active: Bool) {
        inspectGeneration += 1
        drawingBranch = nil
        canvasView.setPreviewDestination(folder: abbreviatedHome, branch: nil)
        if active { inspectDestination(forStroke: false) }
    }

    private func startDrawing() {
        drawingBranch = nil
        inspectDestination(forStroke: true)
    }

    private func inspectDestination(forStroke: Bool) {
        guard case .connected(let client) = connection else { return }
        inspectGeneration += 1
        let current = inspectGeneration
        let sourceGeneration = generation
        let folder = environment.home
        Task {
            guard let info = try? await client.request(.inspect(folder: folder), as: FolderInfo.self) else { return }
            guard current == inspectGeneration, sourceGeneration == generation else { return }
            if forStroke { drawingBranch = info.branch }
            canvasView.setPreviewDestination(folder: abbreviatedHome, branch: info.branch)
        }
    }

    // MARK: Open

    private func openTerminal(at frame: CGRect, expectedBranch: String?) async {
        switch connection {
        // In all these cases the reason is on the canvas or a switch is underway, and drawing must not create anything.
        case .noService, .otherVersion, .replacingVersion, .otherVersionFailed: return
        case .disconnected, .connected: break
        }
        guard let client = await connect() else { return }
        let sourceGeneration = generation

        let request = Request.open(
            id: TerminalID(), folder: environment.home, expectedBranch: expectedBranch,
            grid: TerminalFrameView.grid(for: frame.size)
        )
        let state: TerminalState
        do {
            state = try await client.request(request, as: TerminalState.self)
        } catch {
            guard sourceGeneration == generation else { return }
            switch error as? NexoError {
            case .channelClosed: serviceDisconnected()
            case .destinationChanged: notify(.destinationChanged)
            default: notify(.shellFailedToOpen)
            }
            return
        }
        guard sourceGeneration == generation, case .connected = connection else { return }
        dismiss(.serviceStopped)
        dismiss(.shellFailedToOpen)
        dismiss(.destinationChanged)
        model.add(state.id.value, at: frame)
        showFrameView(state, client, at: frame)
        reorder()
        save()
        if canvasView.dialog == nil, let frameView = canvasView.frameView(state.id) { giveKeyboard(frameView) }
    }

    private func showFrameView(_ state: TerminalState, _ client: NexoClient, at frame: CGRect) {
        let id = state.id
        receivedChange.remove(id)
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
        let sourceGeneration = generation
        Task {
            // The shell may have exited between the response and this request.
            do {
                let attached = try await client.request(.attach(id), as: TerminalState.self)
                guard sourceGeneration == generation, !receivedChange.contains(id) else { return }
                canvasView.frameView(id)?.update(attached)
            } catch NexoError.unknownTerminal {
                guard sourceGeneration == generation else { return }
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
        receivedChange.remove(id)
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
            case .noService, .otherVersion:
                dismiss(current)
                connection = .disconnected
                Task { _ = await self.connect() }
            case .layoutNotSaved:
                save()
            case .shellFailedToOpen, .destinationChanged, .serviceStopped, .newerLayout:
                dismiss(current)
            }
        }
    }
}
