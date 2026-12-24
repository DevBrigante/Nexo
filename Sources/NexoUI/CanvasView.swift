import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas: the grid, the frames and whatever sits above them. It only shows and reports. `CanvasController` decides.
///
/// The frames and the preview are in document points, and the camera moves them. Everything else stays where it is.
final class CanvasView: NSView {
    /// The person drew this area with the tool. In document points.
    var onDrawArea: ((CGRect) -> Void)?
    var onThemeChange: ((Theme) -> Void)?
    var onCamera: ((CameraChange) -> Void)?
    /// The canvas has a new size. While the person drags the window edge, it comes only at the end.
    var onResize: (() -> Void)?

    let toolbar: ToolbarView
    private(set) lazy var zoomControls = ZoomControls(theme: theme) { [weak self] in self?.request($0) }
    /// Shows while there are terminals and none is in view.
    private(set) var showItems: ActionButton?
    private(set) var camera = Camera()
    private(set) var theme: Theme
    private(set) var notice: NoticeView?
    private(set) var dialog: DialogView?
    private(set) var preview: TerminalPreviewView?
    private(set) var tip: TipView?
    private weak var tipOwner: TerminalFrameView?
    /// Only frames, so that reordering them does not disturb what sits above.
    private let framesLayer = WorldView()
    private let previewLayer = WorldView()
    private let overlayLayer = LayerView()

    init(theme: Theme) {
        self.theme = theme
        toolbar = ToolbarView(theme: theme)
        super.init(frame: CGRect(origin: .zero, size: Metrics.window))
        wantsLayer = true
        for layerView in [framesLayer, previewLayer, overlayLayer] {
            layerView.frame = bounds
            layerView.autoresizingMask = [.width, .height]
            addSubview(layerView)
        }
        overlayLayer.addSubview(toolbar)
        overlayLayer.addSubview(zoomControls)
        zoomControls.show(scale: camera.scale)
        toolbar.terminalButton.onClick = { [weak self] in self?.toggleTool() }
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
        [framesLayer, previewLayer].forEach { $0.show(alignedCamera) }
        needsDisplay = true
    }

    private var alignedCamera: Camera { camera.aligned(toPixelsPerPoint: window?.backingScaleFactor ?? 1) }

    /// Neither while drawing an area, which would slip from under the pointer, nor behind the question.
    var canMoveCamera: Bool {
        if case .drawing = press { return false }
        return dialog == nil
    }

    func request(_ change: CameraChange) {
        if canMoveCamera { onCamera?(change) }
    }

    func navigate(_ gesture: PointerGesture) {
        switch gesture.kind {
        case .scroll(let delta): request(.pan(delta))
        case .magnify(let factor): request(.zoom(factor, at: gesture.point))
        }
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
        let isAway = count > 0 && !frameViews.contains { camera.shows($0.frame, in: bounds.size) }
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

    // MARK: Notice and dialog

    func show(notice replacement: CanvasNotice?, onAction: @escaping () -> Void = {}) {
        guard notice?.notice != replacement else { return }
        notice?.removeFromSuperview()
        notice = replacement.map { NoticeView($0, theme: theme, onAction: onAction) }
        if let notice {
            overlayLayer.addSubview(notice, positioned: .below, relativeTo: dialog)
            notice.place(in: bounds)
        }
        contentChanged()
    }

    func show(dialog replacement: DialogView?) {
        defer { contentChanged() }
        dialog?.removeFromSuperview()
        dialog = replacement
        guard let replacement else { return }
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
        /// What is left of a drawing that ended before the release.
        case cancelled
    }

    private var press = Press.none
    /// While active, pressing the canvas draws an area.
    private(set) var isToolActive = false {
        didSet {
            toolbar.terminalButton.isActive = isToolActive
            updateCursor()
        }
    }

    private func toggleTool() {
        if isToolActive { deactivateTool() } else if dialog == nil { isToolActive = true }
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
            if isControl(point) {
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
        case (.keyDown, _) where isToolActive && event.charactersIgnoringModifiers == "\u{1B}":
            deactivateTool()
        default:
            return false
        }
        return true
    }

    private func forward(_ event: NSEvent, to target: NSView?) {
        press = .forwarded(target)
        target?.mouseDown(with: event)
    }

    /// The bars and the button of the canvas work the same with the tool on.
    private func isControl(_ point: CGPoint) -> Bool {
        [toolbar, zoomControls, showItems].contains { $0?.frame.contains(point) == true }
    }

    private func showPreview(_ area: CGRect) {
        let preview = preview ?? TerminalPreviewView(theme: theme)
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
        switch view(at: point) {
        case is Clickable: return .pointingHand
        case let screen as TerminalScreenView: return screen.textCursor
        default: return .arrow
        }
    }

    /// What this terminal shows instead of its own cursor, when it is not what the pointer reaches.
    func cursorAbove(_ screen: TerminalScreenView) -> NSCursor? {
        guard let pointer, isToolActive || view(at: pointer) !== screen else { return nil }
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
        zoomControls.apply(newTheme)
        showItems?.apply(newTheme)
        frameViews.forEach { $0.apply(newTheme) }
        preview?.apply(newTheme)
        tip?.apply(newTheme)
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
    }

    override func draw(_ dirtyRect: NSRect) {
        let tokens = Tokens.of(theme)
        tokens.canvas.ns.setFill()
        dirtyRect.fill()

        tokens.gridLines.ns.setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = Metrics.gridThickness
        for x in Self.gridLines(from: alignedCamera.origin.x, scale: camera.scale, length: bounds.width) {
            lines.move(to: CGPoint(x: x, y: 0))
            lines.line(to: CGPoint(x: x, y: bounds.height))
        }
        for y in Self.gridLines(from: alignedCamera.origin.y, scale: camera.scale, length: bounds.height) {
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
