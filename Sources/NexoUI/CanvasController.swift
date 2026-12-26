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
        /// Of what goes away on its own.
        var noticeDuration: Duration = .seconds(5)
        /// To VoiceOver.
        var announce: @MainActor (String) -> Void = { text in
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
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
    var environment: Environment
    private let model: CanvasModel
    private var connection = Connection.disconnected
    private var attempt: Task<NexoClient?, Never>?
    /// Each connection has a number: whatever still arrives from an old one is ignored.
    private var generation = 0
    /// What needs the person. `LayoutMessage` is apart, because it never covers one of these, nor comes back after one.
    private var notices: [CanvasNotice] = []
    private var layoutMessage: LayoutMessage?
    /// The terminals `layoutMessage` offers to undo or redo.
    private var layoutMessageTerminals: Set<UUID> = []
    private var layoutMessageEnd: Task<Void, Never>?
    private var newerLayout = false
    private var layoutPending = false
    /// Terminals that already received a live `.changed` event; a late `attach` response must not overwrite it.
    private var receivedChange: Set<TerminalID> = []
    /// Inspection state for the dashed preview and `expectedBranch`.
    private var inspectGeneration = 0
    private var drawingBranch: String?
    /// The old-version service closed the connection during replacement.
    private var replacingDisconnected = false
    /// Ends the wait for that, also when the time is over or the window closes.
    private var onReplacingDisconnect: (() -> Void)?
    /// The camera in the layout file.
    private var savedCamera: SavedCamera?
    private var cameraSave: Task<Void, Never>?
    /// The terminals of the first connection may ask for another camera. Later ones find the canvas as it is.
    private var cameraSettled = false
    /// The terminal that had the keyboard when the dialog opened. `nil` when the canvas had it.
    private weak var inUseBeforeDialog: TerminalFrameView?
    /// What was selected then.
    private var selectionBeforeDialog: Set<UUID> = []
    /// As in the design, the terminal in use stays outlined under the dialog. Without one, it is the one in question.
    private weak var outlinedUnderDialog: TerminalFrameView? {
        didSet {
            oldValue?.keepsOutline = false
            outlinedUnderDialog?.keepsOutline = true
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
        canvasView.onCamera = { [weak self] in self?.moveCamera($0) }
        canvasView.onResize = { [weak self] in self?.windowResized() }
        canvasView.onLeaveEnlarged = { [weak self] in self?.leaveEnlarged() }
        canvasView.onGesture = { [weak self] in self?.dropLayoutMessage() }
        canvasView.onCancelResize = { [weak self] in self?.tell(.resizeCancelled) }
        canvasView.onKey = { [weak self] in self?.handle($0) }
        canvasView.arrange.onArrange = { [weak self] in self?.arrange($0, $1) }
        canvasView.arrange.onSelect = { [weak self] in self?.select(Set($0.map(\.value))) }
        canvasView.arrange.bar.align.onClick = { [weak self] in self?.arrangeSelection(.alignTop) }
        canvasView.arrange.bar.distribute.onClick = { [weak self] in self?.arrangeSelection(.distribute) }
        canvasView.arrange.bar.undo.onClick = { [weak self] in self?.undoLayout() }
        (canvasView.window as? CanvasWindow)?.controller = self
    }

    private var abbreviatedHome: String {
        CleanName.withoutControls(TerminalFrameView.abbreviate(environment.home, home: environment.home))
    }

    var document: CanvasDocument { model.document }

    /// Reads the layout and looks for the terminals that stayed alive.
    func start() async {
        switch environment.layoutFile.read() {
        case .current(let document), .recovered(previous: let document?):
            if let saved = document.camera { (canvasView.window as? CanvasWindow)?.grow(toShow: saved.viewport) }
            // After the window: its new size must not take the place of the saved one.
            model.load(document)
            savedCamera = document.camera
            canvasView.show(model.camera)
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
        if let frameView = canvasView.enlarged {
            canvasView.show(enlarged: nil)
            fitGrid(of: frameView)
        }
        cameraSave?.cancel()
        if layoutPending || model.document.camera != savedCamera { save() }
        generation += 1
        switch connection {
        case .connected(let client), .otherVersion(let client), .replacingVersion(let client):
            client.close()
        case .disconnected, .noService, .otherVersionFailed:
            break
        }
        connection = .disconnected
        wakeReplacement()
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
                    let deadline = versionSwitchDeadline(client, generation: sourceGeneration)
                    guard await replaceOtherVersion(client, generation: sourceGeneration, deadline) else { return nil }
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
        // The list itself and not its text, which leaves out idle shells, long names and what comes after the third program.
        var shown = terminals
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
                    let deadline = self.versionSwitchDeadline(client, generation: sourceGeneration)
                    defer { deadline.cancel() }
                    let latest = try? await client.hello()
                    guard sourceGeneration == self.generation else { return }
                    if case .otherVersionFailed = self.connection { return self.versionSwitchFailed() }
                    guard case .otherVersion = self.connection else { return }
                    guard let latest, latest.version != protocolVersion else {
                        deadline.cancel()
                        self.canvasView.show(dialog: nil)
                        client.close()
                        self.connection = .disconnected
                        _ = await self.connect()
                        return
                    }
                    if !latest.terminals.isEmpty, latest.terminals != shown {
                        shown = latest.terminals
                        self.canvasView.dialog?.update(text: DialogView.describeOtherVersion(shown, home: self.environment.home))
                        return
                    }
                    if await self.replaceOtherVersion(client, generation: sourceGeneration, deadline) {
                        _ = await self.connect()
                    }
                }
            }
        )
        canvasView.show(dialog: dialog)
    }

    /// Limits everything the switch asks of the old service. When it runs out, the channel closes, which ends any request
    /// still waiting. Whoever asked then sees `.otherVersionFailed` and tells the person.
    private func versionSwitchDeadline(_ client: NexoClient, generation sourceGeneration: Int) -> Task<Void, Never> {
        Task { [timeout = environment.versionSwitchTimeout] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, sourceGeneration == generation else { return }
            switch connection {
            case .otherVersion, .replacingVersion:
                // Before closing: a channel that closes by itself in these states means that the old service left.
                connection = .otherVersionFailed
                client.close()
                wakeReplacement()
            case .disconnected, .connected, .noService, .otherVersionFailed: break
            }
        }
    }

    private func versionSwitchFailed() {
        canvasView.show(dialog: nil)
        notify(.otherVersion)
    }

    private func wakeReplacement() {
        let wake = onReplacingDisconnect
        onReplacingDisconnect = nil
        wake?()
    }

    /// Asks the old-version service to exit and waits for its channel to close, until the deadline. Returns `true` when ready
    /// to reconnect.
    private func replaceOtherVersion(
        _ client: NexoClient, generation sourceGeneration: Int, _ deadline: Task<Void, Never>
    ) async -> Bool {
        defer { deadline.cancel() }
        connection = .replacingVersion(client)
        canvasView.show(dialog: nil)
        replacingDisconnected = false
        _ = try? await client.request(.shutdownService, as: Done.self)
        if sourceGeneration == generation, case .replacingVersion = connection, !replacingDisconnected {
            await withCheckedContinuation { continuation in
                onReplacingDisconnect = { continuation.resume() }
            }
        }
        client.close()
        guard sourceGeneration == generation else { return false }
        if replacingDisconnected {
            connection = .disconnected
            return true
        }
        versionSwitchFailed()
        return false
    }

    /// Shows again what was left open, where it was.
    private func resume(_ alive: [TerminalState], _ client: NexoClient) {
        canvasView.layoutSubtreeIfNeeded()
        receivedChange.removeAll()
        let placed = Set(model.document.nodes.map(\.terminal))
        let changed = model.reconcile(
            alive: alive.map { ($0.id.value, TerminalFrameView.size(for: $0.grid)) }, visibleArea: canvasView.visibleArea
        )
        let frames = Dictionary(uniqueKeysWithValues: model.document.nodes.map { ($0.terminal, $0.frame) })
        for state in alive {
            guard let frame = frames[state.id.value] else { continue }
            // The last window may have gone with this terminal enlarged. One without a saved place keeps the grid it has.
            let needsGrid = placed.contains(state.id.value) && state.grid != TerminalFrameView.grid(for: frame.size)
            showFrameView(state, client, at: frame, fittingGrid: needsGrid)
        }
        reorder()
        if !cameraSettled {
            cameraSettled = true
            setCamera(model.reopeningCamera(in: canvasView.bounds.size))
        }
        if changed { save() }
        if let front = canvasView.frameViews.last { giveKeyboard(front) }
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
                wakeReplacement()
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
        // The terminals are gone, and the file keeps the last layout with them until another one opens.
        layoutPending = false
        dismiss(.layoutNotSaved)
        canvasView.show(dialog: nil)
        canvasView.show(enlarged: nil)
        model.removeAll()
        canvasView.frameViews = []
        showSelection()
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
        if canvasView.dialog == nil, canvasView.enlarged == nil, !canvasView.isArranging, let frameView = canvasView.frameView(state.id) {
            giveKeyboard(frameView)
        }
    }

    private func showFrameView(
        _ state: TerminalState, _ client: NexoClient, at frame: CGRect, fittingGrid: Bool = false
    ) {
        let id = state.id
        receivedChange.remove(id)
        let frameView = TerminalFrameView(state: state, theme: canvasView.theme, home: environment.home, clipboard: environment.clipboard)
        frameView.frame = frame
        frameView.surface.onInput = { client.sendInput(id, $0) }
        frameView.surface.onClick = { [weak self] in self?.focus(id) }
        frameView.surface.cursorAbove = { [weak canvasView] in canvasView?.cursorAbove($0) }
        frameView.onDoubleClick = { [weak self] in self?.toggleEnlarged(id) }
        frameView.enlargeButton.onClick = { [weak self] in self?.toggleEnlarged(id) }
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
                guard sourceGeneration == generation, let frameView = canvasView.frameView(id) else { return }
                if !receivedChange.contains(id) { frameView.update(attached) }
                if fittingGrid { fitGrid(of: frameView) }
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

    /// What is typed goes to this terminal alone, so nothing stays selected.
    private func giveKeyboard(_ frameView: TerminalFrameView) {
        select([])
        frameView.surface.takeKeyboard()
    }

    /// With something selected the keyboard is of the canvas, so that nothing typed goes to a terminal by mistake.
    private func select(_ terminals: Set<UUID>) {
        model.select(terminals)
        if !model.selection.isEmpty {
            canvasView.window?.makeFirstResponder(canvasView)
            if model.bringToFront(model.selection) {
                reorder()
                save()
            }
        }
        showSelection()
    }

    private func showSelection() {
        canvasView.show(selection: Set(model.selection.map(TerminalID.init)), canUndo: model.canUndo)
    }

    /// Where the keys of the canvas start from: the terminal in use, or the selected one in front.
    private var current: UUID? {
        canvasView.frameViews.last { $0.isFocused || model.selection.contains($0.id.value) }?.id.value
    }

    /// `nil` also with more than one.
    private var onlySelected: TerminalFrameView? {
        model.selection.count == 1 ? model.selection.first.flatMap { canvasView.frameView(TerminalID($0)) } : nil
    }

    private func handle(_ key: CanvasKey) {
        let viewport = canvasView.bounds.size
        switch key {
        case .choose(let direction): choose(model.neighbor(of: current, to: direction, viewport: viewport))
        case .chooseNext(let forward): choose(model.next(after: current, forward: forward, viewport: viewport))
        case .enlarge: if let onlySelected { toggleEnlarged(onlySelected.id) }
        case .clearSelection: select([])
        }
    }

    private func choose(_ terminal: UUID?) {
        guard let terminal else { return }
        select([terminal])
        present(terminal)
    }

    /// ⌥⌘ and an arrow. Unlike the arrow alone, it takes the keyboard along.
    func focusNeighbor(_ direction: Direction) {
        guard canvasView.takesCommands,
              let terminal = model.neighbor(of: current, to: direction, viewport: canvasView.bounds.size) else { return }
        focus(TerminalID(terminal))
        present(terminal)
    }

    /// The person got to this terminal without the mouse.
    private func present(_ terminal: UUID) {
        guard let frameView = canvasView.frameView(TerminalID(terminal)) else { return }
        reveal(frameView.frame)
        environment.announce(frameView.spokenName)
    }

    private func reorder() {
        let byID = Dictionary(uniqueKeysWithValues: canvasView.frameViews.map { ($0.id.value, $0) })
        canvasView.frameViews = model.document.nodes.compactMap { byID[$0.terminal] }
    }

    // MARK: Enlarge

    private func toggleEnlarged(_ id: TerminalID) {
        if canvasView.enlarged != nil { return leaveEnlarged() }
        focus(id)
        dropLayoutMessage()
        canvasView.show(enlarged: id)
        if let frameView = canvasView.enlarged { fitGrid(of: frameView) }
    }

    private func leaveEnlarged() {
        guard let frameView = canvasView.enlarged else { return }
        canvasView.show(enlarged: nil)
        fitGrid(of: frameView)
        frameView.surface.scrollToEnd()
        giveKeyboard(frameView)
    }

    /// Asks for the grid that fills the frame. The text changes when the service says the program has it. If it refuses,
    /// the terminal goes on with the one it has.
    private func fitGrid(of frameView: TerminalFrameView) {
        guard case .connected(let client) = connection else { return }
        client.post(.resize(frameView.id, TerminalFrameView.grid(for: frameView.frame.size)))
    }

    // MARK: Close

    /// ⌘W. Without an enlarged, a focused or a single selected terminal, does nothing.
    func closeFocused() {
        let frameView = canvasView.enlarged ?? canvasView.frameViews.first(where: \.isFocused) ?? onlySelected
        if let frameView { requestClose(frameView.id) }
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
        dropLayoutMessage()
        inUseBeforeDialog = canvasView.frameViews.first(where: \.isFocused)
        selectionBeforeDialog = model.selection
        outlinedUnderDialog = inUseBeforeDialog ?? frameView
        select([])
        canvasView.show(dialog: DialogView(
            terminal: id, program: program, folder: folder, home: environment.home, theme: canvasView.theme,
            onCancel: { [weak self] in self?.dismissDialog() },
            onConfirm: { [weak self] in
                self?.dismissDialog()
                Task { await self?.close(id, evenIfRunning: true) }
            }
        ))
    }

    /// However the question ends, the keyboard goes back to where it was: the terminal in use, if it is still open, or the
    /// canvas, with the same selection. Never to a terminal the person was not using, where a key could confirm something.
    private func dismissDialog() {
        canvasView.show(dialog: nil)
        if let frameView = inUseBeforeDialog, frameView.window != nil {
            giveKeyboard(frameView)
        } else {
            select(selectionBeforeDialog)
        }
        inUseBeforeDialog = nil
        selectionBeforeDialog = []
        outlinedUnderDialog = nil
    }

    private func removeTerminal(_ id: TerminalID) {
        receivedChange.remove(id)
        if canvasView.enlarged?.id == id { canvasView.show(enlarged: nil) }
        canvasView.frameViews.removeAll { $0.id == id }
        // Its undo would be of something else now.
        if layoutMessageTerminals.contains(id.value) { dropLayoutMessage() }
        if model.remove(id.value) { save() }
        // After the document, so that the selection comes back without it.
        if canvasView.dialog?.terminal == id { dismissDialog() }
        showSelection()
    }

    // MARK: Arrange

    var canUndoLayout: Bool { canvasView.takesCommands && model.canUndo }
    var canRedoLayout: Bool { canvasView.takesCommands && model.canRedo }

    func undoLayout() {
        if canUndoLayout, let change = model.undo() { showStep(change, .undone(change.kind)) }
    }

    func redoLayout() {
        if canRedoLayout, let change = model.redo() { showStep(change, .redone(change.kind)) }
    }

    /// The gesture ended here. The views are already in place, but the document has the last word.
    private func arrange(_ gesture: ArrangeGesture.Kind, _ frames: [TerminalID: CGRect]) {
        let kind: LayoutChange.Kind = if case .move = gesture { .move } else { .resize }
        let change = model.apply(Dictionary(uniqueKeysWithValues: frames.map { ($0.key.value, $0.value) }), as: kind)
        canvasView.place(Dictionary(uniqueKeysWithValues: model.document.nodes.map { (TerminalID($0.terminal), $0.frame) }))
        if let change { finish(change, .done(kind, count: change.after.count)) }
    }

    private func arrangeSelection(_ arrangement: Arrangement) {
        guard canvasView.takesCommands, let change = model.arrange(arrangement) else { return }
        show(change)
        finish(change, .done(change.kind, count: change.after.count))
    }

    private func show(_ change: LayoutChange) {
        canvasView.place(Dictionary(uniqueKeysWithValues: change.after.map { (TerminalID($0.key), $0.value) }))
    }

    /// The views are in place.
    private func finish(_ change: LayoutChange, _ message: LayoutMessage) {
        fitGrids(change)
        save()
        showSelection()
        tell(message, about: change)
    }

    /// What was undone or redone may be out of view.
    private func showStep(_ change: LayoutChange, _ message: LayoutMessage) {
        show(change)
        let frames = Array(change.after.values)
        if !frames.contains(where: { model.camera.shows($0, in: canvasView.bounds.size) }) {
            reveal(frames.reduce(CGRect.null) { $0.union($1) })
        }
        finish(change, message)
    }

    /// Moves the camera only as far as it takes, under the strip at the top.
    private func reveal(_ area: CGRect) {
        let bounds = canvasView.bounds, top = CanvasMetrics.topInset
        setCamera(model.camera.revealing(area, in: CGRect(x: 0, y: top, width: bounds.width, height: bounds.height - top)))
    }

    private func fitGrids(_ change: LayoutChange) {
        for (terminal, frame) in change.after where frame.size != change.before[terminal]?.size {
            if let frameView = canvasView.frameView(TerminalID(terminal)) { fitGrid(of: frameView) }
        }
    }

    // MARK: Camera

    private func moveCamera(_ change: CameraChange) {
        let camera = model.camera, bounds = canvasView.bounds, middle = CGPoint(x: bounds.midX, y: bounds.midY)
        switch change {
        case .pan(let delta): setCamera(camera.panned(by: delta))
        case .zoom(let factor, let point): setCamera(camera.zoomed(by: factor, at: point))
        case .zoomIn: setCamera(camera.zoomed(by: Metrics.ZoomControls.step, at: middle))
        case .zoomOut: setCamera(camera.zoomed(by: 1 / Metrics.ZoomControls.step, at: middle))
        case .actualSize: setCamera(camera.zoomed(to: 1, at: middle))
        case .fitAll: setCamera(model.cameraShowingAll(in: bounds.size) ?? camera)
        }
    }

    private func setCamera(_ camera: Camera) {
        guard camera != model.camera else { return }
        model.setCamera(camera, viewport: canvasView.bounds.size)
        canvasView.show(camera)
        cameraSave?.cancel()
        cameraSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.save() }
        }
    }

    /// The size goes to the file with the next change, or on the way out.
    private func windowResized() {
        model.setCamera(model.camera, viewport: canvasView.bounds.size)
        if let frameView = canvasView.enlarged { fitGrid(of: frameView) }
    }

    // MARK: Layout and notices

    /// Without the service nothing is written: the canvas has no terminals then, and the file still does.
    private func save() {
        guard !newerLayout, case .connected = connection else { return }
        do {
            try environment.layoutFile.write(model.document)
            layoutPending = false
            savedCamera = model.document.camera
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
        dropLayoutMessage()
        notices.removeAll { $0 == notice }
        notices.append(notice)
        showNotice()
    }

    private func dismiss(_ notice: CanvasNotice) {
        notices.removeAll { $0 == notice }
        showNotice()
    }

    /// With another notice on the canvas, only VoiceOver tells.
    private func tell(_ message: LayoutMessage, about change: LayoutChange? = nil) {
        dropLayoutMessage()
        environment.announce(message.text)
        guard notices.isEmpty else { return }
        layoutMessage = message
        layoutMessageTerminals = Set(change.map { Array($0.after.keys) } ?? [])
        showNotice()
        layoutMessageEnd = Task { [weak self, duration = environment.noticeDuration] in
            try? await Task.sleep(for: duration)
            if !Task.isCancelled { self?.dropLayoutMessage() }
        }
    }

    private func dropLayoutMessage() {
        layoutMessageEnd?.cancel()
        layoutMessageEnd = nil
        layoutMessageTerminals = []
        guard layoutMessage != nil else { return }
        layoutMessage = nil
        showNotice()
    }

    private func showNotice() {
        let current = notices.last ?? layoutMessage.map(CanvasNotice.layout)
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
            case .layout(.done), .layout(.redone):
                undoLayout()
            case .layout(.undone):
                redoLayout()
            case .layout(.resizeCancelled):
                break
            }
        }
    }
}
