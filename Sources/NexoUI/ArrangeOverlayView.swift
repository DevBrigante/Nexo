import AppKit

/// What moving and resizing show over the frames: the lines where they align, and the point that is held. It has the size
/// of the canvas and everything in it is in points of the screen, so that no scale makes it thicker.
final class ArrangeOverlayView: NSView {
    struct Line: Equatable {
        var start, end: CGPoint
    }

    var guides: [Line] = [] { didSet { if guides != oldValue { needsDisplay = true } } }
    /// The middle of the point.
    var handle: CGPoint? { didSet { if handle != oldValue { needsDisplay = true } } }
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

    override func draw(_ dirtyRect: NSRect) {
        typealias A = Metrics.Arrange
        tokens.blue.ns.setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = A.guideThickness
        for guide in guides {
            lines.move(to: guide.start)
            lines.line(to: guide.end)
        }
        lines.stroke()

        guard let handle else { return }
        // The line is centered on the path, so half of it goes inside.
        let side = A.handle - A.handleThickness
        let square = NSBezierPath(
            roundedRect: CGRect(x: handle.x - side / 2, y: handle.y - side / 2, width: side, height: side),
            xRadius: A.handleRadius, yRadius: A.handleRadius
        )
        square.lineWidth = A.handleThickness
        tokens.toolbarBackground.ns.setFill()
        square.fill()
        square.stroke()
    }
}

/// The size of what is being resized, in document points.
final class SizeTagView: NSView {
    let text: TextLabel
    private var tokens: Tokens

    init(theme: Theme) {
        tokens = .of(theme)
        text = TextLabel(font: Fonts.sizeTag, color: tokens.primaryButtonText.ns, centered: true)
        super.init(frame: .zero)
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
    func show(_ size: CGSize, isMinimum: Bool, below area: CGRect, in window: CGRect) {
        typealias T = Metrics.SizeTag
        let measure = "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))"
        text.text = isMinimum ? "Mínimo · \(measure)" : measure
        let width = text.naturalWidth + T.sideMargin * 2, limits = window.insetBy(dx: T.windowMargin, dy: T.windowMargin)
        frame = CGRect(
            x: max(min(area.maxX, limits.maxX) - width, limits.minX).rounded(),
            y: max(min(area.maxY + T.distance, limits.maxY - T.height), limits.minY).rounded(),
            width: width, height: T.height
        )
        isHidden = false
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        text.place(x: 0, midY: bounds.midY, width: bounds.width)
    }

    override func draw(_ dirtyRect: NSRect) {
        tokens.primaryButtonBackground.ns.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: Metrics.SizeTag.radius, yRadius: Metrics.SizeTag.radius).fill()
    }
}
