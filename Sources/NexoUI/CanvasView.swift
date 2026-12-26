import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas: the grid, the frames and whatever sits above them. It only shows and reports. `CanvasController` decides.
/// There is a single one, which shows one project at a time.
///
/// The frames and the preview are in document points, and the camera moves them. Everything else stays where it is.
final class CanvasView: NSView {
    /// The person drew this area with the tool. In document points.
    var onDrawArea: ((CGRect) -> Void)?
    /// Where the next terminal starts, as the preview shows it.
    var newTerminalFolder = ""
    /// The Git branch (or "Sem Git" / "HEAD destacado") shown on the right of the preview.
    var newTerminalBranch: String? { didSet { preview?.branchText = newTerminalBranch } }
    var onThemeChange: ((Theme) -> Void)?
    var onCamera: ((CameraChange) -> Void)?
    /// The canvas has a new size. While the person drags the window edge, it comes only at the end.
    var onResize: (() -> Void)?
    /// The person wants out of the enlarged terminal.
    var onLeaveEnlarged: (() -> Void)?
    /// The terminal tool just turned on.
    var onToolActivate: (() -> Void)?
    /// The person clicked the workspace bar.
    var onTogglePanel: (() -> Void)?
    /// The person dismissed the workspace panel (Esc or click outside).
    var onDismissPanel: (() -> Void)?
    /// The person pressed Esc while a slow folder was being read.
    var onCancelReading: (() -> Void)?

    let toolbar: ToolbarView
    let workspaceBar: WorkspaceBar
    let emptyCanvasView: EmptyCanvasView
    private(set) lazy var zoomControls = ZoomControls(theme: theme) { [weak self] in self?.request($0) }
    /// Shows while there are terminals and none is in view.
    private(set) var showItems: ActionButton?
    /// Shows while a terminal is enlarged.
    private(set) lazy var exitButton = ActionButton("Voltar ao canvas", style: .canvas, theme: theme)
    /// The terminal that takes the whole canvas. The camera waits as it was.
    private(set) var enlarged: TerminalFrameView?
    /// Of the enlarged terminal, in the document.
    private var savedFrame = CGRect.zero
    private(set) var camera = Camera()
    private(set) var theme: Theme
    private(set) var workspacePanel: WorkspacePanelHostView?
    private(set) var welcomeView: WelcomeHostView?
    private(set) var openingView: OpeningHostView?
    private(set) var notice: NoticeView?
    private(set) var dialog: DialogView?
    private(set) var preview: TerminalPreviewView?
    private(set) var tip: TipView?
    private weak var tipOwner: TerminalFrameView?
    /// Only frames, so that reordering them does not disturb what sits above.
    private let framesLayer = WorldView()
    private let previewLayer = WorldView()
    private let overlayLayer = LayerView()
    // What may cover the rest has a level of its own, so that it does not matter which one comes first.
    private let welcomeLayer = LayerView()
    private let noticeLayer = LayerView()
    private let panelLayer = LayerView()
    private let openingLayer = LayerView()
    private let dialogLayer = LayerView()

