import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas of one project: connects its layout file, its terminals in the service and, while it is on the screen,
/// `CanvasView`.
///
/// The service says which terminals exist. The layout says where they go. A frame appears only after the service confirms.
@MainActor
final class CanvasController {
    private(set) var workspace: Workspace
    /// A terminal did not open, and the reason may be the folder.
    var onOpenFailed: (() async -> Void)?
    /// The shell of a terminal did not come back, and this looks at its folder. When macOS does not let Nexo in, whoever
    /// answers tells the person. `nil` when there is nothing to say yet.
    var onShellFailed: ((_ folder: String) async -> FolderReport?)?
    /// The person wants to show where the folder of the project is now.
    var onLocateProject: (() async -> Void)?
    /// The tool is on, and the next terminal is about to start in the folder of the project.
    var onToolActivate: (() -> Void)?
    /// What Git says of the folder of the project, as the preview shows it. `nil` while it says nothing. The name of the
    /// branch may be newer in a reading of the preview.
    var gitLabel: String? { didSet { if isActive, gitLabel != oldValue { showDestination() } } }

    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let notices: NoticeBoard
    private let questions: QuestionBoard
    /// Of the window, whatever the project.
    private let secureInput: SecureInput
    private let layoutFile: LayoutFile
    private let environment: () -> WindowEnvironment
    private let model: CanvasModel

    /// Whether this project is the one on the screen.
    private var isActive = false
    /// The layout was put together with the terminals of the service. Until then the file stays as it is: the folder may
    /// have a problem, and the places in it are all there is to come back to.
    private(set) var isSettled = false
    private var isLayoutRead = false
    /// The file on the disk stays as it is in this session.
    private var keepsLayoutFile = false
    private var isLayoutNewer = false
    private var isLayoutUnreadable = false
    /// What is on the canvas is not on the disk yet.
    private var layoutPending = false
    /// The last try to save it failed, and the person knows.
    private var saveFailed = false
    /// Something the layout lost, to be told when there are terminals to look for.
    private var layoutNotice: CanvasNotice?
    /// The camera in the layout file.
    private var savedCamera: SavedCamera?
    private var cameraSave: Task<Void, Never>?
    private var isChoosingFolder = false
    /// What is wrong with the folders whose terminals have no shell because of them.
    private var badFolders: [String: FolderProblem] = [:]
    private var folderCheck: Task<Void, Never>?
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

    /// What the service said when the stroke began.
    private enum StrokeBranch {
        /// `nil` outside Git, and also when the folder has a problem: opening in it tells which.
        case known(String?)
        /// The service was gone before it answered. The next one would open the terminal without anybody checking the branch.
        case lost
    }

    private var loading: LoadingState?
    /// Which look at the folder of the project counts, for the dashed preview.
    private var inspectGeneration = 0
    /// The branch when the stroke began, which may still be on its way when it ends.
    private var strokeBranch: Task<StrokeBranch, Never>?
    private var destinationBranch: String?
    /// Terminals that already received a live `.changed` event; a late `attach` response must not overwrite it.
    private var receivedChange: Set<TerminalID> = []
    /// Asked for, and not answered yet. The service may tell about one before that, and it still has no place.
    private var opening: Set<TerminalID> = []
    /// The first terminals of each visit may ask for another camera, and the one in front gets the keyboard. Later ones find
    /// the canvas as it is.
    private var isVisitSettled = false
    /// The terminal the person is using. It gets the keyboard back when the frames are replaced or whatever covered them
    /// leaves. If it did not come back, no other takes its place: what the person goes on typing was not meant for that one.
    private var inUse: TerminalID?
    /// Counts what the person did to say where the keyboard goes: clicking a terminal or the empty canvas, selecting,
    /// drawing, or going to another project. A terminal that takes time to open gets the keyboard only if nothing came after
    /// its drawing. `inUse` cannot tell: it also changes without a click, and a click on the terminal already in use does not
    /// change it.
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

    init(
        workspace: Workspace, canvasView: CanvasView, connection: ServiceConnection, notices: NoticeBoard,
        questions: QuestionBoard, secureInput: SecureInput, layoutFile: LayoutFile,
        environment: @escaping () -> WindowEnvironment
    ) {
        self.workspace = workspace
        self.canvasView = canvasView
        self.connection = connection
        self.notices = notices
        self.questions = questions
        self.secureInput = secureInput
        self.layoutFile = layoutFile
        self.environment = environment
        model = CanvasModel(document: CanvasDocument(id: workspace.id))
    }

