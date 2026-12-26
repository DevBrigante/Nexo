import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas: the grid, the frames and whatever sits above them. It only shows and reports. `CanvasController` decides.
///
/// The frames and the preview are in document points, and the camera moves them. Everything else stays where it is.
final class CanvasView: NSView {
    /// The person drew this area with the tool. In document points.
    var onDrawArea: ((CGRect) -> Void)?
    var onToolChange: ((Bool) -> Void)?
    var onStartDrawing: (() -> Void)?
    /// The person clicked the empty canvas, and no terminal has the keyboard any more.
    var onEmptyClick: (() -> Void)?
    var onThemeChange: ((Theme) -> Void)?
    var onCamera: ((CameraChange) -> Void)?
    /// The canvas has a new size. While the person drags the window edge, it comes only at the end.
    var onResize: (() -> Void)?
    /// The person wants out of the enlarged terminal.
    var onLeaveEnlarged: (() -> Void)?
    /// A press started to draw, move, resize or select.
    var onGesture: (() -> Void)?
    /// A key while the canvas has the keyboard.
    var onKey: ((CanvasKey) -> Void)?
    /// Esc gave a terminal back the size it had.
    var onCancelResize: (() -> Void)?

    let toolbar: ToolbarView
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
    private(set) var notice: NoticeView?
    private(set) var loading: LoadingView?
    private(set) var dialog: DialogView?
    private(set) var preview: TerminalPreviewView?
    private(set) var tip: TipView?
    private weak var tipOwner: TerminalFrameView?
    /// Only frames, so that reordering them does not disturb what sits above.
    private let framesLayer = WorldView()
    private let previewLayer = WorldView()
    private let overlayLayer = LayerView()
    private(set) lazy var arrange = ArrangeInteraction(canvas: self)

