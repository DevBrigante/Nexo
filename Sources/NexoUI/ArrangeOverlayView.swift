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
    private var theme: Theme

    init(theme: Theme) {
        self.theme = theme
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        self.theme = theme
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
        let tokens = Tokens.of(theme)
        if let groupBox {
            DeskMarks.drawChosen(groupBox, tokens)
            for handle in ResizeHandle.allCases {
                DeskMarks.drawHandle(at: Self.center(of: handle, in: groupBox), side: Metrics.Selection.handle, tokens, theme)
            }
        }
        if let lasso { DeskMarks.drawLasso(lasso, tokens) }

        tokens.accent.ns.setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = A.guideThickness
        for guide in guides {
            lines.move(to: guide.start)
            lines.line(to: guide.end)
        }
        lines.stroke()

        if let handle { DeskMarks.drawHandle(at: handle, side: A.handle, tokens, theme) }
    }
}

/// What a gesture has to say while it goes on: the size of what is being resized, or how many terminals the lasso takes.
final class TagView: NSView {
    let text: TextLabel
    private var theme: Theme

    init(theme: Theme) {
        self.theme = theme
        text = TextLabel(font: Fonts.gestureTag, color: Tokens.of(theme).primaryButtonText.ns, centered: true)
        super.init(frame: .zero)
        isHidden = true
        addSubview(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        self.theme = theme
        text.color = Tokens.of(theme).primaryButtonText.ns
        needsDisplay = true
    }

    /// Under this area, and always whole inside the window.
    func show(_ content: String, as metrics: Metrics.Tag, below area: CGRect, in window: CGRect) {
        text.text = content
        let width = text.naturalWidth + metrics.sideMargin * 2, height = metrics.height
        let limits = window.insetBy(dx: Metrics.Tag.windowMargin, dy: Metrics.Tag.windowMargin)
        let x = metrics.inset.map { area.maxX - $0 - width } ?? area.midX - width / 2
        let place = CGRect(
            x: max(min(x, limits.maxX - width), limits.minX).rounded(),
            y: max(min(area.maxY + Metrics.Tag.distance, limits.maxY - height), limits.minY).rounded(),
            width: width, height: height
        )
        if frame.size != place.size { needsDisplay = true }
        frame = place
        needsLayout = true
        isHidden = false
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        text.place(x: 0, midY: bounds.midY, width: bounds.width)
    }

    /// Without the light of a button: it is not one.
    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        Surface.of(.primary, theme, options: .current).draw(in: bounds, radius: bounds.height / 2, context: context)
    }
}
