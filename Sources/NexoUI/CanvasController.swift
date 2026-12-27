import AppKit
import NexoCanvas
import NexoProcess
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
        /// Without a default, so that no test holds the keyboard of the real Mac.
        var secureInput: any SecureInputSystem
        /// The folder the person picks, or `nil` when they give up.
        var chooseFolder: @MainActor () async -> String? = { nil }
        /// Asks the app to quit, as ⌘Q does.
        var quit: @MainActor () -> Void = {}
        /// Makes this the app in use.
        var activate: @MainActor () -> Void = {}
        var timeout: Duration = .seconds(5)
        /// Of what goes away on its own.
        var noticeDuration: Duration = .seconds(5)
        /// To VoiceOver.
        var announce: @MainActor (String) -> Void = { text in
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
        }
        /// For all that is asked of a service of another version after the person agrees to end it.
        var versionSwitchTimeout: Duration = .seconds(10)
        /// What is open in a service that tells this window nothing.
        var runningShells: @Sendable (pid_t) throws(NexoError) -> [HelloResponse.Summary] = RunningShells.of
        /// macOS waits 3 s at the most when it is shutting down.
        var systemExitLimit: Duration = .milliseconds(2500)
        /// A service that stops again this soon is not started again by itself.
        var relapse: Duration = .seconds(10)
        /// How long to wait before covering the canvas with the loading screen.
        var loadingDelay: Duration = .milliseconds(250)
        /// Maximum time to wait for snapshots after the list arrives.
        var loadingLimit: Duration = .seconds(2)
    }

    private enum Connection {
        case disconnected
        case connected(NexoClient)
        case noService
        /// It stays as it is until the person says so.
        case otherVersion
    }

    let canvasView: CanvasView
    var environment: Environment
    private let model: CanvasModel
    private var connection = Connection.disconnected { didSet { updateSecureInput() } }
    private let secureInput: SecureInput
    private var attempt: Task<NexoClient?, Never>?
    /// Each connection has a number: whatever still arrives from an old one is ignored.
    private var generation = 0
    /// What needs the person. `LayoutMessage` is apart, because it never covers one of these, nor comes back after one.
    private var notices: [CanvasNotice] = []
    private var layoutMessage: LayoutMessage?
    /// The terminals `layoutMessage` offers to undo or redo.
    private var layoutMessageTerminals: Set<UUID> = []
    private var layoutMessageEnd: Task<Void, Never>?
    /// The file on the disk stays as it is in this session.
    private var keepsLayoutFile = false
    /// What is on the canvas is not on the disk yet.
    private var layoutPending = false
    /// Something the layout lost, to be told when there are terminals to look for.
    private var layoutNotice: CanvasNotice?
    /// The question about the damaged layout is open, and the service was not even looked for.
    private var isChoosingLayout = false
    private var isChoosingFolder = false
    /// The service stopped and has not come back yet.
    private var isRecovering = false
    private var lastRecovery: ContinuousClock.Instant?
    private struct LoadingState {
        var expected: Int
        var received = 0
        var connected = false
        var pending: Set<TerminalID> = []
        var delayTask: Task<Void, Never>?
        var limitTask: Task<Void, Never>?
        var isShown = false

        var progress: Double {
            let total = 2 + max(expected, 1)
            let done = 1 + (connected ? 1 : 0) + received
            return min(Double(done) / Double(total), 1)
        }
    }

    private var loading: LoadingState?
    private var isQuitting = false
    /// The service was asked to end, so the connection is going to close.
    private var isEnding = false
    private var isAskingAboutOtherVersion = false
    private var onAnswer: ((Int?) -> Void)?
    /// Terminals that already received a live `.changed` event; a late `attach` response must not overwrite it.
    private var receivedChange: Set<TerminalID> = []
    /// Inspection state for the dashed preview and `expectedBranch`.
    private var inspectGeneration = 0
    private var drawingBranch: String?
    /// The camera in the layout file.
    private var savedCamera: SavedCamera?
    private var cameraSave: Task<Void, Never>?
    /// The terminals of the first connection may ask for another camera, and the one in front gets the keyboard. Later ones
    /// find the canvas as it is.
    private var isSettled = false
    /// The terminal the person is using. It gets the keyboard back when the frames are replaced or the loading screen leaves.
    /// If it did not come back, no other takes its place: what the person goes on typing was not meant for that one.
    private var inUse: TerminalID?
    /// Counts what the person did to say where the keyboard goes: clicking a terminal or the empty canvas, selecting, or
    /// drawing. A terminal that takes time to open gets the keyboard only if nothing came after its drawing. `inUse` cannot
    /// tell: it also changes without a click, and a click on the terminal already in use does not change it.
    private var keyboardChoice = 0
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
        secureInput = SecureInput(system: environment.secureInput)
        model = CanvasModel(document: CanvasDocument(id: environment.project))
        canvasView.setPreviewDestination(folder: abbreviatedHome, branch: nil)
        canvasView.onDrawArea = { [weak self] frame in
            guard let self else { return }
            let expectedBranch = self.drawingBranch
            self.drawingBranch = nil
            self.keyboardChoice += 1
            // Before the task starts, a click may already have come.
            let choice = self.keyboardChoice
            Task { await self.openTerminal(at: frame, expectedBranch: expectedBranch, choice: choice) }
        }
        canvasView.onToolChange = { [weak self] active in
            self?.toolChanged(active)
        }
        canvasView.onStartDrawing = { [weak self] in
            self?.startDrawing()
        }
        canvasView.onEmptyClick = { [weak self] in
            self?.keyboardChoice += 1
            self?.inUse = nil
        }
        canvasView.onThemeChange = { [weak self] _ in self?.sendTheme() }
        canvasView.onCamera = { [weak self] in self?.moveCamera($0) }
        canvasView.onResize = { [weak self] in self?.windowResized() }
        canvasView.onLeaveEnlarged = { [weak self] in self?.leaveEnlarged() }
        canvasView.onGesture = { [weak self] in self?.dropLayoutMessage() }
        canvasView.onCancelResize = { [weak self] in self?.tell(.resizeCancelled) }
        canvasView.onKey = { [weak self] in self?.handle($0) }
        canvasView.arrange.onArrange = { [weak self] in self?.arrange($0, $1) }
        canvasView.arrange.onSelect = { [weak self] in self?.pick(Set($0.map(\.value))) }
        canvasView.arrange.bar.align.onClick = { [weak self] in self?.arrangeSelection(.alignTop) }
        canvasView.arrange.bar.distribute.onClick = { [weak self] in self?.arrangeSelection(.distribute) }
        canvasView.arrange.bar.undo.onClick = { [weak self] in self?.undoLayout() }
        (canvasView.window as? CanvasWindow)?.controller = self
    }

    private var abbreviatedHome: String {
        CleanName.withoutControls(TerminalFrameView.abbreviate(environment.home, home: environment.home))
    }

    var document: CanvasDocument { model.document }

    /// Reads the layout and looks for the terminals that were left open.
    func start() async {
        environment.layoutFile.removeLeftovers()
        switch environment.layoutFile.read() {
        case .missing: break
        case .current(let document): load(document)
        case .partial(let document, let lost):
            load(document)
            layoutNotice = .placesLost(lost)
            layoutPending = true
        case .damaged(previous: let copy?):
            isChoosingLayout = true
            let answer = await ask(.damagedLayout)
            isChoosingLayout = false
            switch answer {
            case nil: return
            case 1:
                load(copy)
                // Only after the service answers: a session of a newer version leaves the layout as it is.
                layoutPending = true
            default: keepsLayoutFile = true
            }
        case .damaged(previous: nil): layoutNotice = .damagedLayout
        case .newerVersion:
            keepsLayoutFile = true
            notify(.newerLayout)
        }
        if !model.document.nodes.isEmpty { beginLoading(expected: model.document.nodes.count) }
        _ = await connect()
    }

    private func load(_ document: CanvasDocument) {
        if let saved = document.camera { (canvasView.window as? CanvasWindow)?.grow(toShow: saved.viewport) }
        // After the window: its new size must not take the place of the saved one.
        model.load(document)
        savedCamera = document.camera
        canvasView.show(model.camera)
    }

    /// The window is about to close, and the terminals stay in the service. Whatever had to be saved or ended was `quit`.
    func shutDown() {
        if let frameView = canvasView.enlarged {
            canvasView.show(enlarged: nil)
            fitGrid(of: frameView)
        }
        cameraSave?.cancel()
        // Without the service nobody knows yet whether the file may change, and `quit` already saved what it could.
        if case .connected = connection { _ = saveLayout() }
        generation += 1
        finishLoading()
        if case .connected(let client) = connection { client.close() }
        connection = .disconnected
        answer(nil)
    }

    // MARK: Connection

    /// The client in use, or a new one. `nil` when it failed, and the reason is already on the canvas.
    private func connect() async -> NexoClient? {
        if case .connected(let client) = connection { return client }
        if let attempt { return await attempt.value }
        let newAttempt = Task {
            defer { attempt = nil }
            return await tryConnecting()
        }
        attempt = newAttempt
        return await newAttempt.value
    }

    /// With `mayReplace`, a service of another build with no shell open is replaced without a question. Only once: if the app
    /// was changed on the disk with this window open, every service it starts is of another build.
    private func tryConnecting(mayReplace: Bool = true) async -> NexoClient? {
        generation += 1
        let generation = generation
        let connect = environment.connect
        let receive: @Sendable (ServiceNotice) async -> Void = { [weak self] notice in await self?.receive(notice, generation) }
        let theme = canvasView.theme

        let found = await Self.withTimeout(environment.timeout) {
            while true {
                let client = NexoClient(channel: try await connect(), receive: receive)
                do {
                    let greeting = try await withTaskCancellationHandler {
                        try await Self.handshake(client, theme)
                    } onCancel: {
                        client.close()
                    }
                    return (client, greeting)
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
        dismiss(.reconnecting)
        guard let (client, greeting) = found else {
            finishLoading()
            connection = .noService
            notify(.noService)
            return nil
        }
        switch greeting {
        case .otherVersion(let hello):
            finishLoading()
            guard await replace(client, hello, mayReplace) else { return nil }
            if !model.document.nodes.isEmpty { beginLoading(expected: model.document.nodes.count) }
            return await tryConnecting(mayReplace: false)
        case .session(let session):
            connection = .connected(client)
            dismiss(.noService)
            dismiss(.otherVersion)
            if theme != canvasView.theme { sendTheme() }
            resume(session, client)
            return client
        }
    }

    private enum Greeting: Sendable {
        case session(Session)
        case otherVersion(HelloResponse)
    }

    /// Nothing else is asked of a service of another version, nor of one of another build with the same version.
    private static func handshake(_ client: NexoClient, _ theme: Theme) async throws -> Greeting {
        let hello = try await client.hello()
        guard client.otherProcess == nil, hello.version == protocolVersion else { return .otherVersion(hello) }
        _ = try await client.request(.appearance(TerminalPalette.of(theme)), as: Done.self)
        return .session(try await client.request(.list, as: Session.self))
    }

    /// Ends a service of another version, if the person agrees. True when the next connection finds one of this version.
    private func replace(_ client: NexoClient, _ hello: HelloResponse, _ mayReplace: Bool) async -> Bool {
        connection = .otherVersion
        let service: any OtherService
        var known: HelloResponse? = hello
        if let process = client.otherProcess, hello.version >= firstVersionCheckingPeers {
            service = ProtectedService(
                process, version: hello.version, connect: environment.connect, runningShells: environment.runningShells
            ) { [weak self] in self?.otherServiceLeft() }
            // It closes this connection after a while, and that says nothing about the service.
            generation += 1
            client.close()
            known = nil
        } else {
            service = LegacyService(client: client)
        }
        defer { service.close() }
        let generation = generation
        let ended = await askToEnd(service, known, mayReplace)
        guard let ended, generation == self.generation else { return false }
        connection = ended ? .disconnected : .noService
        if !ended { notify(.otherVersion) }
        return ended
    }

    /// `found` is what is open in the service, when it has just said it. `nil` when the app is leaving instead, and false when
    /// the service does not answer.
    private func askToEnd(_ service: any OtherService, _ found: HelloResponse?, _ mayReplace: Bool) async -> Bool? {
        let generation = generation
        var known = found, mayReplace = mayReplace
        // The person agreed to end what is in `known`.
        var agreed = false
        while true {
            let deadline = ContinuousClock.now + environment.versionSwitchTimeout
            if known == nil || agreed {
                let latest: HelloResponse
                switch await Self.race(environment.versionSwitchTimeout, { await Self.list(service) }) {
                case .success(let answer): latest = answer
                case .failure(.channelClosed): return true
                case .failure, nil: return false
                }
                // The list itself and not its text, which leaves out idle shells, long names and what comes after the sixth
                // program.
                if latest.terminals != known?.terminals, !latest.terminals.isEmpty { agreed = false }
                known = latest
            }
            guard let current = known else { return false }
            if !agreed, !(current.terminals.isEmpty && mayReplace) {
                switch await askAboutOtherVersion(.otherVersion(current, home: environment.home)) {
                case nil: return nil
                case 0:
                    environment.quit()
                    return nil
                default: agreed = true
                }
                continue
            }
            // Ending cannot be taken back, so nothing asks for it after the window left or the time was over.
            guard generation == self.generation else { return nil }
            guard ContinuousClock.now < deadline else { return false }
            switch await Self.race(ContinuousClock.now.duration(to: deadline), { await service.end() }) {
            case .success, .failure(.channelClosed): return true
            case .failure(.storageFailed):
                guard let answer = await askAboutOtherVersion(.otherVersionNotSaved) else { return nil }
                agreed = answer == 1
                // Going back takes the agreement away, and then only the person starts it again, even with no shell open.
                mayReplace = false
            case .failure, nil: return false
            }
        }
    }

    private static func list(_ service: any OtherService) async -> Result<HelloResponse, NexoError> {
        do throws(NexoError) { return .success(try await service.hello()) } catch { return .failure(error) }
    }

    /// There is nothing to ask anymore: going on finds that out, and the next one of this version.
    private func otherServiceLeft() {
        if isAskingAboutOtherVersion { answer(1) }
    }

    private func askAboutOtherVersion(_ content: DialogContent) async -> Int? {
        isAskingAboutOtherVersion = true
        defer { isAskingAboutOtherVersion = false }
        return await ask(content)
    }

    /// `nil` when the time is over. The work is told to stop, and nobody waits for it.
    private static func race<R: Sendable>(
        _ limit: Duration, _ work: @escaping @MainActor () async -> R
    ) async -> R? {
        let race = Race<R>()
        return await withCheckedContinuation { continuation in
            race.continuation = continuation
            let work = Task { race.finish(await work()) }
            race.timer = Task {
                try? await Task.sleep(for: limit)
                work.cancel()
                race.finish(nil)
            }
        }
    }

    @MainActor
    private final class Race<R: Sendable> {
        var continuation: CheckedContinuation<R?, Never>?
        var timer: Task<Void, Never>?

        func finish(_ result: R?) {
            continuation?.resume(returning: result)
            continuation = nil
            timer?.cancel()
        }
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
    private func resume(_ session: Session, _ client: NexoClient) {
        let alive = session.terminals, before = canvasView.frameViews.map(\.state)
        // That session stays on the disk as it is, and so do the places of its terminals.
        if session.previous == .newerVersion { keepsLayoutFile = true }
        canvasView.layoutSubtreeIfNeeded()
        // The frames are about to be replaced, and the canvas shows them all again.
        canvasView.show(enlarged: nil)
        receivedChange.removeAll()
        let placed = Set(model.document.nodes.map(\.terminal))
        let changed = model.reconcile(
            alive: alive.map { ($0.id.value, TerminalFrameView.size(for: $0.grid)) }, visibleArea: canvasView.visibleArea
        )
        let frames = Dictionary(uniqueKeysWithValues: model.document.nodes.map { ($0.terminal, $0.frame) })
        canvasView.frameViews = []
        loadingAfterList(alive.map(\.id))
        for state in alive {
            guard let frame = frames[state.id.value] else { continue }
            // The last window may have gone with this terminal enlarged. One without a saved place keeps the grid it has.
            let needsGrid = placed.contains(state.id.value) && state.grid != TerminalFrameView.grid(for: frame.size)
            showFrameView(state, client, at: frame, fittingGrid: needsGrid)
        }
        reorder()
        showSelection()
        if !isSettled {
            isSettled = true
            setCamera(model.reopeningCamera(in: canvasView.bounds.size))
            inUse = canvasView.frameViews.last?.id
        }
        if changed || layoutPending { save() }
        if canvasView.dialog == nil {
            giveKeyboardBack()
        } else {
            // It waits for the end of the question.
            inUseBeforeDialog = inUse.flatMap(canvasView.frameView)
            outlinedUnderDialog = inUseBeforeDialog
        }

        if isRecovering { lastRecovery = .now }
        isRecovering = false
        if before.contains(where: { old in alive.contains { $0.id == old.id && $0.pid != old.pid } }) { notify(.serviceStopped) }
        tellWhatWasLost(session, before)
        showSituations()
        updateSecureInput()
    }

    private func tellWhatWasLost(_ session: Session, _ before: [TerminalState]) {
        if let layoutNotice, !session.terminals.isEmpty {
            self.layoutNotice = nil
            notify(layoutNotice)
        }
        let alive = Set(session.terminals.map(\.id))
        let lost = max(session.lost, before.count { !alive.contains($0.id) })
        switch session.previous {
        case .newerVersion: notify(.newerSession)
        case .unreadable: notify(.unreadableSession)
        case .ok: if lost > 0 { notify(.terminalsLost(lost)) }
        }
    }

    private func receive(_ notice: ServiceNotice, _ sourceGeneration: Int) {
        guard sourceGeneration == generation else { return }
        // It may come right behind the list, before the canvas has anything.
        if case .event(.storage(let saved)) = notice { return saved ? dismiss(.textNotSaved) : notify(.textNotSaved) }
        if case .event(.textRemoval(let done)) = notice { return done ? dismiss(.textNotRemoved) : notify(.textNotRemoved) }
        if case .disconnected = notice, isAskingAboutOtherVersion { return otherServiceLeft() }
        guard case .connected = connection else { return }
        switch notice {
        case .snapshot(let id, let bytes):
            canvasView.frameView(id)?.surface.show(snapshot: bytes)
            snapshotArrived(id)
        case .output(let id, let bytes): canvasView.frameView(id)?.surface.show(output: bytes)
        case .event(.changed(let state)):
            receivedChange.insert(state.id)
            update(state)
        case .event(.ended(let id)): removeTerminal(id)
        case .event(.storage), .event(.textRemoval): break
        case .disconnected: serviceDisconnected()
        }
    }

    private func update(_ state: TerminalState) {
        canvasView.frameView(state.id)?.update(state)
        showSituations()
        updateSecureInput()
    }

    private func serviceDisconnected() {
        guard case .connected(let client) = connection else { return }
        finishLoading()
        client.close()
        connection = .disconnected
        receivedChange.removeAll()
        if !isEnding { recover() }
    }

    /// The frames stay where they are, without the keyboard, until the next service brings the terminals back.
    private func recover() {
        if canvasView.dialog?.terminal != nil { answer(nil) }
        canvasView.show(enlarged: nil)
        if let focused = canvasView.frameViews.first(where: \.isFocused) {
            inUse = focused.id
            canvasView.window?.makeFirstResponder(canvasView)
        }
        notices.removeAll {
            switch $0 {
            case .serviceStopped, .textNotSaved, .textNotRemoved, .folderMissing, .shellFailedToReopen: true
            default: false
            }
        }
        isRecovering = true
        if let lastRecovery, .now - lastRecovery < environment.relapse {
            connection = .noService
            return notify(.noService)
        }
        notify(.reconnecting)
        Task { await connect() }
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

    private func openTerminal(at frame: CGRect, expectedBranch: String?, choice: Int) async {
        switch connection {
        // In all these cases the reason is on the canvas or a switch is underway, and drawing must not create anything.
        case .noService, .otherVersion: return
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
        if choice == keyboardChoice, canvasView.dialog == nil, canvasView.enlarged == nil, !canvasView.isArranging,
           let frameView = canvasView.frameView(state.id) {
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
                if !receivedChange.contains(id) { update(attached) }
                if fittingGrid { fitGrid(of: frameView) }
            } catch NexoError.unknownTerminal {
                guard sourceGeneration == generation else { return }
                removeTerminal(id)
            } catch {
                snapshotArrived(id)
            }
        }
    }

    // MARK: Loading

    private func beginLoading(expected: Int) {
        finishLoading()
        let delay = environment.loadingDelay
        var state = LoadingState(expected: expected)
        state.delayTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.showLoading()
        }
        loading = state
    }

    private func showLoading() {
        guard var state = loading, !state.isShown else { return }
        state.isShown = true
        loading = state
        canvasView.show(loading: LoadingView(progress: state.progress, theme: canvasView.theme))
    }

    private func loadingAfterList(_ ids: [TerminalID]) {
        guard var state = loading else { return }
        guard !ids.isEmpty else { return finishLoading() }
        state.connected = true
        state.expected = ids.count
        state.pending = Set(ids)
        let limit = environment.loadingLimit
        state.limitTask = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.finishLoading()
        }
        loading = state
        canvasView.loading?.progress = state.progress
    }

    private func snapshotArrived(_ id: TerminalID) {
        guard var state = loading, state.pending.remove(id) != nil else { return }
        state.received += 1
        loading = state
        canvasView.loading?.progress = state.progress
        if state.pending.isEmpty { finishLoading() }
    }

    private func finishLoading() {
        guard let state = loading else { return }
        state.delayTask?.cancel()
        state.limitTask?.cancel()
        loading = nil
        guard state.isShown else { return }
        canvasView.show(loading: nil)
        if canvasView.dialog == nil { giveKeyboardBack() }
    }

    // MARK: Terminals without a shell

    /// One missing folder at a time, and it does not change while it is still missing.
    private func showSituations() {
        let states = canvasView.frameViews.map(\.state)
        let missing = states.filter { $0.situation == .folderMissing }.map(\.folder)
        let shown = notices.lazy.compactMap { if case .folderMissing(let folder) = $0 { folder } else { nil } }.first
        if shown.map(missing.contains) != true {
            if let shown { dismiss(.folderMissing(shown)) }
            if let next = missing.first { notify(.folderMissing(next)) }
        }
        if !states.contains(where: { $0.situation == .shellFailed }) {
            dismiss(.shellFailedToReopen)
        } else if !notices.contains(.shellFailedToReopen) {
            notify(.shellFailedToReopen)
        }
    }

    /// The new place of a folder is the same for every terminal that was in it.
    private func locate(_ folder: String) async {
        guard !isChoosingFolder else { return }
        isChoosingFolder = true
        defer { isChoosingFolder = false }
        guard let chosen = await environment.chooseFolder() else { return }
        await reopenShells(in: chosen) { $0.situation == .folderMissing && $0.folder == folder }
    }

    /// Without `folder`, each one in its own. The ones that fail stay as they are, and so does the notice. The new state comes
    /// as an event, in order: the response may be read after the shell has exited again.
    private func reopenShells(in folder: String? = nil, where isIncluded: (TerminalState) -> Bool) async {
        guard case .connected(let client) = connection else { return }
        for state in canvasView.frameViews.map(\.state).filter(isIncluded) {
            let request = Request.reopen(state.id, folder: folder ?? state.folder)
            _ = try? await client.request(request, as: TerminalState.self)
        }
    }

    // MARK: Focus and order

    /// Only for what the person does: a terminal that is still opening no longer gets the keyboard.
    private func focus(_ id: TerminalID) {
        keyboardChoice += 1
        if model.bringToFront(id.value) {
            reorder()
            save()
        }
        if let frameView = canvasView.frameView(id) { giveKeyboard(frameView) }
    }

    /// What is typed goes to this terminal alone, so nothing stays selected. Without the service or behind the loading
    /// screen, the keyboard waits until the terminals are back.
    private func giveKeyboard(_ frameView: TerminalFrameView) {
        inUse = frameView.id
        select([])
        guard case .connected = connection, loading?.isShown != true else { return }
        frameView.surface.takeKeyboard()
    }

    private func giveKeyboardBack() {
        if let frameView = inUse.flatMap(canvasView.frameView) { giveKeyboard(frameView) }
    }

    /// The window, the app or what has the keyboard in the window changed.
    func keyboardMoved() { updateSecureInput() }

    /// Always from the whole state, and never from what has just changed: a way out that was forgotten would leave the
    /// protection on for the other apps.
    private func updateSecureInput() {
        let window = canvasView.window as? CanvasWindow
        let typing = canvasView.frameViews.first { $0.surface.screen === window?.firstResponder }
        var isConnected: Bool { if case .connected = connection { true } else { false } }
        secureInput.set(
            isConnected && window?.hasKeyboard == true && canvasView.dialog == nil && typing?.state.hidesInput == true
        )
    }

    /// The person chose these.
    private func pick(_ terminals: Set<UUID>) {
        keyboardChoice += 1
        select(terminals)
    }

    /// With something selected the keyboard is of the canvas, so that nothing typed goes to a terminal by mistake.
    private func select(_ terminals: Set<UUID>) {
        model.select(terminals)
        if !model.selection.isEmpty {
            inUse = nil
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
        pick([terminal])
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

    /// ⌘W. Does nothing without an enlarged, a focused or a single selected terminal, behind a question, or on the way out: Q
    /// is next to W.
    func closeFocused() {
        guard !canvasView.isCovered, !isQuitting else { return }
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
        guard canvasView.dialog == nil, !isQuitting, let frameView = canvasView.frameView(id) else { return }
        show(.closing(id, program: program, folder: folder, home: environment.home), over: frameView) { [weak self] answer in
            guard answer == 1 else { return }
            Task { await self?.close(id, evenIfRunning: true) }
        }
    }

    // MARK: Questions

    /// There is never more than one: another that was open goes away without an answer.
    private func show(
        _ content: DialogContent, over frameView: TerminalFrameView? = nil, onAnswer: @escaping (Int?) -> Void
    ) {
        answer(nil)
        dropLayoutMessage()
        // Behind the loading screen, or without the service, the terminal in use is still waiting for the keyboard.
        inUseBeforeDialog = canvasView.frameViews.first(where: \.isFocused) ?? inUse.flatMap(canvasView.frameView)
        selectionBeforeDialog = model.selection
        outlinedUnderDialog = inUseBeforeDialog ?? frameView
        select([])
        self.onAnswer = onAnswer
        canvasView.show(dialog: DialogView(content, theme: canvasView.theme) { [weak self] in self?.answer($0) })
        updateSecureInput()
    }

    /// The position of the button, or `nil` when the question went away or could not be asked.
    private func ask(_ content: DialogContent) async -> Int? {
        // The one about leaving comes first.
        if isQuitting { return nil }
        return await withCheckedContinuation { continuation in show(content) { continuation.resume(returning: $0) } }
    }

    /// However the question ends, the keyboard goes back to where it was: the terminal in use, if it is still open, or the
    /// canvas, with the same selection. Never to a terminal the person was not using, where a key could confirm something.
    private func answer(_ button: Int?) {
        guard let onAnswer else { return }
        self.onAnswer = nil
        canvasView.show(dialog: nil)
        if let frameView = inUseBeforeDialog, frameView.window != nil {
            giveKeyboard(frameView)
        } else {
            select(selectionBeforeDialog)
        }
        inUseBeforeDialog = nil
        selectionBeforeDialog = []
        outlinedUnderDialog = nil
        updateSecureInput()
        onAnswer(button)
    }

    // MARK: Quit

    /// True when the app may go. `systemExit` is when the Mac shuts down, restarts or logs out: nothing is asked, and it
    /// does not wait for long.
    func quit(systemExit: Bool = false) async -> Bool {
        // What is on the canvas is what goes to the disk, and a gesture halfway through is not in the document.
        canvasView.cancelArranging()
        if case .otherVersion = connection { return true }
        if isChoosingLayout { return true }
        if systemExit {
            answer(nil)
            _ = saveLayout()
            // Nobody can give up on this one, so it may also arrive late.
            _ = await end(within: environment.systemExitLimit) { client, _ in
                try await client.request(.systemExit, as: QuitResult.self)
            }
            return true
        }
        guard !isQuitting else { return false }
        isQuitting = true
        defer { isQuitting = false }
        answer(nil)
        let flow = QuitFlow(
            saveLayout: { self.saveLayout() },
            end: { confirmed, saving in
                await self.end(within: self.environment.timeout) { client, deadline in
                    try await client.quit(confirmed: confirmed, saving: saving, before: deadline)
                }
            },
            ask: { question in
                self.bringForward()
                let answer = await withCheckedContinuation { continuation in
                    self.show(.question(question, home: self.environment.home)) { continuation.resume(returning: $0) }
                }
                return answer.map { question.answers[$0] } ?? .cancel
            }
        )
        guard await flow.run() else { return false }
        // Saved, or left as it was because the person said so.
        cameraSave?.cancel()
        keepsLayoutFile = true
        return true
    }

    /// The Dock can also ask the app to quit, with the window out of sight or behind another app. macOS may refuse to make
    /// this the app in use, and even then the window has to be on top.
    private func bringForward() {
        if NSApplication.shared.isHidden { NSApplication.shared.unhide(nil) }
        environment.activate()
        guard let window = canvasView.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func saveLayout() -> Bool {
        if layoutPending || model.document.camera != savedCamera { save() }
        return !layoutPending || keepsLayoutFile
    }

    private typealias EndRequest = @MainActor (NexoClient, _ deadline: ContinuousClock.Instant) async throws -> QuitResult

    private func end(within limit: Duration, _ request: @escaping EndRequest) async -> QuitFlow.EndResult {
        if case .noService = connection { return .noService }
        isEnding = true
        // Taken before the race starts, so that the service gives up first.
        let deadline = ContinuousClock.now + limit
        let result = await Self.race(limit) { await self.requestEnd(request, deadline) } ?? .silent
        guard result != .ended else { return result }
        isEnding = false
        if case .disconnected = connection, attempt == nil { recover() }
        return result
    }

    private func requestEnd(_ request: EndRequest, _ deadline: ContinuousClock.Instant) async -> QuitFlow.EndResult {
        while !Task.isCancelled {
            guard let client = await connect() else {
                if case .otherVersion = connection { return .noService }
                return .silent
            }
            // Meanwhile the person may have been told that it did not answer, and stayed.
            if Task.isCancelled { break }
            do {
                switch try await request(client, deadline) {
                case .ended: return .ended
                case .busy(let programs): return .busy(programs)
                }
            } catch NexoError.storageFailed {
                return .notSaved
            } catch NexoError.channelClosed, NexoError.serviceUnavailable {
                // It stopped by itself. The next one brings the terminals back, and is the one to end.
                client.close()
                if case .connected = connection { connection = .disconnected }
            } catch {
                return .silent
            }
        }
        return .silent
    }

    private func removeTerminal(_ id: TerminalID) {
        snapshotArrived(id)
        receivedChange.remove(id)
        if canvasView.enlarged?.id == id { canvasView.show(enlarged: nil) }
        canvasView.frameViews.removeAll { $0.id == id }
        updateSecureInput()
        // Its undo would be of something else now.
        if layoutMessageTerminals.contains(id.value) { dropLayoutMessage() }
        if model.remove(id.value) { save() }
        showSituations()
        // After the document, so that the selection comes back without it.
        if canvasView.dialog?.terminal == id { answer(nil) }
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
            if !Task.isCancelled { self?.saveCamera() }
        }
    }

    /// Until the service answers, a session of a newer version may still ask for the file to stay as it is.
    private func saveCamera() {
        if case .connected = connection { save() } else { layoutPending = true }
    }

    /// The size goes to the file with the next change, or on the way out.
    private func windowResized() {
        model.setCamera(model.camera, viewport: canvasView.bounds.size)
        if let frameView = canvasView.enlarged { fitGrid(of: frameView) }
    }

    // MARK: Layout and notices

    private func save() {
        guard !keepsLayoutFile else { return }
        do {
            try environment.layoutFile.write(model.document)
            layoutPending = false
            savedCamera = model.document.camera
            dismiss(.layoutNotSaved)
        } catch LayoutError.newerVersion {
            keepsLayoutFile = true
            layoutPending = false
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
            case .folderMissing(let folder):
                Task { await self.locate(folder) }
            case .shellFailedToReopen:
                Task { await self.reopenShells { $0.situation == .shellFailed } }
            case .layout(.done), .layout(.redone):
                undoLayout()
            case .layout(.undone):
                redoLayout()
            case .layout(.resizeCancelled):
                break
            default:
                dismiss(current)
            }
        }
    }
}