    /// `notifications` is where macOS tells about the app.
    init(theme: Theme, notifications: NotificationCenter = .default) {
        self.theme = theme
        toolbar = ToolbarView(theme: theme)
        super.init(frame: CGRect(origin: .zero, size: Metrics.window))
        wantsLayer = true
        for layerView in [framesLayer, previewLayer, arrange.overlay, overlayLayer] {
            layerView.frame = bounds
            layerView.autoresizingMask = [.width, .height]
            addSubview(layerView)
        }
        overlayLayer.addSubview(toolbar)
        overlayLayer.addSubview(zoomControls)
        overlayLayer.addSubview(exitButton)
        for view in [arrange.bar, arrange.countTag, arrange.sizeTag] { overlayLayer.addSubview(view) }
        exitButton.frame = Metrics.Enlarged.exit
        exitButton.isHidden = true
        exitButton.onClick = { [weak self] in self?.onLeaveEnlarged?() }
        zoomControls.show(scale: camera.scale)
        toolbar.terminalButton.onClick = { [weak self] in self?.toggleTool() }
        // The movement comes from the window. According to SwiftTerm, macOS 26 may add clicks nobody made when a tracking
        // area asks for it.
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self
        ))
        // The gesture depends on the app being in front: without it, the release may never arrive.
        notifications.addObserver(
            self, selector: #selector(appLeftFront), name: NSApplication.didResignActiveNotification, object: nil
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
            takeLostKeyboard()
            if !arrange.hasItsTerminals { cancelArranging() }
            hideOtherFrames()
            contentChanged()
            updateShowItems()
        }
    }

    func frameView(_ id: TerminalID) -> TerminalFrameView? { frameViews.first { $0.id == id } }

    /// Puts these frames in these places of the document.
    func place(_ frames: [TerminalID: CGRect]) {
        for frameView in frameViews {
            if let frame = frames[frameView.id] { frameView.frame = frame }
        }
        contentChanged()
        // The X may still be under the pointer, in another place.
        if let tipOwner { showTip(for: tipOwner, true) }
        updateShowItems()
    }

    /// Where a frame is on the canvas, in view points.
    func shownFrame(of frameView: TerminalFrameView) -> CGRect { convert(frameView.bounds, from: frameView) }

    /// The same, of an area of the document.
    func shown(_ area: CGRect) -> CGRect { shownCamera.toView(area) }

    /// Something came or left under the pointer, which may not move for a while.
    private func contentChanged() {
        layoutSubtreeIfNeeded()
        arrange.refresh()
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

    func show(selection: Set<TerminalID>, canUndo: Bool) {
        arrange.show(selection: selection, canUndo: canUndo)
        contentChanged()
    }

    // MARK: Enlarged terminal

    /// Fills the canvas with this terminal, or brings the canvas back as it was. The frame stays in its layer: a terminal
    /// view that leaves the window ends.
    func show(enlarged id: TerminalID?) {
        let replacement = id.flatMap(frameView)
        guard replacement !== enlarged else { return }
        cancelGestures()
        cancelArranging()
        deactivateTool()
        enlarged?.frame = savedFrame
        enlarged?.isEnlarged = false
        enlarged = replacement
        if let replacement {
            savedFrame = replacement.frame
            replacement.isEnlarged = true
            replacement.surface.screen.wasUsed = false
        }
        changedMode = true
        toolbar.isHidden = replacement != nil
        zoomControls.isHidden = replacement != nil
        exitButton.isHidden = replacement == nil
        hideOtherFrames()
        applyCamera()
        placeEnlarged()
        contentChanged()
        if let tipOwner { showTip(for: tipOwner, true) }
        updateShowItems()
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

    /// Behind the question, the loading screen or the folder panel. The menu still works then, and nothing it does may reach
    /// the canvas.
    var isCovered: Bool { dialog != nil || loading != nil || window?.attachedSheet != nil }

    /// Neither while drawing, moving or resizing, which would slip from under the pointer, nor while covered.
    private var takesGestures: Bool {
        if case .drawing = press { return false }
        return !isArranging && !isCovered
    }

    /// Whether the commands of the canvas work: the tool, the camera, undo and redo.
    var takesCommands: Bool { takesGestures && enlarged == nil }

    func request(_ change: CameraChange) {
        if takesCommands { onCamera?(change) }
    }

    private var scrolling = ScrollGesture()
    private var pinching = ScrollGesture()

    func navigate(_ gesture: PointerGesture) {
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
        let isAway = enlarged == nil && count > 0 && !frameViews.contains { camera.shows($0.frame, in: bounds.size) }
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
        let button = ActionButton(text, style: .canvasPrimary, theme: theme)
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

    // MARK: Notice, loading and dialog

    func show(notice replacement: CanvasNotice?, onAction: @escaping () -> Void = {}) {
        guard notice?.notice != replacement else { return }
        notice?.removeFromSuperview()
        notice = replacement.map { NoticeView($0, theme: theme, onAction: onAction) }
        if let notice {
            if let above = loading ?? dialog {
                overlayLayer.addSubview(notice, positioned: .below, relativeTo: above)
            } else {
                overlayLayer.addSubview(notice)
            }
            notice.place(in: bounds)
        }
        contentChanged()
    }

    func show(loading replacement: LoadingView?) {
        defer { contentChanged() }
        loading?.removeFromSuperview()
        loading = replacement
        guard let replacement else { return }
        cancelArranging()
        deactivateTool()
        replacement.frame = bounds
        replacement.autoresizingMask = [.width, .height]
        if let dialog {
            overlayLayer.addSubview(replacement, positioned: .below, relativeTo: dialog)
        } else {
            overlayLayer.addSubview(replacement)
        }
        if dialog == nil, frameViews.contains(where: \.isFocused) { window?.makeFirstResponder(self) }
    }

    func show(dialog replacement: DialogView?) {
        defer { contentChanged() }
        dialog?.removeFromSuperview()
        dialog = replacement
        guard let replacement else { return takeLostKeyboard() }
        cancelArranging()
        deactivateTool()
        replacement.frame = bounds
        replacement.autoresizingMask = [.width, .height]
        overlayLayer.addSubview(replacement)
        replacement.takeKeyboard()
    }

    // MARK: Tool

    /// What the button that is down is doing.
    private enum Press {
        case none
        /// It belongs to this view. `nil` when there is nothing to click there.
        case forwarded(NSView?)
        case drawing(AreaDrawing)
        /// To move, to resize or to select. `arrange` has the rest.
        case arranging
        /// What is left of a press that ended before the release.
        case cancelled
        /// The same, when `arrange` had it. It still counts as the gesture until the release.
        case arrangingCancelled
    }

    private var press = Press.none
    private var previewFolder = "~"
    private(set) var previewBranch: String?
    /// While active, pressing the canvas draws an area.
    private(set) var isToolActive = false {
        didSet {
            toolbar.terminalButton.isActive = isToolActive
            updateCursor()
            onToolChange?(isToolActive)
        }
    }

    func setPreviewDestination(folder: String, branch: String?) {
        previewFolder = folder
        previewBranch = branch
        preview?.update(folder: folder, branch: branch)
    }

    private func toggleTool() {
        if isToolActive { deactivateTool() } else if takesCommands { isToolActive = true }
    }

    /// The release may never arrive, and what waits for it would be stuck.
    @objc private func appLeftFront() {
        deactivateTool()
        cancelArranging()
        if isArranging { press = .cancelled }
    }

    func deactivateTool() {
        if case .drawing = press { press = .cancelled }
        hidePreview()
        if isToolActive { isToolActive = false }
    }

    /// The window hands events here before anyone else: what is at the top is under the title bar, a drawing may start
    /// over a terminal, and Esc would go to the focused one. Returns true when the event ends here.
    func handleTool(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        switch (event.type, press) {
        case (.leftMouseDown, _):
            cancelArranging()
            press = .none
            guard dialog == nil, loading == nil else { return false }
            if event.clickCount < 2 { changedMode = false }
            if changedMode {
                press = .cancelled
            } else if isControl(point) {
                forward(event, to: view(at: point) as? Clickable)
            } else if isToolActive {
                press = .drawing(AreaDrawing(
                    from: camera.toDocument(point), slack: CanvasMetrics.clickSlack / camera.scale
                ))
                onGesture?()
                onStartDrawing?()
            } else if event.modifierFlags.contains(.shift), let frameView = arrange.selectable(at: point) {
                press = .arranging
                arrange.pressToSelect(frameView, at: point)
                onGesture?()
            } else if let target = arrange.target(at: point) {
                // Before the click: the second one of a double click enlarges the terminal, and that cancels the gesture.
                press = .arranging
                arrange.press(target, at: point)
                onGesture?()
                // In a group, giving one of them the keyboard would end the selection. That waits for the release.
                guard !target.isGroup, let frameView = target.frameView else { break }
                if target.kind == .move { frameView.mouseDown(with: event) } else { frameView.surface.onClick?() }
            } else if canArrange(at: point), point.y >= CanvasMetrics.topInset, view(at: point) === self {
                let isAdding = event.modifierFlags.contains(.shift)
                press = .arranging
                arrange.pressGrid(at: point, adding: isAdding)
                onGesture?()
                // As any click on the empty canvas.
                if !isAdding { mouseDown(with: event) }
            } else if point.y < CanvasMetrics.topInset, let target = view(at: point), target !== self {
                forward(event, to: target)
            } else {
                return false
            }
        case (.leftMouseDragged, .drawing(var drawing)):
            drawing.move(to: camera.toDocument(point), visibleArea: visibleArea)
            press = .drawing(drawing)
            if toolbar.frame.contains(point) {
                hidePreview()
            } else if let area = drawing.area {
                showPreview(area)
            }
        case (.leftMouseUp, .drawing(let drawing)):
            press = .none
            // A click draws nothing, and the tool waits for the next press.
            if toolbar.frame.contains(point) {
                deactivateTool()
            } else if let area = drawing.finalArea(minimum: CanvasElement.terminal.minimumSize, visibleArea: visibleArea) {
                // Before the tool turns off, which forgets the destination of this drawing.
                onDrawArea?(area)
                deactivateTool()
            }
        case (.leftMouseDragged, .arranging):
            pointer = bounds.contains(point) ? point : nil
            arrange.drag(to: point, snapping: !event.modifierFlags.contains(.command))
        case (.leftMouseUp, .arranging):
            press = .none
            arrange.release()
        case (.leftMouseDragged, .forwarded(let target)):
            target?.mouseDragged(with: event)
        case (.leftMouseUp, .forwarded(let target)):
            press = .none
            target?.mouseUp(with: event)
        case (.leftMouseUp, .cancelled), (.leftMouseUp, .arrangingCancelled):
            press = .none
        case (.leftMouseDragged, .cancelled), (.leftMouseDragged, .arrangingCancelled):
            break
        case (.keyDown, _):
            let isForTerminal = window?.firstResponder is TerminalScreenView
            // Holding a key down does not reach a program after the first one did its job on the canvas, even if the
            // terminal got the keyboard meanwhile.
            if event.isARepeat, tookKey { return isForTerminal }
            let ends = takes(event)
            tookKey = ends || !isForTerminal
            return ends
        case (.flagsChanged, _):
            // A program may ask to hear of ⌘ too.
            return isArranging
        default:
            return false
        }
        return true
    }

    /// The first click of a double one enlarged a terminal or brought the canvas back. The second would land on whatever
    /// came under the pointer.
    private var changedMode = false
    /// Whether the last key was not for a terminal.
    private var tookKey = false

    /// A shortcut did its job. The key may still be down when ⌘ is not, and what it repeats is not for a program.
    func shortcutUsed() { tookKey = true }

    private func takes(_ event: NSEvent) -> Bool {
        let isEsc = event.charactersIgnoringModifiers == "\u{1B}"
        if isArranging, dialog == nil {
            if isEsc, case .resize? = cancelArranging() { onCancelResize?() }
            return true
        }
        guard isEsc else { return false }
        if isToolActive {
            deactivateTool()
            return true
        }
        guard let enlarged, dialog == nil, event.modifierFlags.isDisjoint(with: [.shift, .control, .option, .command]) else {
            return false
        }
        // Once the person uses the terminal, the key is of the program, as in every terminal.
        let screen = enlarged.surface.screen
        if enlarged.isFocused, screen.wasUsed || screen.hasMarkedText() { return false }
        onLeaveEnlarged?()
        return true
    }

    /// From the press to the release, also after it was cancelled.
    var isArranging: Bool {
        switch press {
        case .arranging, .arrangingCancelled: true
        case .none, .forwarded, .drawing, .cancelled: false
        }
    }

    /// Returns what was being done to the frames, or `nil` if it was nothing or still a click.
    @discardableResult
    func cancelArranging() -> ArrangeGesture.Kind? {
        guard case .arranging = press else { return nil }
        press = .arrangingCancelled
        return arrange.cancel()
    }

    /// Whether a press here may be for the frame of a terminal.
    func canArrange(at point: CGPoint) -> Bool {
        guard dialog == nil, enlarged == nil, !isToolActive, !isControl(point) else { return false }
        if let window = window as? CanvasWindow, window.zone(at: convert(point, to: nil)) != .canvas { return false }
        guard let found = view(at: point), !(found is Clickable) else { return false }
        return found === self || found.isDescendant(of: framesLayer)
    }

    /// The terminal whose header or footer is here, also when a view inside the frame draws them.
    func frameView(barAt point: CGPoint) -> TerminalFrameView? {
        guard let found = view(at: point) else { return nil }
        return frameViews.first { found.isDescendant(of: $0) && !found.isDescendant(of: $0.surface) }
    }

    private func forward(_ event: NSEvent, to target: NSView?) {
        press = .forwarded(target)
        target?.mouseDown(with: event)
    }

    /// The bars, the button of the canvas and the one of the notice work the same with the tool on. The rest of the notice
    /// is canvas for the tool, and without it a click there does nothing.
    private func isControl(_ point: CGPoint) -> Bool {
        [toolbar, zoomControls, exitButton, showItems, arrange.bar, isToolActive ? nil : notice].contains {
            $0?.isHidden == false && $0?.frame.contains(point) == true
        } || noticeButton(at: point) != nil
    }

    private func showPreview(_ area: CGRect) {
        let preview = preview ?? TerminalPreviewView(theme: theme, folder: previewFolder, branch: previewBranch)
        preview.frame = area
        if preview.superview == nil { previewLayer.addSubview(preview) }
        preview.layoutSubtreeIfNeeded()
        self.preview = preview
    }

    private func hidePreview() {
        preview?.removeFromSuperview()
        preview = nil
    }

    private func noticeButton(at point: CGPoint) -> Clickable? {
        guard dialog == nil, let button = notice?.button, view(at: point) === button else { return nil }
        return button
    }

    // MARK: Pointer

    /// The last place of the pointer in the canvas. `nil` when it left.
    private var pointer: CGPoint?

    override func mouseEntered(with event: NSEvent) { pointerMoved(event) }
    override func mouseExited(with event: NSEvent) {
        pointer = nil
        updateCursor()
    }
    override func cursorUpdate(with event: NSEvent) { pointerMoved(event) }

    func pointerMoved(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        pointer = bounds.contains(point) ? point : nil
        updateCursor()
    }

    /// The canvas decides for everything in it, because only what is on top under the pointer counts.
    private func updateCursor() {
        arrange.pointerMoved(to: pointer)
        guard let cursor = arrange.cursorInUse ?? pointer.flatMap(cursor), NSCursor.current != cursor else { return }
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
        if let cursor = arrange.cursor(at: point) { return cursor }
        switch view(at: point) {
        case is Clickable: return .pointingHand
        case let screen as TerminalScreenView: return screen.textCursor
        default: return .arrow
        }
    }

    /// What this terminal shows instead of its own cursor, when it is not what the pointer reaches.
    func cursorAbove(_ screen: TerminalScreenView) -> NSCursor? {
        if let cursor = arrange.cursorInUse { return cursor }
        guard let pointer else { return nil }
        // The edge that resizes takes a little of the text.
        if !isToolActive, view(at: pointer) === screen { return arrange.cursor(at: pointer) }
        return cursor(at: pointer)
    }

    /// What a click here would reach.
    private func view(at point: CGPoint) -> NSView? {
        let found = hitTest(convert(point, to: superview))
        // The library puts views of its own over the text, such as its cursor.
        return frameViews.map(\.surface.screen).first { found?.isDescendant(of: $0) == true } ?? found
    }

    /// The free strip at the top, which works as the title bar of the window.
    func isTitleBar(_ point: CGPoint) -> Bool {
        let target = view(at: point)
        return point.y < CanvasMetrics.topInset && (target === self || target === loading)
    }

    // MARK: Theme

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let newTheme = Theme(effectiveAppearance)
        guard newTheme != theme else { return }
        theme = newTheme
        needsDisplay = true
        toolbar.apply(newTheme)
        zoomControls.apply(newTheme)
        showItems?.apply(newTheme)
        exitButton.apply(newTheme)
        frameViews.forEach { $0.apply(newTheme) }
        preview?.apply(newTheme)
        arrange.apply(newTheme)
        tip?.apply(newTheme)
        notice?.apply(newTheme)
        loading?.apply(newTheme)
        dialog?.apply(newTheme)
        onThemeChange?(newTheme)
    }

    override func accessibilityChildren() -> [Any]? {
        if let dialog { return [dialog] }
        if let loading { return [loading] }
        return super.accessibilityChildren()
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
        zoomControls.place(in: bounds)
        placeShowItems()
        notice?.place(in: bounds)
        arrange.bar.place(in: bounds)
    }

    override func draw(_ dirtyRect: NSRect) {
        let tokens = Tokens.of(theme)
        drawCanvasGrid(in: dirtyRect, camera: shownCamera, tokens: tokens)

        tokens.previousPlace.ns.setStroke()
        for place in arrange.previousPlaces {
            typealias A = Metrics.Arrange
            let radius = Metrics.TerminalFrame.radius * shownCamera.scale
            let outline = NSBezierPath(roundedRect: shown(place), xRadius: radius, yRadius: radius)
            outline.lineWidth = A.previousPlaceThickness
            outline.setLineDash(A.previousPlaceDash, count: A.previousPlaceDash.count, phase: 0)
            outline.stroke()
        }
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

    /// When the view with the keyboard leaves, AppKit gives it to the window, which does nothing with the keys.
    private func takeLostKeyboard() {
        if let window, window.firstResponder === window { window.makeFirstResponder(self) }
    }

    /// Clicking the empty canvas takes the keyboard away from the terminal.
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onEmptyClick?()
    }

    /// Without a focused terminal, most keys have nowhere to go, and the Mac does not need to beep.
    override func keyDown(with event: NSEvent) {
        if takesCommands, let key = CanvasKey(event) { onKey?(key) }
    }
}

/// What a key does while the canvas has the keyboard.
enum CanvasKey: Equatable {
    /// To the nearest terminal that way.
    case choose(Direction)
    case chooseNext(forward: Bool)
    case enlarge
    case clearSelection

    init?(_ event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else { return nil }
        switch (Int(scalar.value), modifiers) {
        case (NSTabCharacter, []): self = .chooseNext(forward: true)
        case (NSTabCharacter, .shift), (NSBackTabCharacter, .shift): self = .chooseNext(forward: false)
        case (NSCarriageReturnCharacter, []), (NSEnterCharacter, []): self = .enlarge
        // Held down, it may be the one that closed the question, which gave the selection back.
        case (0x1B, []) where !event.isARepeat: self = .clearSelection
        case (_, []):
            guard let direction = Direction(event) else { return nil }
            self = .choose(direction)
        default: return nil
        }
    }
}

extension Direction {
    /// As the arrow keys write it.
    var key: String {
        let code = switch self {
        case .left: NSLeftArrowFunctionKey
        case .right: NSRightArrowFunctionKey
        case .up: NSUpArrowFunctionKey
        case .down: NSDownArrowFunctionKey
        }
        return String(utf16CodeUnits: [unichar(code)], count: 1)
    }

    /// `nil` when it is not an arrow. The modifiers do not matter.
    init?(_ event: NSEvent) {
        guard let found = Self.allCases.first(where: { $0.key == event.charactersIgnoringModifiers }) else { return nil }
        self = found
    }
}

extension Theme {
    init(_ appearance: NSAppearance) {
        self = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
    }
}