    init(theme: Theme) {
        self.theme = theme
        toolbar = ToolbarView(theme: theme)
        workspaceBar = WorkspaceBar(theme: theme)
        emptyCanvasView = EmptyCanvasView(theme: theme)
        super.init(frame: CGRect(origin: .zero, size: Metrics.window))
        wantsLayer = true
        emptyCanvasView.frame = bounds
        emptyCanvasView.autoresizingMask = [.width, .height]
        addSubview(emptyCanvasView)
        // From the bottom to the top.
        for layerView in [
            framesLayer, previewLayer, overlayLayer, welcomeLayer, noticeLayer, panelLayer, openingLayer, dialogLayer,
        ] {
            layerView.frame = bounds
            layerView.autoresizingMask = [.width, .height]
            addSubview(layerView)
        }
        overlayLayer.addSubview(toolbar)
        overlayLayer.addSubview(workspaceBar)
        overlayLayer.addSubview(zoomControls)
        overlayLayer.addSubview(exitButton)
        exitButton.frame = Metrics.Enlarged.exit
        exitButton.isHidden = true
        exitButton.onClick = { [weak self] in self?.onLeaveEnlarged?() }
        zoomControls.show(scale: camera.scale)
        toolbar.terminalButton.onClick = { [weak self] in self?.toggleTool() }
        workspaceBar.onClick = { [weak self] in self?.onTogglePanel?() }
        // The movement comes from the window. According to SwiftTerm, macOS 26 may add clicks nobody made when a tracking
        // area asks for it.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self
        ))
        // The gesture depends on the app being in front: without it, the release may never arrive.
        NotificationCenter.default.addObserver(
            self, selector: #selector(deactivateTool), name: NSApplication.didResignActiveNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Frames

    /// In drawing order: the last one is in front.
    var frameViews: [TerminalFrameView] {
        get { framesLayer.subviews.compactMap { $0 as? TerminalFrameView } }
        // Replacing the list reorders without taking any view out of the window, so the keyboard and the current drag go on.
        set {
            framesLayer.subviews = newValue
            hideOtherFrames()
            updateChromeVisibility()
            contentChanged()
            updateShowItems()
        }
    }

    func frameView(_ id: TerminalID) -> TerminalFrameView? { frameViews.first { $0.id == id } }

    /// Something came or left under the pointer, which may not move for a while.
    private func contentChanged() {
        layoutSubtreeIfNeeded()
        frameViews.forEach { $0.closeButton.updateHover() }
        updateCursor()
    }

    func showTip(for frameView: TerminalFrameView, _ visible: Bool) {
        // The X the pointer left may only say so after the tip already belongs to another.
        guard visible || tipOwner === frameView else { return }
        tip?.removeFromSuperview()
        tip = nil
        tipOwner = visible ? frameView : nil
        guard visible else { return }
        let newTip = TipView(theme: theme)
        let closeFrame = convert(frameView.closeButton.bounds, from: frameView.closeButton)
        let distance = Metrics.TerminalFrame.tipAboveClose
        newTip.frame.origin.x = min(max(closeFrame.midX - newTip.frame.width / 2, 0), bounds.width - newTip.frame.width)
        newTip.frame.origin.y = closeFrame.midY - distance - newTip.frame.height
        if newTip.frame.minY < 0 { newTip.frame.origin.y = closeFrame.midY + distance }
        overlayLayer.addSubview(newTip)
        tip = newTip
    }

    /// Takes away everything that belongs to a project, and what the person was in the middle of doing in it. Not even
    /// the rest of a scroll, or a key, gets to the next one.
    func clear() {
        nextInUse = nil
        window?.makeFirstResponder(self)
        show(panel: nil)
        show(dialog: nil)
        show(enlarged: nil)
        cancelGestures()
        deactivateTool()
        frameViews = []
    }

    // MARK: Enlarged terminal

    /// Fills the canvas with this terminal, or brings the canvas back as it was. The frame stays in its layer: a terminal
    /// view that leaves the window ends.
    func show(enlarged id: TerminalID?) {
        let replacement = id.flatMap(frameView)
        guard replacement !== enlarged else { return }
        cancelGestures()
        deactivateTool()
        show(panel: nil)
        enlarged?.frame = savedFrame
        enlarged?.isEnlarged = false
        enlarged = replacement
        if let replacement {
            savedFrame = replacement.frame
            replacement.isEnlarged = true
            replacement.surface.screen.wasUsed = false
        }
        changedMode = true
        updateChromeVisibility()
        hideOtherFrames()
        applyCamera()
        placeEnlarged()
        contentChanged()
        if let tipOwner { showTip(for: tipOwner, true) }
        updateShowItems()
    }

    private func updateChromeVisibility() {
        let showCanvasChrome = welcomeView == nil && enlarged == nil
        toolbar.isHidden = !showCanvasChrome
        workspaceBar.isHidden = !showCanvasChrome
        zoomControls.isHidden = !showCanvasChrome
        exitButton.isHidden = enlarged == nil || welcomeView != nil
        emptyCanvasView.isHidden = !showCanvasChrome || !frameViews.isEmpty || isToolActive
    }

    private func hideOtherFrames() {
        frameViews.forEach { $0.isHidden = enlarged != nil && $0 !== enlarged }
    }

    private func placeEnlarged() {
        typealias E = Metrics.Enlarged
        enlarged?.frame = CGRect(
            x: E.side, y: E.top, width: bounds.width - E.side * 2, height: bounds.height - E.top - E.bottom
        )
    }

    // MARK: Camera

    func show(_ camera: Camera) {
        self.camera = camera
        applyCamera()
        zoomControls.show(scale: camera.scale)
        contentChanged()
        // The X is still under the pointer, in another place.
        if let tipOwner { showTip(for: tipOwner, true) }
        updateShowItems()
    }

    private func applyCamera() {
        [framesLayer, previewLayer].forEach { $0.show(shownCamera) }
        needsDisplay = true
    }

    /// An enlarged terminal shows at its real size.
    private var shownCamera: Camera {
        enlarged == nil ? camera.aligned(toPixelsPerPoint: window?.backingScaleFactor ?? 1) : Camera()
    }

    /// Neither while drawing an area, which would slip from under the pointer, nor behind the question.
    private var takesGestures: Bool {
        if case .drawing = press { return false }
        return dialog == nil && welcomeView == nil && openingView == nil
    }

    var canMoveCamera: Bool { takesGestures && enlarged == nil }
    /// Whether there is a project to go to.
    var hasProjects = false
    var canSwitchProject: Bool { hasProjects && dialog == nil && openingView == nil }

    /// Scroll and pinch gestures over a SwiftUI card belong to it and never move the canvas.
    func keepsScrollInOverlay(at point: CGPoint) -> Bool {
        [workspacePanel, welcomeView, openingView].contains { $0?.frame.contains(point) == true }
    }

    func request(_ change: CameraChange) {
        if canMoveCamera { onCamera?(change) }
    }

    private var scrolling = ScrollGesture()
    private var pinching = ScrollGesture()

    func navigate(_ gesture: PointerGesture) {
        if dialog == nil, keepsScrollInOverlay(at: gesture.point) {
            return
        }
        switch gesture.kind {
        case .scroll(let delta):
            switch scrolling.target(for: gesture, pick: { startScroll(at: gesture.point) }) {
            case .canvas: request(.pan(delta))
            case .terminal(let id):
                guard takesGestures, let surface = frameView(id)?.surface else { break }
                surface.scroll(by: delta.height / shownCamera.scale, at: surface.convert(gesture.point, from: self))
            case nil: break
            }
        case .magnify(let factor):
            if pinching.target(for: gesture, pick: { .canvas }) != nil { request(.zoom(factor, at: gesture.point)) }
        }
        // What is left of a gesture that found the camera held does not move it later.
        if !takesGestures { cancelGestures() }
    }

    private func startScroll(at point: CGPoint) -> ScrollTarget? {
        let found = view(at: point), under = frameViews.first { found?.isDescendant(of: $0) == true }
        let takesScroll = enlarged == nil ? under?.isFocused == true : under === enlarged
        guard let under, takesScroll else { return enlarged == nil ? .canvas : nil }
        under.surface.beginScroll()
        return .terminal(under.id)
    }

    private func cancelGestures() {
        scrolling.cancel()
        pinching.cancel()
    }

    /// The part of the document in view, without the strip at the top.
    var visibleArea: CGRect {
        let top = min(CanvasMetrics.topInset, bounds.height)
        return camera.toDocument(CGRect(x: 0, y: top, width: bounds.width, height: bounds.height - top))
    }

    private var pendingShowItems: Task<Void, Never>?

    /// The button leaves as soon as a terminal shows, and comes only once everything stops.
    private func updateShowItems() {
        pendingShowItems?.cancel()
        pendingShowItems = nil
        let count = frameViews.count
        let isAway = welcomeView == nil && enlarged == nil && count > 0
            && !frameViews.contains { camera.shows($0.frame, in: bounds.size) }
        let text = count == 1 ? "Mostrar o item do canvas" : "Mostrar os \(count) itens do canvas"
        if isAway, showItems?.label.text == text { return }
        let hadButton = showItems != nil
        showItems?.removeFromSuperview()
        showItems = nil
        if hadButton { contentChanged() }
        guard isAway else { return }
        if hadButton { return addShowItems(text) }
        pendingShowItems = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { self?.addShowItems(text) }
        }
    }

    private func addShowItems(_ text: String) {
        let button = ActionButton(text, style: .primary, theme: theme)
        button.onClick = { [weak self] in self?.request(.fitAll) }
        overlayLayer.addSubview(button, positioned: .below, relativeTo: toolbar)
        showItems = button
        placeShowItems()
        contentChanged()
    }

    private func placeShowItems() {
        guard let showItems else { return }
        typealias S = Metrics.ShowItems
        let width = showItems.label.naturalWidth + S.sideMargin * 2
        showItems.frame = CGRect(
            x: (bounds.midX - width / 2).rounded(), y: (bounds.midY - S.aboveMiddle - S.height / 2).rounded(),
            width: width, height: S.height
        )
    }

    // MARK: Panels, welcome, notice and dialog

    /// Whether something the person has to leave first is over the terminals. A shortcut then is not meant for them.
    var coversTerminals: Bool { hasCard || window?.attachedSheet != nil }

    /// The same, only with what is in the canvas. A sheet is another window, with a keyboard of its own.
    private var hasCard: Bool { dialog != nil || workspacePanel != nil || openingView != nil || welcomeView != nil }

    /// The one ⌘W closes.
    var terminalToClose: TerminalFrameView? {
        coversTerminals ? nil : enlarged ?? frameViews.first(where: \.isFocused)
    }

    /// Waits for the keyboard until nothing is over the terminals: it had it before, or came meanwhile.
    private weak var nextInUse: TerminalFrameView?
    private var waitingTerminal: TerminalFrameView? { frameViews.first { $0 === nextInUse } }

    /// The terminal the person is typing in, even while something over it has the keyboard.
    var terminalInUse: TerminalFrameView? { waitingTerminal ?? frameViews.first(where: \.isFocused) }

    /// Every keyboard given without a click on the terminal comes through here: what the person types in something over
    /// the terminals is not for them. Without a terminal, the canvas has it.
    func offerKeyboard(to frameView: TerminalFrameView?) {
        nextInUse = hasCard ? frameView : nil
        if !hasCard {
            giveKeyboard(to: frameView)
        } else if window?.firstResponder === window {
            // Whoever had it left. Until something takes it, a key has nowhere to go.
            window?.makeFirstResponder(self)
        }
    }

    /// However the panel leaves, the keyboard goes back to the terminal in use, if it is still open.
    func show(panel replacement: WorkspacePanelHostView?) {
        defer { contentChanged() }
        guard replacement != nil || workspacePanel != nil else { return }
        let inUse = terminalInUse
        workspacePanel?.removeFromSuperview()
        workspacePanel = replacement
        offerKeyboard(to: inUse)
        guard let replacement else { return }
        // The field may take a moment to come, and what is typed until then is not for the terminal either.
        window?.makeFirstResponder(self)
        deactivateTool()
        panelLayer.addSubview(replacement)
        replacement.place(in: bounds)
        replacement.focusFilter()
    }

    func show(welcome replacement: WelcomeHostView?) {
        defer { contentChanged() }
        welcomeView?.removeFromSuperview()
        welcomeView = replacement
        if let replacement {
            deactivateTool()
            show(panel: nil)
            welcomeLayer.addSubview(replacement)
            replacement.place(in: bounds)
        }
        placeNotice()
        updateChromeVisibility()
        updateShowItems()
    }

    /// As with the panel, the terminal in use waits for the keyboard until the reading ends.
    func show(opening replacement: OpeningHostView?) {
        defer { contentChanged() }
        guard replacement != nil || openingView != nil else { return }
        let inUse = terminalInUse
        openingView?.removeFromSuperview()
        openingView = replacement
        offerKeyboard(to: inUse)
        guard let replacement else { return }
        // A question that is already there is over the reading, and goes on with it.
        if dialog == nil { window?.makeFirstResponder(self) }
        deactivateTool()
        show(panel: nil)
        openingLayer.addSubview(replacement)
        replacement.place(in: bounds)
    }

    func show(notice replacement: CanvasNotice?, onAction: @escaping () -> Void = {}) {
        guard notice?.notice != replacement else { return }
        notice?.removeFromSuperview()
        notice = replacement.map { NoticeView($0, theme: theme, onAction: onAction) }
        if let notice {
            noticeLayer.addSubview(notice)
            placeNotice()
        }
        contentChanged()
    }

    /// Lower than usual where it would cover the buttons of the welcome card. The zoom controls are not there then.
    private func placeNotice() {
        guard let notice else { return }
        notice.place(in: bounds)
        if let welcomeView, notice.frame.intersects(welcomeView.frame) {
            notice.place(in: bounds, bottomInset: Metrics.Welcome.margin)
        }
    }

    func show(dialog replacement: DialogView?) {
        defer { contentChanged() }
        dialog?.removeFromSuperview()
        dialog = replacement
        guard let replacement else { return }
        deactivateTool()
        show(panel: nil)
        replacement.frame = bounds
        replacement.autoresizingMask = [.width, .height]
        dialogLayer.addSubview(replacement)
        replacement.takeKeyboard()
    }

    // MARK: Tool

    /// What the button that is down is doing.
    private enum Press {
        case none
        /// It belongs to this view. `nil` when there is nothing to click there.
        case forwarded(NSView?)
        case drawing(AreaDrawing)
        /// What is left of a drawing that ended before the release.
        case cancelled
    }

    private var press = Press.none
    /// While active, pressing the canvas draws an area.
    private(set) var isToolActive = false {
        didSet {
            toolbar.terminalButton.isActive = isToolActive
            updateChromeVisibility()
            updateCursor()
            if isToolActive && !oldValue { onToolActivate?() }
        }
    }

    private func toggleTool() {
        if isToolActive {
            deactivateTool()
        } else if dialog == nil, enlarged == nil, welcomeView == nil, openingView == nil {
            isToolActive = true
        }
    }

    @objc func deactivateTool() {
        if case .drawing = press { press = .cancelled }
        preview?.removeFromSuperview()
        preview = nil
        if isToolActive { isToolActive = false }
    }

    /// The window hands events here before anyone else: what is at the top is under the title bar, a drawing may start
    /// over a terminal, and Esc would go to the focused one. Returns true when the event ends here.
    func handleTool(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        switch (event.type, press) {
        case (.leftMouseDown, _):
            press = .none
            guard dialog == nil else { return false }
            if let openingView {
                return !openingView.frame.contains(point) && !isTitleBar(point)
            }
            if let workspacePanel {
                if workspacePanel.frame.contains(point) { return false }
                press = .cancelled
                onDismissPanel?()
                return true
            }
            if welcomeView != nil { return false }
            if event.clickCount < 2 { changedMode = false }
            if changedMode {
                press = .cancelled
            } else if isControl(point) {
                forward(event, to: view(at: point) as? Clickable)
            } else if isToolActive {
                press = .drawing(AreaDrawing(
                    from: camera.toDocument(point), minimum: CanvasMetrics.minTerminal,
                    slack: CanvasMetrics.clickSlack / camera.scale
                ))
            } else if point.y < CanvasMetrics.topInset, let target = view(at: point), target !== self {
                forward(event, to: target)
            } else {
                return false
            }
        case (.leftMouseDragged, .drawing(var drawing)):
            drawing.move(to: camera.toDocument(point), visibleArea: visibleArea)
            press = .drawing(drawing)
            if let area = drawing.area { showPreview(area) }
        case (.leftMouseUp, .drawing(let drawing)):
            press = .none
            // A click draws nothing, and the tool waits for the next press.
            guard let area = drawing.area else { break }
            deactivateTool()
            onDrawArea?(area)
        case (.leftMouseDragged, .forwarded(let target)):
            target?.mouseDragged(with: event)
        case (.leftMouseUp, .forwarded(let target)):
            press = .none
            target?.mouseUp(with: event)
        case (.leftMouseUp, .cancelled):
            press = .none
        case (.leftMouseDragged, .cancelled):
            break
        case (.keyDown, _):
            if let panel = workspacePanel, dialog == nil, takesPanelKey(event, in: panel) {
                tookKey = true
                return true
            }
            // Holding the key down does not reach the program after the first one did its job here.
            if !event.isARepeat || !tookKey { tookKey = takesEsc(event) }
            return tookKey
        default:
            return false
        }
        return true
    }

    /// The first click of a double one enlarged a terminal or brought the canvas back. The second would land on whatever
    /// came under the pointer.
    private var changedMode = false
    private var tookKey = false

    private func takesPanelKey(_ event: NSEvent, in panel: WorkspacePanelHostView) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        if (window?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true { return false }
        switch event.charactersIgnoringModifiers {
        case String(UnicodeScalar(NSDownArrowFunctionKey)!):
            panel.model.moveSelection(delta: 1)
            return true
        case String(UnicodeScalar(NSUpArrowFunctionKey)!):
            panel.model.moveSelection(delta: -1)
            return true
        case "\r", "\u{03}":
            panel.model.confirmSelection()
            return true
        default:
            return false
        }
    }

    private func takesEsc(_ event: NSEvent) -> Bool {
        guard event.charactersIgnoringModifiers == "\u{1B}" else { return false }
        if dialog != nil { return false }
        if openingView != nil {
            onCancelReading?()
            return true
        }
        if workspacePanel != nil {
            onDismissPanel?()
            return true
        }
        if isToolActive {
            deactivateTool()
            return true
        }
        guard let enlarged, event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command]) else {
            return false
        }
        // Once the person uses the terminal, the key is of the program, as in every terminal.
        let screen = enlarged.surface.screen
        if enlarged.isFocused, screen.wasUsed || screen.hasMarkedText() { return false }
        onLeaveEnlarged?()
        return true
    }

    private func forward(_ event: NSEvent, to target: NSView?) {
        press = .forwarded(target)
        target?.mouseDown(with: event)
    }

    /// The bars and the button of the canvas work the same with the tool on.
    private func isControl(_ point: CGPoint) -> Bool {
        [toolbar, workspaceBar, zoomControls, exitButton, showItems].contains { $0?.isHidden == false && $0?.frame.contains(point) == true }
    }

    private func showPreview(_ area: CGRect) {
        let preview = preview ?? TerminalPreviewView(folder: newTerminalFolder, branch: newTerminalBranch, theme: theme)
        preview.frame = area
        if preview.superview == nil { previewLayer.addSubview(preview) }
        self.preview = preview
    }

    // MARK: Pointer

    /// The last place of the pointer in the canvas. `nil` when it left.
    private var pointer: CGPoint?

    override func mouseEntered(with event: NSEvent) { pointerMoved(event) }
    override func mouseExited(with event: NSEvent) { pointer = nil }
    override func cursorUpdate(with event: NSEvent) { pointerMoved(event) }

    func pointerMoved(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointer = bounds.contains(point) ? point : nil
        updateCursor()
    }

    /// The canvas decides for everything in it, because only what is on top under the pointer counts.
    private func updateCursor() {
        guard let pointer, let cursor = cursor(at: pointer), NSCursor.current != cursor else { return }
        cursor.set()
    }

    /// `nil` at the edges, where macOS shows how the window resizes.
    private func cursor(at point: CGPoint) -> NSCursor? {
        switch (window as? CanvasWindow)?.zone(at: convert(point, to: nil)) {
        case .edge: return nil
        case .macButton: return .arrow
        case .canvas, nil: break
        }
        if isToolActive, !isControl(point) { return .crosshair }
        let found = view(at: point)
        switch found {
        case is Clickable: return .pointingHand
        case let screen as TerminalScreenView: return screen.textCursor
        default: return isFilterField(found, at: point) ? .iBeam : .arrow
        }
    }

    /// The field where the person types in the panel. `found` is what a click at `point` reaches.
    private func isFilterField(_ found: NSView?, at point: CGPoint) -> Bool {
        guard let workspacePanel, let field = workspacePanel.filterField, found?.isDescendant(of: workspacePanel) == true else {
            return false
        }
        return convert(field.bounds, from: field).contains(point)
    }

    /// Whether the pointer gets to the text of this terminal, with nothing on top.
    func pointerReaches(_ screen: TerminalScreenView) -> Bool {
        guard let pointer else { return true }
        return !isToolActive && view(at: pointer) === screen
    }

    /// What this terminal shows instead of its own cursor, when it is not what the pointer reaches.
    func cursorAbove(_ screen: TerminalScreenView) -> NSCursor? {
        guard let pointer, !pointerReaches(screen) else { return nil }
        // At the edges it is the one macOS already shows.
        return cursor(at: pointer) ?? .current
    }

    /// What a click here would reach.
    private func view(at point: CGPoint) -> NSView? {
        let found = hitTest(convert(point, to: superview))
        // The library puts views of its own over the text, such as its cursor.
        return frameViews.map(\.surface.screen).first { found?.isDescendant(of: $0) == true } ?? found
    }

    /// The free strip at the top, which works as the title bar of the window.
    func isTitleBar(_ point: CGPoint) -> Bool {
        point.y < CanvasMetrics.topInset && view(at: point) === self
    }

    // MARK: Theme

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let newTheme = Theme(effectiveAppearance)
        guard newTheme != theme else { return }
        theme = newTheme
        needsDisplay = true
        toolbar.apply(newTheme)
        workspaceBar.apply(newTheme)
        emptyCanvasView.apply(newTheme)
        zoomControls.apply(newTheme)
        showItems?.apply(newTheme)
        exitButton.apply(newTheme)
        frameViews.forEach { $0.apply(newTheme) }
        preview?.apply(newTheme)
        tip?.apply(newTheme)
        workspacePanel?.apply(newTheme)
        welcomeView?.apply(newTheme)
        openingView?.apply(newTheme)
        notice?.apply(newTheme)
        dialog?.apply(newTheme)
        onThemeChange?(newTheme)
    }

    // MARK: Drawing

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        guard changed else { return }
        placeEnlarged()
        updateShowItems()
        if !inLiveResize { onResize?() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // The pixels of another screen have another size.
        applyCamera()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onResize?()
    }

    override func layout() {
        super.layout()
        typealias B = Metrics.Toolbar
        toolbar.frame = CGRect(x: (bounds.width - B.size.width) / 2, y: B.y, width: B.size.width, height: B.size.height)
        workspaceBar.place(in: bounds, toolbarMinX: toolbar.frame.minX)
        emptyCanvasView.frame = bounds
        zoomControls.place(in: bounds)
        placeShowItems()
        workspacePanel?.place(in: bounds)
        welcomeView?.place(in: bounds)
        openingView?.place(in: bounds)
        placeNotice()
    }

    override func draw(_ dirtyRect: NSRect) {
        let tokens = Tokens.of(theme)
        tokens.canvas.ns.setFill()
        dirtyRect.fill()

        tokens.gridLines.ns.setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = Metrics.gridThickness
        for x in Self.gridLines(from: shownCamera.origin.x, scale: shownCamera.scale, length: bounds.width) {
            lines.move(to: CGPoint(x: x, y: 0))
            lines.line(to: CGPoint(x: x, y: bounds.height))
        }
        for y in Self.gridLines(from: shownCamera.origin.y, scale: shownCamera.scale, length: bounds.height) {
            lines.move(to: CGPoint(x: 0, y: y))
            lines.line(to: CGPoint(x: bounds.width, y: y))
        }
        lines.stroke()
    }

    /// Where the lines cross one side of the canvas, with the document at `origin` in its start.
    static func gridLines(from origin: CGFloat, scale: CGFloat, length: CGFloat) -> [CGFloat] {
        var step = Metrics.gridStep
        while step * scale < Metrics.minGridStep { step *= 2 }
        let first = (origin / step).rounded(.up), last = ((origin + length / scale) / step).rounded(.down)
        return stride(from: first, through: last, by: 1).map { ($0 * step - origin) * scale }
    }

    // MARK: Focus

    override var acceptsFirstResponder: Bool { true }

    /// Without a terminal, or with one that is gone, the canvas keeps it.
    private func giveKeyboard(to frameView: TerminalFrameView?) {
        if let frameView, frameView.window != nil {
            frameView.surface.takeKeyboard()
        } else {
            window?.makeFirstResponder(self)
        }
    }

    /// Clicking the empty canvas takes the keyboard away from the terminal.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    /// Without a focused terminal, a key has nowhere to go, and the Mac does not need to beep.
    override func keyDown(with event: NSEvent) {}
}

extension Theme {
    init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}
