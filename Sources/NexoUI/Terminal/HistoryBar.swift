import AppKit

/// Where in the history the text is. Shows only away from the end, in the margin, and takes no clicks.
final class HistoryBar: NSView {
    var color: NSColor { didSet { needsDisplay = true } }

    init(color: NSColor) {
        self.color = color
        super.init(frame: .zero)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ position: HistoryPosition?, in surface: CGRect) {
        isHidden = position == nil
        guard let position else { return }
        typealias H = Metrics.HistoryBar
        let track = surface.insetBy(dx: 0, dy: Metrics.Terminal.margin)
        let height = min(max(track.height * position.visible, H.minHeight), track.height)
        frame = CGRect(
            x: surface.maxX - H.inset - H.width, y: track.minY + (track.height - height) * position.offset,
            width: H.width, height: height
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        let radius = Metrics.HistoryBar.width / 2
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}
