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
    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let notices: NoticeBoard
    private let layoutFile: LayoutFile
    private let home: String
    private let clipboard: any Clipboard
    private let model: CanvasModel
    /// Whether this project is the one on the screen.
    private var isActive = false
    /// The layout was put together with the live terminals. Until then the file stays as it is: the folder may have a
    /// problem, and the places in it are all there is to come back to.
    private(set) var isSettled = false
    private var layoutRead = false
    private var newerLayout = false
    private var layoutPending = false
    /// The camera in the layout file.
    private var savedCamera: SavedCamera?
    private var cameraSave: Task<Void, Never>?
    /// The first terminals of each visit may ask for another camera. Later ones find the canvas as it is.
    private var cameraSettled = false
    /// The grids are checked against the frames only once, because of what the last window may have left.
    private var gridsChecked = false
    /// Counts the visits to this project and the terminals the person clicked in it. Whoever takes long to come gets the
    /// keyboard only if it is the same as when it was asked for.
    private var keyboardChoice = 0
    /// Asked for, and not answered yet. The service may tell about one before that, and it still has no place.
    private var opening: Set<TerminalID> = []
    /// The terminal that had the keyboard when the dialog opened. As in the design, it stays outlined under the dialog.
    private weak var inUseBeforeDialog: TerminalFrameView? {
        didSet {
            oldValue?.keepsOutline = false
            inUseBeforeDialog?.keepsOutline = true
        }
    }

    init(
        workspace: Workspace, canvasView: CanvasView, connection: ServiceConnection, notices: NoticeBoard,
        layoutFile: LayoutFile, home: String, clipboard: any Clipboard
    ) {
        self.workspace = workspace
        self.canvasView = canvasView
        self.connection = connection
        self.notices = notices
        self.layoutFile = layoutFile
        self.home = home
        self.clipboard = clipboard
        model = CanvasModel(document: CanvasDocument(id: workspace.id))
    }

    var document: CanvasDocument { model.document }

    // MARK: On the screen

    /// Shows this project, with the camera it had. The terminals come with `showTerminals`.
    func activate(growingWindow: Bool = false) {
        keyboardChoice += 1
        if !layoutRead { readLayout(growingWindow: growingWindow) }
        takeCanvas()
        cameraSettled = false
        // Even if it did not change here: the canvas shows the camera of another project.
        canvasView.show(model.camera)
        if newerLayout { notices.notify(.newerLayout) }
        if layoutPending { showLayoutPending() }
    }

    /// From here on, what the person does on the canvas is about this project.
    func takeCanvas() {
        isActive = true
        canvasView.onDrawArea = { [weak self] frame in
            Task { await self?.openTerminal(at: frame) }
        }
        canvasView.onCamera = { [weak self] in self?.moveCamera($0) }
        canvasView.onResize = { [weak self] in self?.windowResized() }
        canvasView.onLeaveEnlarged = { [weak self] in self?.leaveEnlarged() }
        showFolder()
    }

    private func showFolder() {
        canvasView.newTerminalFolder = CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: home))
    }

    /// The folder of the project is another one from here on. The terminals already open do not move.
    func move(to folder: String) {
        // The notice names the project, which takes its name from the folder.
        if layoutPending { dismissLayoutPending() }
        workspace.folder = folder
        if layoutPending { showLayoutPending() }
        if isActive { showFolder() }
    }

    private func readLayout(growingWindow: Bool) {
        layoutRead = true
        switch layoutFile.read() {
        case .current(let document), .recovered(previous: let document?):
            if growingWindow, let saved = document.camera {
                (canvasView.window as? CanvasWindow)?.grow(toShow: saved.viewport)
            }
            model.load(document)
            savedCamera = document.camera
        case .newerVersion:
            newerLayout = true
        case .missing, .recovered(previous: nil):
            break
        }
    }

    /// Leaves the canvas to another project. The programs go on, and the service stops sending their text.
    func deactivate() {
        restoreGrid()
        savePending()
        if let client = connection.client {
            canvasView.frameViews.forEach { client.post(.detach($0.id)) }
        }
        inUseBeforeDialog = nil
        canvasView.clear()
        isActive = false
        notices.dismiss(.newerLayout)
        if layoutPending { showLayoutPending() }
    }

    /// The enlarged terminal is about to leave the screen, and its program goes on with the grid of the frame.
    func restoreGrid() {
        guard let frameView = canvasView.enlarged else { return }
        canvasView.show(enlarged: nil)
        fitGrid(of: frameView)
    }

    /// Shows again what was left open, where it was.
    func showTerminals() {
        guard let client = connection.client else { return }
        isSettled = true
        canvasView.layoutSubtreeIfNeeded()
        let alive = connection.terminals.filter { $0.project == workspace.id && !opening.contains($0.id) }
        let placed = Set(model.document.nodes.map(\.terminal))
        let changed = model.reconcile(alive: alive.map(\.id.value), visibleArea: canvasView.visibleArea)
        let frames = Dictionary(uniqueKeysWithValues: model.document.nodes.map { ($0.terminal, $0.frame) })
        for state in alive {
            guard let frame = frames[state.id.value] else { continue }
            showFrameView(state, client, at: frame)
            // The last window may have gone with this terminal enlarged. One without a saved place keeps the grid it has.
            if !gridsChecked, placed.contains(state.id.value), state.grid != TerminalFrameView.grid(for: frame.size),
               let frameView = canvasView.frameView(state.id) { fitGrid(of: frameView) }
        }
        gridsChecked = true
        reorder()
        if !cameraSettled {
            cameraSettled = true
            setCamera(model.reopeningCamera(in: canvasView.bounds.size))
        }
        if changed { save() }
        if let front = canvasView.frameViews.last { canvasView.offerKeyboard(to: front) }
    }

    /// Only for the project on the screen. What is about the others finds nothing here.
    func receive(_ notice: ServiceNotice) {
        switch notice {
        case .snapshot(let id, let bytes): attachedSurface(id)?.show(snapshot: bytes)
        case .output(let id, let bytes): attachedSurface(id)?.show(output: bytes)
        case .event(.changed(let state)): canvasView.frameView(state.id)?.update(state)
        case .event(.ended(let id)): removeTerminal(id)
        case .disconnected: serviceStopped()
        }
    }

    /// The terminal has the same id in every visit, and what the service sent for the last one may still be on its way. The
    /// text of this one comes after the answer to its `attach`.
    private func attachedSurface(_ id: TerminalID) -> TerminalSurface? {
        canvasView.frameView(id).flatMap { $0.isAttached ? $0.surface : nil }
    }

    private func serviceStopped() {
        // The terminals are gone, and the file keeps the last layout with them until another one opens.
        dropPending()
        canvasView.show(dialog: nil)
        canvasView.show(enlarged: nil)
        model.removeAll()
        canvasView.frameViews = []
    }

    // MARK: Open

    /// The answer may come with another project on the screen. The terminal is still of this one, where it was drawn.
    private func openTerminal(at frame: CGRect) async {
        let choice = keyboardChoice
        // After a failure the reason is still on the canvas, and drawing an area must not create anything.
        guard let client = await connection.connect() else { return }

        let id = TerminalID()
        opening.insert(id)
        defer { opening.remove(id) }
        let request = Request.open(
            id: id, project: workspace.id, folder: workspace.folder, grid: TerminalFrameView.grid(for: frame.size)
        )
        let state: TerminalState
        do {
            state = try await client.request(request, as: TerminalState.self)
        } catch {
            guard connection.client === client else { return }
            if error as? NexoError == .channelClosed { connection.lost() } else { await onOpenFailed?() }
            return
        }
        guard connection.client === client else { return }
        let known = connection.add(state)
        notices.dismiss(.serviceStopped)
        notices.dismiss(.shellFailedToOpen)
        // The folder is good after all.
        if !isSettled, isActive { showTerminals() }
        model.add(id.value, at: frame)
        if isActive {
            showFrameView(known, client, at: frame)
            reorder()
        }
        save()
        if isActive, choice == keyboardChoice, canvasView.enlarged == nil, let frameView = canvasView.frameView(id) {
            canvasView.offerKeyboard(to: frameView)
        }
    }

    private func showFrameView(_ state: TerminalState, _ client: NexoClient, at frame: CGRect) {
        let id = state.id
        let frameView = TerminalFrameView(state: state, theme: canvasView.theme, home: home, clipboard: clipboard)
        frameView.frame = frame
        frameView.surface.onInput = { client.sendInput(id, $0) }
        frameView.surface.onClick = { [weak self] in self?.focus(id) }
        frameView.surface.cursorAbove = { [weak canvasView] in canvasView?.cursorAbove($0) }
        frameView.surface.pointerReaches = { [weak canvasView] in canvasView?.pointerReaches($0) ?? true }
        frameView.surface.isCovered = { [weak canvasView] in canvasView?.coversTerminals ?? false }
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
                _ = try await client.request(.attach(id), as: Done.self) { @MainActor [weak frameView] in
                    frameView?.isAttached = true
                }
                // The project may have left the screen before this request went out.
                if canvasView.frameView(id) == nil { client.post(.detach(id)) }
            } catch NexoError.unknownTerminal {
                connection.forget(id)
                removeTerminal(id)
            } catch {}
        }
    }

    // MARK: Focus and order

    private func focus(_ id: TerminalID) {
        keyboardChoice += 1
        if model.bringToFront(id.value) {
            reorder()
            save()
        }
        if let frameView = canvasView.frameView(id) { giveKeyboard(frameView) }
    }

    /// Only for what the person does on the terminal itself. See `CanvasView.offerKeyboard`.
    private func giveKeyboard(_ frameView: TerminalFrameView) {
        frameView.surface.takeKeyboard()
    }

    private func reorder() {
        let byID = Dictionary(uniqueKeysWithValues: canvasView.frameViews.map { ($0.id.value, $0) })
        canvasView.frameViews = model.document.nodes.compactMap { byID[$0.terminal] }
    }

    // MARK: Enlarge

    private func toggleEnlarged(_ id: TerminalID) {
        if canvasView.enlarged != nil { return leaveEnlarged() }
        focus(id)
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

    /// ⌘W. Without an enlarged or a focused terminal, or with something over it, does nothing.
    func closeFocused() {
        if let frameView = canvasView.terminalToClose { requestClose(frameView.id) }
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
        guard canvasView.dialog == nil, let frameView = canvasView.frameView(id) else { return }
        inUseBeforeDialog = canvasView.terminalInUse ?? frameView
        canvasView.show(dialog: DialogView(
            terminal: id, program: program, folder: folder, home: home, theme: canvasView.theme,
            onCancel: { [weak self] in self?.dismissDialog() },
            onConfirm: { [weak self] in
                self?.dismissDialog()
                Task { await self?.close(id, evenIfRunning: true) }
            }
        ))
    }

    /// Something about a folder, over whatever is on the canvas. It takes the place of another question.
    func ask(_ content: DialogContent, onConfirm: @escaping () -> Void) {
        if canvasView.dialog == nil { inUseBeforeDialog = canvasView.terminalInUse }
        canvasView.show(dialog: DialogView(
            content, theme: canvasView.theme,
            onCancel: { [weak self] in self?.dismissDialog() },
            onConfirm: { [weak self] in
                self?.dismissDialog()
                onConfirm()
            }
        ))
    }

    /// However the question ends, the keyboard goes back to the terminal in use, if it is still open.
    private func dismissDialog() {
        canvasView.show(dialog: nil)
        canvasView.offerKeyboard(to: inUseBeforeDialog ?? canvasView.terminalInUse)
        inUseBeforeDialog = nil
    }

    private func removeTerminal(_ id: TerminalID) {
        if isActive {
            if canvasView.enlarged?.id == id { canvasView.show(enlarged: nil) }
            canvasView.frameViews.removeAll { $0.id == id }
            if canvasView.dialog?.terminal == id { dismissDialog() }
        }
        if model.remove(id.value) { save() }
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

    // MARK: Layout

    /// What the file does not have yet: the last movement of the camera, or a write that failed.
    func savePending() {
        cameraSave?.cancel()
        if layoutPending || model.document.camera != savedCamera { save() }
    }

    /// Without the service nothing is written: the canvas has no terminals then, and the file still does.
    private func save() {
        guard !newerLayout, isSettled, connection.client != nil else { return }
        do {
            try layoutFile.write(model.document)
            savedCamera = model.document.camera
            dropPending()
        } catch LayoutError.newerVersion {
            newerLayout = true
            dropPending()
            if isActive { notices.notify(.newerLayout) }
        } catch {
            layoutPending = true
            showLayoutPending()
        }
    }

    /// There is nothing left to write.
    func dropPending() {
        layoutPending = false
        dismissLayoutPending()
    }

    private func dismissLayoutPending() {
        notices.dismiss(isActive ? .layoutNotSaved : .otherLayoutNotSaved(workspace))
    }

    /// The notice names the project only when it is not the one on the screen.
    private func showLayoutPending() {
        notices.dismiss(isActive ? .otherLayoutNotSaved(workspace) : .layoutNotSaved)
        notices.notify(isActive ? .layoutNotSaved : .otherLayoutNotSaved(workspace))
    }
}
