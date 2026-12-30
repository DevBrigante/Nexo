import AppKit
import NexoCanvas

/// What the canvas draws for one wire. Where it goes is up to the frames.
struct WireDisplay: Equatable {
    let wire: CanvasWire
    /// What is in each of its terminals.
    let sourceName, targetName: String
    let look: Look

    enum Look {
        /// The person has not confirmed it.
        case draft
        case active
        /// Without permission: it is there, and carries nothing.
        case idle
        case paused

        var isBlue: Bool { self == .draft || self == .active }
        var isDashed: Bool { self == .draft || self == .idle }
    }

    /// For VoiceOver.
    var spokenName: String {
        let ends = wire.goesBothWays ? "Cabo entre \(sourceName) e \(targetName)" : "Cabo de \(sourceName) para \(targetName)"
        return switch look {
        case .active: ends
        case .draft, .idle: ends + ", sem permissão"
        case .paused: ends + ", em pausa"
        }
    }
}

/// A wire between two terminals, in document points and behind every frame. It draws only when something about it changes.
final class WireView: Clickable {
    private(set) var display: WireDisplay
    /// In the document. `nil` while one of its terminals is not there.
    private(set) var path: WirePath?
    /// How far from the line a click still counts, in document points.
    private var reach: CGFloat = 0
    private var tokens: Tokens

    init(_ display: WireDisplay, theme: Theme) {
        self.display = display
        tokens = .of(theme)
        super.init(label: display.spokenName)
        isHidden = true
    }

    func update(_ replacement: WireDisplay) {
        guard replacement != display else { return }
        display = replacement
        setAccessibilityLabel(display.spokenName)
        needsDisplay = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    /// `scale` is the one of the camera: from afar, the line takes clicks from farther away in the document.
    func place(_ replacement: WirePath?, scale: CGFloat) {
        let nearby = max(Metrics.Wire.thickness / 2, Metrics.Wire.clickDistance / scale)
        guard path != replacement || reach != nearby else { return }
        path = replacement
        reach = nearby
        isHidden = replacement == nil
        guard let replacement else { return }
        frame = replacement.bounds.union(Self.sign(of: replacement)).insetBy(dx: -reach, dy: -reach)
        needsDisplay = true
    }

    /// Where the direction shows, in the document.
    private static func sign(of path: WirePath) -> CGRect {
        let side = Metrics.Wire.sign
        return CGRect(x: path.middle.x - side / 2, y: path.middle.y - side / 2, width: side, height: side)
    }

    /// `point` is in the document. Near the ends the edge of the frame has the press, to resize it.
    func takesClick(at point: CGPoint) -> Bool {
        guard let path else { return false }
        if hypot(point.x - path.middle.x, point.y - path.middle.y) <= Metrics.Wire.sign / 2 { return true }
        let isAtEnd = [path.start, path.end].contains { hypot(point.x - $0.x, point.y - $0.y) <= reach }
        return !isAtEnd && path.isNear(point, within: reach)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && takesClick(at: point) ? self : nil }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        typealias W = Metrics.Wire
        guard let path else { return }
        // From the document to this view.
        func inside(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - frame.minX, y: point.y - frame.minY) }
        let start = inside(path.start), control = inside(path.control), end = inside(path.end)

        let line = NSBezierPath()
        line.move(to: start)
        // The same curve, for a path that takes two points.
        func toward(_ end: CGPoint) -> CGPoint {
            CGPoint(x: end.x + (control.x - end.x) * 2 / 3, y: end.y + (control.y - end.y) * 2 / 3)
        }
        line.curve(to: end, controlPoint1: toward(start), controlPoint2: toward(end))
        line.lineWidth = W.thickness
        line.lineCapStyle = .round
        if display.look.isDashed { line.setLineDash(W.inactiveDash, count: W.inactiveDash.count, phase: 0) }
        (display.look.isBlue ? tokens.blue : tokens.secondary).ns.setStroke()
        line.stroke()

        let place = Self.sign(of: path), corner = inside(place.origin)
        let sign = CGRect(origin: corner, size: place.size), half = Metrics.border / 2
        let circle = NSBezierPath(ovalIn: sign.insetBy(dx: half, dy: half))
        (display.look.isBlue ? tokens.primaryButtonBackground : tokens.wireSignIdle).ns.setFill()
        circle.fill()
        tokens.wireSignBorder.ns.setStroke()
        circle.lineWidth = Metrics.border
        circle.stroke()
        drawIcon(toward: path.heading, in: sign)
    }

    private func drawIcon(toward heading: WirePort.Side, in sign: CGRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: sign.midX, y: sign.midY)
        // The drawing points to the right.
        let turn: CGFloat = switch heading {
        case .right: 0
        case .bottom: .pi / 2
        case .left: .pi
        case .top: -.pi / 2
        }
        let isPaused = display.look == .paused
        if !isPaused { context.rotate(by: turn) }
        let side = Metrics.Wire.arrow
        let icon: Icon = isPaused ? .pause : display.wire.goesBothWays ? .bothWays : .arrow
        icon.draw(in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side), color: tokens.primaryButtonText.ns)
    }
}
