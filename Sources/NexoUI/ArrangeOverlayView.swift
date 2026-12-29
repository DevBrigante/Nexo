import AppKit
import NexoCanvas

/// What moving, resizing and selecting show over the frames: the lines where they align, the point that is held, the box
/// around the group and the lasso. It has the size of the canvas and everything in it is in points of the screen, so that
/// no scale makes it thicker.
final class ArrangeOverlayView: NSView {
    struct Line: Equatable {
        var start, end: CGPoint
    }

    var guides: [Line] = [] { didSet { if guides != oldValue { needsDisplay = true } } }
    /// The middle of the point.
    var handle: CGPoint? { didSet { if handle != oldValue { needsDisplay = true } } }
    /// It has a point at each corner and in the middle of each side.
    var groupBox: CGRect? { didSet { if groupBox != oldValue { needsDisplay = true } } }
    var lasso: CGRect? { didSet { if lasso != oldValue { needsDisplay = true } } }
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static func center(of handle: ResizeHandle, in area: CGRect) -> CGPoint {
        CGPoint(
            x: area.midX + area.width / 2 * CGFloat(handle.edges.x), y: area.midY + area.height / 2 * CGFloat(handle.edges.y)
        )
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        typealias A = Metrics.Arrange
        typealias S = Metrics.Selection
        tokens.blue.ns.setStroke()
        if let groupBox {
            drawArea(groupBox, radius: S.boxRadius, fill: tokens.groupFill, dash: S.boxDash)
            for handle in ResizeHandle.allCases { drawHandle(at: Self.center(of: handle, in: groupBox), side: S.handle) }
        }
        if let lasso { drawArea(lasso, radius: S.lassoRadius, fill: tokens.lassoFill) }

        let lines = NSBezierPath()
        lines.lineWidth = A.guideThickness
        for guide in guides {
            lines.move(to: guide.start)
            lines.line(to: guide.end)
        }
        lines.stroke()

        if let handle { drawHandle(at: handle, side: A.handle) }
    }

    private func drawArea(_ area: CGRect, radius: CGFloat, fill: AlphaColor, dash: [CGFloat] = []) {
        let outline = NSBezierPath(roundedRect: area, xRadius: radius, yRadius: radius)
        fill.ns.setFill()
        outline.fill()
        outline.lineWidth = Metrics.border
        outline.setLineDash(dash, count: dash.count, phase: 0)
        outline.stroke()
    }

    private func drawHandle(at middle: CGPoint, side: CGFloat) {
        typealias A = Metrics.Arrange
        // The line is centered on the path, so half of it goes inside.
        let inner = side - A.handleThickness
        let square = NSBezierPath(
            roundedRect: CGRect(x: middle.x - inner / 2, y: middle.y - inner / 2, width: inner, height: inner),
            xRadius: A.handleRadius, yRadius: A.handleRadius
        )
        square.lineWidth = A.handleThickness
        tokens.toolbarBackground.ns.setFill()
        square.fill()
        square.stroke()
    }
}

/// What a gesture has to say while it goes on: the size of what is being resized, or how many terminals the lasso takes.
final class TagView: NSView {
    let text: TextLabel
    private var metrics = Metrics.Tag.size { didSet { needsDisplay = true } }
    private var tokens: Tokens

    init(font: NSFont, theme: Theme) {
        tokens = .of(theme)
        text = TextLabel(font: font, color: tokens.primaryButtonText.ns, centered: true)
        super.init(frame: .zero)
        isHidden = true
        addSubview(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        text.color = tokens.primaryButtonText.ns
        needsDisplay = true
    }

    /// Under the right corner of this area, and always whole inside the window.
    func show(_ content: String, as metrics: Metrics.Tag, below area: CGRect, in window: CGRect) {
        self.metrics = metrics
        text.text = content
        let width = text.naturalWidth + metrics.sideMargin * 2, height = metrics.height
        let limits = window.insetBy(dx: Metrics.Tag.windowMargin, dy: Metrics.Tag.windowMargin)
        frame = CGRect(
            x: max(min(area.maxX + metrics.overhang, limits.maxX) - width, limits.minX).rounded(),
            y: max(min(area.maxY + metrics.distance, limits.maxY - height), limits.minY).rounded(),
            width: width, height: height
        )
        needsLayout = true
        isHidden = false
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        text.place(x: 0, midY: metrics.textY, width: bounds.width)
    }

    override func draw(_ dirtyRect: NSRect) {
        tokens.primaryButtonBackground.ns.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: metrics.radius, yRadius: metrics.radius).fill()
    }
}
