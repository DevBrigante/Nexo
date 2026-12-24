import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas: the grid, the frames and whatever sits above them. It only shows and reports. `CanvasController` decides.
///
/// Two fingers and pinch do nothing in this version: the window keeps them.
final class CanvasView: NSView {
    /// The person drew this area with the tool.
    var onDrawArea: ((CGRect) -> Void)?
    var onToolChange: ((Bool) -> Void)?
    var onStartDrawing: (() -> Void)?
    var onThemeChange: ((Theme) -> Void)?
    /// The canvas has a new size. While the person drags the window edge, it comes only at the end.
    var onResize: (() -> Void)?

    let toolbar: ToolbarView
    private(set) var theme: Theme
    private(set) var notice: NoticeView?
    private(set) var dialog: DialogView?
    private(set) var preview: TerminalPreviewView?
    private(set) var tip: TipView?
    private weak var tipOwner: TerminalFrameView?
    /// Only frames, so that reordering them does not disturb what sits above.
    private let framesLayer = LayerView()
    private let overlayLayer = LayerView()

    init(theme: Theme) {
        self.theme = theme
        toolbar = ToolbarView(theme: theme)
        super.init(frame: CGRect(origin: .zero, size: Metrics.window))
        wantsLayer = true
        for layerView in [framesLayer, overlayLayer] {
            layerView.frame = bounds
            layerView.autoresizingMask = [.width, .height]
            addSubview(layerView)
        }
        overlayLayer.addSubview(toolbar)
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
        /// With what it clicks there, if anything.
        case toolbar(Clickable?)
        case drawing(AreaDrawing)
        /// What is left of a drawing that ended before the release.
        case cancelled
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
        if isToolActive { deactivateTool() } else if dialog == nil { isToolActive = true }
    }

    @objc func deactivateTool() {
        if case .drawing = press { press = .cancelled }
        hidePreview()
        if isToolActive { isToolActive = false }
    }

    /// The window hands events here before anyone else: the toolbar is under the title bar, a drawing may start over a
    /// terminal, and Esc would go to the focused one. Returns true when the event ends here.
    func handleTool(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        switch (event.type, press) {
        case (.leftMouseDown, _):
            press = .none
            guard dialog == nil else { return false }
            if toolbar.frame.contains(point) {
                press = .toolbar(view(at: point) as? Clickable)
            } else if noticeButton(at: point) != nil {
                return false
            } else if isToolActive {
                press = .drawing(AreaDrawing(from: point))
                onStartDrawing?()
            } else {
                return false
            }
        case (.leftMouseDragged, .drawing(var drawing)):
            drawing.move(to: point, visibleArea: bounds)
            press = .drawing(drawing)
            if toolbar.frame.contains(point) {
                hidePreview()
            } else if let area = drawing.area {
                showPreview(area)
            }
        case (.leftMouseUp, .drawing(let drawing)):
            press = .none
            if toolbar.frame.contains(point) {
                deactivateTool()
            } else if let area = drawing.finalArea(minimum: CanvasElement.terminal.minimumSize, visibleArea: bounds) {
                onDrawArea?(area)
                deactivateTool()
            }
        case (.leftMouseUp, .toolbar(let button)):
            press = .none
            button?.mouseUp(with: event)
        case (.leftMouseUp, .cancelled):
            press = .none
        case (.leftMouseDragged, .toolbar), (.leftMouseDragged, .cancelled):
            break
        case (.keyDown, _) where isToolActive && event.charactersIgnoringModifiers == "\u{1B}":
            deactivateTool()
        default:
            return false
        }
        return true
    }

    private func showPreview(_ area: CGRect) {
        let preview = preview ?? TerminalPreviewView(theme: theme, folder: previewFolder, branch: previewBranch)
        preview.frame = area
        if preview.superview == nil { overlayLayer.addSubview(preview, positioned: .below, relativeTo: toolbar) }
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
        if isToolActive, !toolbar.frame.contains(point) {
            return noticeButton(at: point) != nil ? .pointingHand : .crosshair
        }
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
        super.setFrameSize(newSize)
        if !inLiveResize { onResize?() }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onResize?()
    }

    override func layout() {
        super.layout()
        typealias B = Metrics.Toolbar
        toolbar.frame = CGRect(x: (bounds.width - B.size.width) / 2, y: B.y, width: B.size.width, height: B.size.height)
        notice?.place(in: bounds)
    }

    override func draw(_ dirtyRect: NSRect) {
        let tokens = Tokens.of(theme)
        tokens.canvas.ns.setFill()
        dirtyRect.fill()

        tokens.gridLines.ns.setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = Metrics.gridThickness
        for x in stride(from: 0, through: bounds.width, by: Metrics.gridStep) {
            lines.move(to: CGPoint(x: x, y: 0))
            lines.line(to: CGPoint(x: x, y: bounds.height))
        }
        for y in stride(from: 0, through: bounds.height, by: Metrics.gridStep) {
            lines.move(to: CGPoint(x: 0, y: y))
            lines.line(to: CGPoint(x: bounds.width, y: y))
        }
        lines.stroke()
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

/// Groups views without taking clicks on empty areas.
private final class LayerView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let found = super.hitTest(point)
        return found === self ? nil : found
    }
}
