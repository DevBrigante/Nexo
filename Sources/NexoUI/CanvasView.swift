import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas: the grid, the frames and whatever sits above them. It only shows and reports. `CanvasController` decides.
///
/// Two fingers and pinch do nothing in this version: the window keeps them.
final class CanvasView: NSView {
    var onDropTerminal: ((CGRect) -> Void)?
    var onThemeChange: ((Theme) -> Void)?
    /// The canvas has a new size. While the person drags the window edge, it comes only at the end.
    var onResize: (() -> Void)?

    let toolbar: ToolbarView
    private(set) var theme: Theme
    private(set) var notice: NoticeView?
    private(set) var dialog: DialogView?
    private(set) var preview: DropPreviewView?
    private(set) var tip: TipView?
    private weak var tipOwner: TerminalFrameView?
    private var draggedIcon: DraggedIconView?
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
        // The gesture depends on the app being in front: without it, the drop may never arrive.
        NotificationCenter.default.addObserver(
            self, selector: #selector(cancelDrag), name: NSApplication.didResignActiveNotification, object: nil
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
            updateHover()
        }
    }

    func frameView(_ id: TerminalID) -> TerminalFrameView? { frameViews.first { $0.id == id } }

    /// Something came on top of the frames or left, and the pointer may be over an X.
    private func updateHover() { frameViews.forEach { $0.closeButton.updateHover() } }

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
        updateHover()
    }

    func show(dialog replacement: DialogView?) {
        defer { updateHover() }
        dialog?.removeFromSuperview()
        dialog = replacement
        guard let replacement else { return }
        cancelDrag()
        replacement.frame = bounds
        replacement.autoresizingMask = [.width, .height]
        overlayLayer.addSubview(replacement)
        replacement.takeKeyboard()
    }

    // MARK: Dragging the icon

    private enum Drag {
        case idle
        /// Pressed on the icon and has not moved far enough yet.
        case armed(CGPoint)
        case dragging
    }

    private var drag = Drag.idle

    /// The window hands events here before anyone else: the toolbar is under the title bar, and Esc would go to the
    /// focused terminal. Returns true when the event belonged to the drag.
    func handleDrag(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        switch (event.type, drag) {
        case (.leftMouseDown, _):
            guard dialog == nil, toolbar.frame.contains(point) else { return false }
            drag = .armed(point)
        case (.leftMouseDragged, .armed(let start)):
            guard hypot(point.x - start.x, point.y - start.y) >= Metrics.Toolbar.dragThreshold else { return true }
            drag = .dragging
            toolbar.inUse = true
            showPreview(point)
        case (.leftMouseDragged, .dragging):
            showPreview(point)
        case (.leftMouseUp, .armed):
            drag = .idle
        case (.leftMouseUp, .dragging):
            let frame = preview?.frame
            cancelDrag()
            if let frame, bounds.contains(point), !toolbar.frame.contains(point) { onDropTerminal?(frame) }
        case (.keyDown, .dragging) where event.charactersIgnoringModifiers == "\u{1B}":
            cancelDrag()
        default:
            return false
        }
        return true
    }

    @objc func cancelDrag() {
        drag = .idle
        toolbar.inUse = false
        preview?.removeFromSuperview()
        draggedIcon?.removeFromSuperview()
        preview = nil
        draggedIcon = nil
    }

    private func showPreview(_ point: CGPoint) {
        let preview = preview ?? DropPreviewView(theme: theme)
        let icon = draggedIcon ?? DraggedIconView(theme: theme)
        preview.frame = CanvasModel.newTerminalFrame(pointer: point, visibleArea: bounds)
        let offset = Metrics.DraggedIcon.offset
        icon.frame.origin = CGPoint(x: point.x + offset.width, y: point.y + offset.height)
        if preview.superview == nil {
            overlayLayer.addSubview(preview, positioned: .below, relativeTo: toolbar)
            overlayLayer.addSubview(icon)
        }
        self.preview = preview
        draggedIcon = icon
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
        draggedIcon?.apply(newTheme)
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
