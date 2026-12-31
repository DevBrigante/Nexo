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

    /// Without permission, the other way comes back only if the person checks it again.
    var goesBothWays: Bool { wire.goesBothWays && look != .idle }

    /// For VoiceOver.
    var spokenName: String {
        let ends = goesBothWays ? "Cabo entre \(sourceName) e \(targetName)" : "Cabo de \(sourceName) para \(targetName)"
        return switch look {
        case .active: ends
        case .draft, .idle: ends + ", sem permissão"
        case .paused: ends + ", em pausa"
        }
    }
}

/// A line of the canvas, in document points and behind every frame, with a sign in the middle of it or without one. It draws
/// only when something about it changes.
class WireLineView: Clickable {
    struct Style: Equatable {
        /// Something goes through it, or may as soon as the person says so.
        var isBlue: Bool
        var isDashed: Bool
        var sign: Sign?
    }

    enum Sign {
        case arrow, bothWays, pause

        var icon: DeskIcon {
            switch self {
            case .arrow: .arrow
            case .bothWays: .bothWays
            case .pause: .pause
            }
        }
    }

    var style: Style { didSet { if style != oldValue { needsDisplay = true } } }
    /// Without this, a press goes through it.
    var takesPresses = true
    /// Where it ends there is something of its own color, which covers it.
    var endsUnderNode = false
    /// In the document. `nil` while one of its ends is not there.
    private(set) var path: WirePath?
    /// How far from the line a click still counts, in document points.
    private var reach: CGFloat = 0
    private var tokens: Tokens

    init(label: String, style: Style, theme: Theme) {
        self.style = style
        tokens = .of(theme)
        super.init(label: label)
        isHidden = true
    }

    func apply(_ theme: Theme) {
        tokens = .of(theme)
        needsDisplay = true
    }

    /// `scale` is the one of the camera: from afar, the line takes clicks from farther away in the document.
    func place(_ replacement: WirePath?, scale: CGFloat) {
        typealias W = Metrics.WireLook
        let nearby = max(W.thickness / 2, Metrics.Wire.clickDistance / scale)
        guard path != replacement || reach != nearby else { return }
        path = replacement
        reach = nearby
        isHidden = replacement == nil
        guard let replacement else { return }
        // With room for the circles at the ends and for the ring of the one in the middle.
        let around = max(reach, W.end + W.endRing / 2, W.halo / 2)
        frame = replacement.bounds
            .union(Self.sign(of: replacement).insetBy(dx: -W.markRing, dy: -W.markRing))
            .insetBy(dx: -around, dy: -around)
        needsDisplay = true
    }

    /// Where the direction shows, in the document.
    private static func sign(of path: WirePath) -> CGRect {
        let side = Metrics.WireLook.mark
        return CGRect(x: path.middle.x - side / 2, y: path.middle.y - side / 2, width: side, height: side)
    }

    /// The middle of the circle of an end: just out of the frame the wire leaves, which is over the line.
    private static func dot(at end: CGPoint, toward control: CGPoint) -> CGPoint {
        let x = control.x - end.x, y = control.y - end.y, length = hypot(x, y)
        guard length > 0 else { return end }
        let distance = Metrics.WireLook.end / 2
        return CGPoint(x: end.x + x / length * distance, y: end.y + y / length * distance)
    }

    /// `point` is in the document. Near the ends the edge of the frame has the press, to resize it.
    func takesClick(at point: CGPoint) -> Bool {
        guard let path, takesPresses else { return false }
        if style.sign != nil, hypot(point.x - path.middle.x, point.y - path.middle.y) <= Metrics.WireLook.mark / 2 { return true }
        let isAtEnd = [path.start, path.end].contains { hypot(point.x - $0.x, point.y - $0.y) <= reach }
        return !isAtEnd && path.isNear(point, within: reach)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && takesClick(at: point) ? self : nil }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        typealias W = Metrics.WireLook
        guard let path, let context = NSGraphicsContext.current?.cgContext else { return }
        // From the document to this view.
        func inside(_ point: CGPoint) -> CGPoint { CGPoint(x: point.x - frame.minX, y: point.y - frame.minY) }
        let start = inside(path.start), control = inside(path.control), end = inside(path.end)
        let color = style.isBlue ? tokens.wire : tokens.wirePaused, ground = tokens.canvas.ns.cgColor

        let line = CGMutablePath()
        line.move(to: start)
        line.addQuadCurve(to: end, control: control)
        context.setLineCap(.round)
        // The light along it is a wider line, and not a blur.
        if !DisplayOptions.reducesTransparency {
            context.addPath(line)
            context.setStrokeColor(color.ns(W.haloOpacity).cgColor)
            context.setLineWidth(W.halo)
            context.strokePath()
        }
        context.addPath(line)
        context.setStrokeColor(color.ns.cgColor)
        context.setLineWidth(W.thickness)
        if style.isDashed { context.setLineDash(phase: 0, lengths: W.dash) }
        context.strokePath()
        context.setLineDash(phase: 0, lengths: [])

        context.setFillColor(color.ns.cgColor)
        context.setStrokeColor(ground)
        context.setLineWidth(W.endRing)
        for middle in [Self.dot(at: start, toward: control)] + (endsUnderNode ? [] : [Self.dot(at: end, toward: control)]) {
            let dot = CGRect(x: middle.x - W.end / 2, y: middle.y - W.end / 2, width: W.end, height: W.end)
            context.fillEllipse(in: dot)
            // Half of the ring is over the circle, as in the design.
            context.strokeEllipse(in: dot)
        }

        guard let mark = style.sign else { return }
        let place = Self.sign(of: path), sign = CGRect(origin: inside(place.origin), size: place.size)
        context.fillEllipse(in: sign)
        context.setLineWidth(W.markRing)
        context.strokeEllipse(in: sign.insetBy(dx: -W.markRing / 2, dy: -W.markRing / 2))
        drawIcon(mark, toward: path.heading, in: sign, context: context)
    }

    private func drawIcon(_ mark: Sign, toward heading: WirePort.Side, in sign: CGRect, context: CGContext) {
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
        if mark != .pause { context.rotate(by: turn) }
        let side = Metrics.WireLook.markIcon
        mark.icon.draw(in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side), color: tokens.wireText.ns, context: context)
    }
}

/// A wire between two terminals.
final class WireView: WireLineView {
    private(set) var display: WireDisplay

    init(_ display: WireDisplay, theme: Theme) {
        self.display = display
        super.init(label: display.spokenName, style: WireView.style(of: display), theme: theme)
    }

    func update(_ replacement: WireDisplay) {
        guard replacement != display else { return }
        display = replacement
        setAccessibilityLabel(display.spokenName)
        style = WireView.style(of: display)
    }

    private static func style(of display: WireDisplay) -> Style {
        let sign: Sign = display.look == .paused ? .pause : display.goesBothWays ? .bothWays : .arrow
        return Style(isBlue: display.look.isBlue, isDashed: display.look.isDashed, sign: sign)
    }
}