    var document: CanvasDocument { model.document }

    // MARK: On the screen

    /// Reads the file the first time. A damaged one asks the person before its copy takes its place. False when they gave
    /// up, and the next time asks again. With `keepingDamaged`, giving up is going on without the file, which stays as it is.
    func readLayout(growingWindow: Bool = false, keepingDamaged: Bool = false) async -> Bool {
        guard !isLayoutRead else { return true }
        switch layoutFile.read() {
        case .missing: break
        case .current(let document): load(document, growingWindow)
        case .partial(let document, let lost):
            load(document, growingWindow)
            layoutNotice = .placesLost(lost)
            layoutPending = true
        case .damaged(previous: let copy?):
            let answer = await questions.ask(.damagedLayout)
            if isLayoutRead { return true }
            switch answer {
            case nil: return false
            case 1:
                load(copy, growingWindow)
                // Only after the service answers: a session of a newer version leaves the layout as it is.
                layoutPending = true
            default:
                guard keepingDamaged else { return false }
                keepsLayoutFile = true
            }
        case .damaged(previous: nil): layoutNotice = .damagedLayout
        case .unreadable:
            // It may be good, and the next window tries again.
            keepsLayoutFile = true
            isLayoutUnreadable = true
        case .newerVersion:
            keepsLayoutFile = true
            isLayoutNewer = true
        }
        isLayoutRead = true
        return true
    }

    private func load(_ document: CanvasDocument, _ growingWindow: Bool) {
        if growingWindow, let saved = document.camera { (canvasView.window as? CanvasWindow)?.grow(toShow: saved.viewport) }
        // After the window: its new size must not take the place of the saved one.
        model.load(document)
        savedCamera = document.camera
    }

    /// Shows this project, with the camera it had. The terminals come with `showTerminals`.
    func activate() {
        takeCanvas()
        isVisitSettled = false
        // Even if it did not change here: the canvas shows the camera of another project.
        canvasView.show(model.camera)
        if isLayoutNewer { notices.notify(.newerLayout) }
        if isLayoutUnreadable { notices.notify(.damagedLayout) }
        if saveFailed { showSaveFailure() }
    }

    /// From here on, what the person does on the canvas is about this project.
    func takeCanvas() {
        isActive = true
        questions.canvas = self
        (canvasView.window as? CanvasWindow)?.controller = self
        canvasView.onDrawArea = { [weak self] frame in
            guard let self else { return }
            let folder = self.workspace.folder
            let branch = self.strokeBranch
            self.strokeBranch = nil
            self.keyboardChoice += 1
            // Before the task starts, a click may already have come.
            let choice = self.keyboardChoice
            Task { await self.openTerminal(at: frame, folder: folder, expecting: branch, choice: choice) }
        }
        canvasView.onToolChange = { [weak self] in self?.toolChanged($0) }
        canvasView.onStartDrawing = { [weak self] in self?.startDrawing() }
        canvasView.onEmptyClick = { [weak self] in
            self?.keyboardChoice += 1
            self?.inUse = nil
        }
        canvasView.onUncover = { [weak self] in self?.giveKeyboardBack() }
        canvasView.onCamera = { [weak self] in self?.moveCamera($0) }
        canvasView.onResize = { [weak self] in self?.windowResized() }
        canvasView.onLeaveEnlarged = { [weak self] in self?.leaveEnlarged() }
        canvasView.onGesture = { [weak self] in self?.notices.dropMessage() }
        canvasView.onCancelResize = { [weak self] in self?.notices.tell(.resizeCancelled) }
        canvasView.onKey = { [weak self] in self?.handle($0) }
        canvasView.arrange.onArrange = { [weak self] in self?.arrange($0, $1) }
        canvasView.arrange.onSelect = { [weak self] in self?.pick(Set($0.map(\.value))) }
        canvasView.arrange.bar.align.onClick = { [weak self] in self?.arrangeSelection(.alignTop) }
        canvasView.arrange.bar.distribute.onClick = { [weak self] in self?.arrangeSelection(.distribute) }
        canvasView.arrange.bar.undo.onClick = { [weak self] in self?.undoLayout() }
        showDestination()
    }

    /// The folder of the project is another one from here on. The terminals already open do not move.
    func move(to folder: String) {
        // The notice names the project, which takes its name from the folder.
        if saveFailed { dismissSaveFailure() }
        workspace.folder = folder
        if saveFailed { showSaveFailure() }
        if isActive { showDestination() }
    }

    /// Leaves the canvas to another project. The programs go on, and the service stops sending their text.
    func deactivate() {
        keyboardChoice += 1
        questions.answer(nil)
        finishLoading()
        restoreGrid()
        if isSettled { savePending() } else { cameraSave?.cancel() }
        if let client = connection.client {
            canvasView.frameViews.forEach { client.post(.detach($0.id)) }
        }
        inUse = nil
        stopCheckingFolders()
        notices.dropMessage()
        model.select([])
        canvasView.clear()
        updateSecureInput()
        isActive = false
        // The ones about the terminals and the layout of this project come back with it.
        notices.dismiss {
            switch $0 {
            case .newerLayout, .damagedLayout, .placesLost, .folderMissing, .shellFailedToReopen, .destinationChanged: true
            default: false
            }
        }
        if saveFailed {
            notices.dismiss(.layoutNotSaved)
            showSaveFailure()
        }
    }

    /// The enlarged terminal is about to leave the screen, and its program goes on with the grid of the frame.
    func restoreGrid() {
        guard let frameView = canvasView.enlarged else { return }
        canvasView.show(enlarged: nil)
        fitGrid(of: frameView)
    }

    /// Shows again what was left open, where it was. Also after another service brought the terminals back.
    func showTerminals() {
        guard let client = connection.client else { return }
        isSettled = true
        canvasView.layoutSubtreeIfNeeded()
        // The frames are about to be replaced, and the canvas shows them all again.
        canvasView.show(enlarged: nil)
        let alive = connection.terminals.filter { $0.project == workspace.id && !opening.contains($0.id) }
        let placed = Set(model.savedDocument.nodes.map(\.terminal))
        let changed = model.reconcile(
            alive: alive.map { ($0.id.value, TerminalFrameView.size(for: $0.grid)) }, visibleArea: canvasView.visibleArea,
            keepingPlaces: connection.keepsPlaces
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
        if !isVisitSettled {
            isVisitSettled = true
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
        if let layoutNotice, !alive.isEmpty {
            self.layoutNotice = nil
            notices.notify(layoutNotice)
        }
        showSituations(checkingAgain: true)
        updateSecureInput()
    }

    /// Only for the project on the screen. What is about the others finds nothing here. Of those only the end of a terminal
    /// matters, and it goes to `removeTerminal`.
    func receive(_ notice: ServiceNotice) {
        switch notice {
        case .snapshot(let id, let bytes):
            attachedSurface(id)?.show(snapshot: bytes)
            snapshotArrived(id)
        case .output(let id, let bytes): attachedSurface(id)?.show(output: bytes)
        case .event(.changed(let state)):
            receivedChange.insert(state.id)
            canvasView.frameView(state.id)?.update(state)
            showSituations()
            updateSecureInput()
        case .event(.ended(let id)): removeTerminal(id)
        case .event(.storage), .event(.textRemoval), .event(.replacementRefused), .disconnected: break
        }
    }

    /// The terminal has the same id in every visit, and what the service sent for the last one may still be on its way. The
    /// text of this one comes after the answer to its `attach`.
    private func attachedSurface(_ id: TerminalID) -> TerminalSurface? {
        canvasView.frameView(id).flatMap { $0.isAttached ? $0.surface : nil }
    }

    /// The frames stay where they are, without the keyboard, until the next service brings the terminals back.
    func serviceLost() {
        stopCheckingFolders()
        if canvasView.dialog?.terminal != nil { questions.answer(nil) }
        canvasView.show(enlarged: nil)
        if let focused = canvasView.frameViews.first(where: \.isFocused) {
            inUse = focused.id
            canvasView.window?.makeFirstResponder(canvasView)
        }
    }

    // MARK: Where the next terminal starts

    private func showDestination() {
        let folder = CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: environment().home))
        // The reading of the terminals only looks at a file. It may have a newer name for the branch, but Git is who says
        // that there is one: the file is there even when Git cannot be read, and without a branch it has the commit.
        let isOnBranch = ![nil, WorkspacePanelModel.noGit, WorkspacePanelModel.detachedHead].contains(gitLabel)
        canvasView.setPreviewDestination(folder: folder, branch: isOnBranch ? destinationBranch ?? gitLabel : gitLabel)
    }

    private func toolChanged(_ active: Bool) {
        inspectGeneration += 1
        strokeBranch = nil
        destinationBranch = nil
        showDestination()
        guard active else { return }
        inspectDestination()
        onToolActivate?()
    }

    private func startDrawing() { strokeBranch = inspectDestination() }

    /// Gives the branch even to a stroke that ended before the answer, when there is no preview left to show it.
    @discardableResult
    private func inspectDestination() -> Task<StrokeBranch, Never>? {
        guard let client = connection.client else { return nil }
        inspectGeneration += 1
        let current = inspectGeneration, folder = workspace.folder
        return Task {
            let info: FolderInfo
            do {
                info = try await client.request(.inspect(folder: folder), as: FolderInfo.self)
            } catch NexoError.channelClosed {
                return .lost
            } catch {
                return .known(nil)
            }
            if current == inspectGeneration, workspace.folder == folder, connection.client === client, isActive {
                destinationBranch = info.branch
                showDestination()
            }
            return .known(info.branch)
        }
    }

    // MARK: Open

    /// The answer may come with another project on the screen. The terminal is still of this one, where it was drawn.
    private func openTerminal(
        at frame: CGRect, folder: String, expecting branch: Task<StrokeBranch, Never>?, choice: Int
    ) async {
        // On a busy Mac the area is drawn before this comes. Opening without it would let a change of branch go by unseen.
        var expectedBranch: String?
        switch await branch?.value {
        case .known(let known): expectedBranch = known
        // The canvas already says that the service is gone, and the person draws again.
        case .lost: return
        case nil: break
        }
        // After a failure the reason is still on the canvas, and drawing an area must not create anything.
        guard let client = await connection.connect(), workspace.folder == folder else { return }

        let id = TerminalID()
        opening.insert(id)
        defer { opening.remove(id) }
        let request = Request.open(
            id: id, project: workspace.id, folder: folder, expectedBranch: expectedBranch,
            grid: TerminalFrameView.grid(for: frame.size)
        )
        do {
            _ = try await client.request(request, as: TerminalState.self) { @MainActor [weak connection] state in
                connection?.add(state, from: client)
            }
        } catch {
            guard connection.client === client else { return }
            switch error as? NexoError {
            case .channelClosed: connection.lost()
            case .destinationChanged: if isActive { notices.notify(.destinationChanged) }
            default: await onOpenFailed?()
            }
            return
        }
        guard connection.client === client else { return }
        notices.dismiss(.serviceStopped)
        notices.dismiss(.shellFailedToOpen)
        notices.dismiss(.destinationChanged)
        // The folder is good after all.
        if !isSettled, isActive { showTerminals() }
        // Its shell may have exited already.
        guard let known = connection.terminals.first(where: { $0.id == id }) else { return }
        model.add(id.value, at: frame)
        if isActive {
            showFrameView(known, client, at: frame)
            reorder()
        }
        save()
        guard isActive, choice == keyboardChoice, canvasView.enlarged == nil, !canvasView.isArranging,
              let frameView = canvasView.frameView(id) else { return }
        if canvasView.dialog == nil {
            giveKeyboard(frameView)
        } else if inUseBeforeDialog == nil, selectionBeforeDialog.isEmpty {
            // Nobody was waiting for the keyboard, and this is the last thing the person asked for.
            inUseBeforeDialog = frameView
        }
    }

    private func showFrameView(
        _ state: TerminalState, _ client: NexoClient, at frame: CGRect, fittingGrid: Bool = false
    ) {
        let id = state.id, environment = environment()
        receivedChange.remove(id)
        let frameView = TerminalFrameView(state: state, theme: canvasView.theme, home: environment.home, clipboard: environment.clipboard)
        frameView.frame = frame
        frameView.surface.onInput = { client.sendInput(id, $0) }
        frameView.surface.onClick = { [weak self] in self?.focus(id) }
        frameView.surface.cursorAbove = { [weak canvasView] in canvasView?.cursorAbove($0) }
        frameView.surface.pointerReaches = { [weak canvasView] in canvasView?.pointerReaches($0) ?? true }
        frameView.surface.isCovered = { [weak canvasView] in canvasView?.isCovered ?? false }
        frameView.onDoubleClick = { [weak self] in self?.toggleEnlarged(id) }
        frameView.enlargeButton.onClick = { [weak self] in self?.toggleEnlarged(id) }
        frameView.closeButton.onClick = { [weak self] in self?.requestClose(id) }
        frameView.closeButton.onHover = { [weak self, weak frameView] hovering in
            if let frameView { self?.canvasView.showTip(for: frameView, hovering) }
        }
        canvasView.frameViews.append(frameView)
        Task { [weak frameView] in
            // The shell may have exited between the response and this request.
            do {
                let attached = try await client.request(.attach(id), as: TerminalState.self) { @MainActor [weak frameView] _ in
                    frameView?.isAttached = true
                }
                guard connection.client === client else { return }
                // The project may have left the screen before this request went out.
                guard let shown = canvasView.frameView(id) else { return client.post(.detach(id)) }
                guard shown === frameView else { return }
                if !receivedChange.contains(id) {
                    connection.know(attached)
                    shown.update(attached)
                    showSituations()
                    updateSecureInput()
                }
                if fittingGrid { fitGrid(of: shown) }
            } catch NexoError.unknownTerminal {
                guard connection.client === client else { return }
                connection.forget(id)
                removeTerminal(id)
            } catch {
                snapshotArrived(id)
            }
        }
    }

    // MARK: Loading

    /// Only when there are places to fill.
    func beginLoading() {
        finishLoading()
        guard !model.document.nodes.isEmpty else { return }
        let delay = environment().loadingDelay
        var state = LoadingState(expected: model.document.nodes.count)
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
        canvasView.show(
            loading: LoadingView(project: workspace.name, progress: state.progress, theme: canvasView.theme)
        )
    }

    private func loadingAfterList(_ ids: [TerminalID]) {
        guard var state = loading else { return }
        guard !ids.isEmpty else { return finishLoading() }
        state.connected = true
        state.expected = ids.count
        state.pending = Set(ids)
        let limit = environment().loadingLimit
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

    func finishLoading() {
        guard let state = loading else { return }
        state.delayTask?.cancel()
        state.limitTask?.cancel()
        loading = nil
        if state.isShown { canvasView.show(loading: nil) }
    }

    // MARK: Terminals without a shell

    /// One missing folder at a time, and it does not change while it is still missing. A shell also fails to open where macOS
    /// does not let it in, so the notice about the shell waits for what the folder says. `checkingAgain` is for when that may
    /// have changed.
    private func showSituations(checkingAgain: Bool = false) {
        let states = canvasView.frameViews.map(\.state)
        let failed = Set(states.filter { $0.situation == .shellFailed }.map(\.folder))
        badFolders = badFolders.filter { failed.contains($0.key) }
        let gone = badFolders.filter { $0.value != .denied }
        let missing = states.filter { $0.situation == .folderMissing || gone[$0.folder] != nil }.map(\.folder)
        let shown = notices.missingFolder
        if shown.map(missing.contains) != true {
            if let shown { notices.dismiss(.folderMissing(shown)) }
            if let next = missing.first { notices.notify(.folderMissing(next)) }
        }
        let unexplained = failed.subtracting(badFolders.keys)
        if unexplained.isEmpty { notices.dismiss(.shellFailedToReopen) }
        if checkingAgain {
            checkFolders(failed)
        } else if !notices.has(.shellFailedToReopen) {
            checkFolders(unexplained)
        }
    }

    private func checkFolders(_ folders: Set<String>) {
        guard !folders.isEmpty, folderCheck == nil else { return }
        folderCheck = Task {
            var good: Set<String> = [], back: Set<String> = [], isComplete = true
            for folder in folders.sorted() {
                let report = await onShellFailed?(folder)
                guard !Task.isCancelled else { return }
                if let report, let problem = FolderProblem(report) {
                    badFolders[folder] = problem
                } else if report == nil {
                    isComplete = false
                } else if badFolders.removeValue(forKey: folder) != nil {
                    back.insert(folder)
                } else {
                    good.insert(folder)
                }
            }
            // The folder was the only reason, and it is over.
            if !back.isEmpty { await reopenShells { $0.situation == .shellFailed && back.contains($0.folder) ? $0.folder : nil } }
            guard !Task.isCancelled else { return }
            folderCheck = nil
            let isShellToBlame = canvasView.frameViews.contains { $0.state.situation == .shellFailed && good.contains($0.state.folder) }
            if isShellToBlame, !notices.has(.shellFailedToReopen) { notices.notify(.shellFailedToReopen) }
            // Without an answer, the next change in a terminal asks again.
            if isComplete { showSituations() }
        }
    }

    private func stopCheckingFolders() {
        folderCheck?.cancel()
        folderCheck = nil
    }

    /// macOS lets Nexo into the folder of the project again. That is why these shells had failed, and they open again now or
    /// when the project comes to the screen.
    func folderIsBack() {
        for state in connection.terminals where state.situation == .shellFailed && state.isInFolder(of: workspace) {
            badFolders[state.folder] = .denied
        }
        if isActive, isSettled { showSituations(checkingAgain: true) }
    }

    /// The new place of a folder is the same for every terminal that was in it.
    func locate(_ folder: String) async {
        // The project has to know too, or the next terminal would not open.
        if folder == workspace.folder {
            await onLocateProject?()
            return
        }
        guard !isChoosingFolder else { return }
        isChoosingFolder = true
        defer { isChoosingFolder = false }
        let name = ProgramList.name(ofFolder: folder, home: environment().home)
        guard let chosen = await environment().folderPicker.pick(message: "Localize a pasta \(name).", prompt: "Localizar")
        else { return }
        await reopenShells { $0.situation != .live && $0.folder == folder ? chosen : nil }
    }

    /// The folder of the project went from one place to another, and so did what is inside it. A terminal that was out of it
    /// tries its own folder, which may be back.
    func reopenShells(movedFrom old: String, to new: String) async {
        await reopenShells { state in
            guard state.situation != .live else { return nil }
            let wasInside = state.folder == old || state.folder.hasPrefix(old + "/")
            return wasInside ? new + state.folder.dropFirst(old.count) : state.folder
        }
    }

    func reopenFailedShells() async {
        await reopenShells { $0.situation == .shellFailed ? $0.folder : nil }
        if isActive { showSituations(checkingAgain: true) }
    }

    /// In the folder each one gets. The notice stays while one of them fails.
    private func reopenShells(in folder: (TerminalState) -> String?) async {
        await connection.reopen(connection.terminals.compactMap { state in
            guard state.project == workspace.id, let folder = folder(state) else { return nil }
            return (state.id, folder)
        })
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

    /// What is typed goes to this terminal alone, so nothing stays selected. Without the service, or with something over the
    /// terminals, the keyboard waits.
    private func giveKeyboard(_ frameView: TerminalFrameView) {
        inUse = frameView.id
        select([])
        guard connection.client != nil, !canvasView.hasCard else { return }
        frameView.surface.takeKeyboard()
    }

    private func giveKeyboardBack() {
        if let frameView = inUse.flatMap(canvasView.frameView) { giveKeyboard(frameView) }
    }

    /// The window, the app, the service, the question on the canvas or what has the keyboard in the window changed.
    func keyboardMoved() { updateSecureInput() }

    /// Always from the whole state, and never from what has just changed: a way out that was forgotten would leave the
    /// protection on for the other apps.
    private func updateSecureInput() {
        let window = canvasView.window as? CanvasWindow
        let typing = canvasView.frameViews.first { $0.surface.screen === window?.firstResponder }
        secureInput.set(
            connection.client != nil && window?.hasKeyboard == true && canvasView.dialog == nil
                && typing?.state.hidesInput == true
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
        environment().announce(frameView.spokenName)
    }

    private func reorder() {
        let byID = Dictionary(uniqueKeysWithValues: canvasView.frameViews.map { ($0.id.value, $0) })
        canvasView.frameViews = model.document.nodes.compactMap { byID[$0.terminal] }
    }

    // MARK: Enlarge

    private func toggleEnlarged(_ id: TerminalID) {
        if canvasView.enlarged != nil { return leaveEnlarged() }
        focus(id)
        notices.dropMessage()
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
        connection.client?.post(.resize(frameView.id, TerminalFrameView.grid(for: frameView.frame.size)))
    }

    // MARK: Close

    /// ⌘W. Does nothing without an enlarged, a focused or a single selected terminal, behind a question, or on the way out: Q
    /// is next to W.
    func closeFocused() {
        if let terminalToClose { requestClose(terminalToClose.id) }
    }

    var canCloseTerminal: Bool { terminalToClose != nil }

    private var terminalToClose: TerminalFrameView? {
        guard !canvasView.isCovered, !questions.isLeaving else { return nil }
        return canvasView.enlarged ?? canvasView.frameViews.first(where: \.isFocused) ?? onlySelected
    }

    private func requestClose(_ id: TerminalID) {
        Task { await close(id, evenIfRunning: false) }
    }

    private func close(_ id: TerminalID, evenIfRunning: Bool) async {
        guard let client = connection.client else { return }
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
        guard isActive, canvasView.dialog == nil, let frameView = canvasView.frameView(id) else { return }
        let content = DialogContent.closing(id, program: program, folder: folder, home: environment().home)
        questions.show(content, over: frameView) { [weak self] answer in
            guard answer == 1 else { return }
            Task { await self?.close(id, evenIfRunning: true) }
        }
    }

    // MARK: Questions

    func questionOpened(over frameView: TerminalFrameView?) {
        notices.dropMessage()
        // Behind something else, or without the service, the terminal in use is still waiting for the keyboard.
        inUseBeforeDialog = canvasView.frameViews.first(where: \.isFocused) ?? inUse.flatMap(canvasView.frameView)
        selectionBeforeDialog = model.selection
        outlinedUnderDialog = inUseBeforeDialog ?? frameView
        select([])
    }

    /// However the question ends, the keyboard goes back to where it was: the terminal in use, if it is still open, or the
    /// canvas, with the same selection. Never to a terminal the person was not using, where a key could confirm something.
    func questionClosed() {
        if let frameView = inUseBeforeDialog, frameView.window != nil {
            giveKeyboard(frameView)
        } else {
            select(selectionBeforeDialog)
        }
        inUseBeforeDialog = nil
        selectionBeforeDialog = []
        outlinedUnderDialog = nil
        updateSecureInput()
    }

    /// It ended. Out of the screen only its place goes away.
    func removeTerminal(_ id: TerminalID) {
        snapshotArrived(id)
        if isActive {
            if canvasView.enlarged?.id == id { canvasView.show(enlarged: nil) }
            canvasView.frameViews.removeAll { $0.id == id }
            updateSecureInput()
        }
        // Its undo would be of something else now.
        notices.dropMessage(about: id.value)
        if model.remove(id.value) { save() }
        guard isActive else { return }
        showSituations()
        // After the document, so that the selection comes back without it.
        if canvasView.dialog?.terminal == id { questions.answer(nil) }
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
        notices.tell(message, about: Set(change.after.keys))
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
        if connection.client != nil, isSettled { save() } else { layoutPending = true }
    }

    /// The size goes to the file with the next change, or on the way out.
    private func windowResized() {
        model.setCamera(model.camera, viewport: canvasView.bounds.size)
        if let frameView = canvasView.enlarged { fitGrid(of: frameView) }
    }

    // MARK: Layout

    /// What the file does not have yet: the last movement of the camera, or a write that failed.
    func savePending() {
        cameraSave?.cancel()
        if layoutPending || model.document.camera != savedCamera { save() }
    }

    /// Before leaving, also without the service. False when it could not be saved.
    func saveBeforeLeaving() -> Bool {
        // A project whose folder has a problem never got to the screen, and its file stays as it is.
        guard isLayoutRead, isSettled || isActive else { return true }
        savePending()
        return !layoutPending || keepsLayoutFile || connection.keepsLayoutFiles
    }

    /// Everything was saved, or left as it was because the person said so.
    func stopSaving() {
        cameraSave?.cancel()
        keepsLayoutFile = true
    }

    private func save() {
        guard !keepsLayoutFile, !connection.keepsLayoutFiles else { return }
        do {
            try layoutFile.write(model.savedDocument)
            savedCamera = model.document.camera
            saved()
        } catch LayoutError.newerVersion {
            keepsLayoutFile = true
            isLayoutNewer = true
            saved()
            if isActive { notices.notify(.newerLayout) }
        } catch {
            layoutPending = true
            saveFailed = true
            showSaveFailure()
        }
    }

    private func saved() {
        layoutPending = false
        saveFailed = false
        dismissSaveFailure()
    }

    private func dismissSaveFailure() {
        notices.dismiss(isActive ? .layoutNotSaved : .otherLayoutNotSaved(workspace))
    }

    /// The notice names the project only when it is not the one on the screen. Out of it, the one without a name is of
    /// another project.
    private func showSaveFailure() {
        if isActive { notices.dismiss(.otherLayoutNotSaved(workspace)) }
        notices.notify(isActive ? .layoutNotSaved : .otherLayoutNotSaved(workspace))
    }
}
