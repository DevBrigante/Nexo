import AppKit
import NexoProtocol
import SwiftUI

extension Surface {
    /// Paints it in a view whose y points down. The corners are never rounder than half of the piece. What it casts around is
    /// not here: `SurfaceView` and `castShadow` do that.
    func draw(in rect: CGRect, radius: CGFloat, context: CGContext) {
        guard rect.width > 0, rect.height > 0 else { return }
        let shape = Self.path(rect, radius: radius)
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(shape)
        context.clip()
        switch fill {
        case .solid(let color):
            context.setFillColor(color.ns.cgColor)
            context.fill(rect)
        case .linear(let gradient): Self.draw(gradient, in: rect, context)
        case .radial(let center, let stops):
            guard let gradient = Self.gradient(stops) else { break }
            let middle = CGPoint(x: rect.minX + rect.width * center.x, y: rect.minY + rect.height * center.y)
            let reach = hypot(max(middle.x - rect.minX, rect.maxX - middle.x), max(middle.y - rect.minY, rect.maxY - middle.y))
            context.drawRadialGradient(
                gradient, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: reach, options: .drawsAfterEndLocation
            )
        }
        if let spot { Self.draw(spot, in: rect, context) }
        for shade in inner { Self.draw(shade, in: rect, radius: radius, context) }
        if let overlay {
            context.setFillColor(overlay.ns.cgColor)
            context.fill(rect)
        }
        guard let edge else { return }
        context.addPath(shape)
        context.addPath(Self.path(rect.insetBy(dx: edge.width, dy: edge.width), radius: radius - edge.width))
        context.clip(using: .evenOdd)
        Self.draw(edge.gradient, in: rect, context)
    }

    /// `radius` is cut where it does not fit, and Core Graphics would stop the app.
    static func path(_ rect: CGRect, radius: CGFloat) -> CGPath {
        guard rect.width > 0, rect.height > 0 else { return CGPath(rect: .zero, transform: nil) }
        let radius = max(0, min(radius, min(rect.width, rect.height) / 2))
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    private static func gradient(_ stops: [SurfaceGradient.Stop]) -> CGGradient? {
        CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map(\.color.ns.cgColor) as CFArray,
            locations: stops.map(\.at)
        )
    }

    private static func draw(_ gradient: SurfaceGradient, in rect: CGRect, _ context: CGContext) {
        let (stops, start, end) = gradient.resolved(in: rect)
        guard let colors = Self.gradient(stops) else { return }
        context.drawLinearGradient(colors, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    private static func draw(_ spot: Spot, in rect: CGRect, _ context: CGContext) {
        guard let gradient = Self.gradient([
            SurfaceGradient.Stop(color: spot.color, at: 0),
            SurfaceGradient.Stop(color: AlphaColor(color: spot.color.color, alpha: 0), at: 1),
        ]) else { return }
        context.saveGState()
        context.translateBy(x: rect.minX + spot.x, y: rect.midY)
        context.scaleBy(x: spot.radius.width, y: spot.radius.height)
        context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: 1, options: [])
        context.restoreGState()
    }

    /// In a few steps, each one closer to the edge. Together they add up to the shade.
    private static func draw(_ shade: Shade, in rect: CGRect, radius: CGFloat, _ context: CGContext) {
        let opening = rect.offsetBy(dx: 0, dy: shade.y), outside = rect.insetBy(dx: -abs(shade.y) - 1, dy: -abs(shade.y) - 1)
        let steps = max(1, Int(shade.blur.rounded(.up)))
        for step in 0..<steps {
            let depth = shade.blur * CGFloat(step) / CGFloat(steps), next = depth + shade.blur / CGFloat(steps)
            let rest = step == steps - 1 ? 0 : shadeShare(at: next, blur: shade.blur)
            let share = shade.blur > 0 ? shadeShare(at: depth, blur: shade.blur) - rest : 1
            context.addPath(CGPath(rect: outside, transform: nil))
            context.addPath(path(opening.insetBy(dx: depth, dy: depth), radius: radius - depth))
            context.setFillColor(shade.color.color.ns(shade.color.alpha * share).cgColor)
            context.fillPath(using: .evenOdd)
        }
    }
}

extension NSView {
    /// The shadow of a surface under what this view draws, for one that already draws itself. Call it when the size or the
    /// theme changes: with the path at hand, macOS does not look for the shape of the view at each frame.
    func castShadow(_ shade: Surface.Shade?, radius: CGFloat) {
        wantsLayer = true
        guard let layer else { return }
        guard let shade, !bounds.isEmpty else { return layer.shadowOpacity = 0 }
        layer.shadowColor = shade.color.color.ns.cgColor
        layer.shadowOpacity = Float(shade.color.alpha)
        layer.shadowRadius = shade.blur / 2
        layer.shadowOffset = shadowOffset(of: shade)
        layer.shadowPath = Surface.path(bounds, radius: radius)
    }

    /// Down on the screen. AppKit gives the layer of a view the same y as the view, and the window reads the offset in it. An
    /// image from `cacheDisplay` does not: there the offset always points up, so it shows this shadow on the wrong side.
    func shadowOffset(of shade: Surface.Shade, scale: CGFloat = 1) -> CGSize {
        CGSize(width: 0, height: (isFlipped ? shade.y : -shade.y) * scale)
    }
}

/// A piece of the window, to put behind what goes on it. It draws once, and again only when it changes, and moving it or what
/// is around it costs no drawing. It takes no clicks and says nothing to VoiceOver.
class SurfaceView: NSView {
    var kind: Surface.Kind { didSet { if kind != oldValue { changed() } } }
    var state = Surface.State.normal { didSet { if state != oldValue { changed() } } }
    var isEnabled = true { didSet { if isEnabled != oldValue { changed() } } }
    /// `nil` for a capsule.
    var radius: CGFloat? { didSet { if radius != oldValue { changed() } } }
    var theme: Theme { didSet { if theme != oldValue { changed() } } }
    /// All around, inside the edge: what it holds is wrong.
    var warningRing: ColorValue? { didSet { if warningRing != oldValue { needsDisplay = true } } }
    private var glow: CALayer?
    private var hoverGlow: CALayer?

    init(_ kind: Surface.Kind, radius: CGFloat? = nil, theme: Theme) {
        self.kind = kind
        self.radius = radius
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        setAccessibilityElement(false)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(optionsChanged), name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var surface: Surface { .of(kind, theme, state: state, options: .current) }
    private var corner: CGFloat { min(radius ?? .greatestFiniteMagnitude, min(bounds.width, bounds.height) / 2) }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    @objc private func optionsChanged() { changed() }

    private func changed() {
        alphaValue = isEnabled ? 1 : Surface.disabledOpacity
        needsDisplay = true
        castAround()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changes = newSize != frame.size
        super.setFrameSize(newSize)
        guard changes else { return }
        needsDisplay = true
        castAround()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { castAround() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if window != nil { castAround() }
    }

    override func layout() {
        super.layout()
        castAround()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        surface.draw(in: bounds, radius: corner, context: context)
        guard let warningRing else { return }
        context.addPath(Surface.path(bounds.insetBy(dx: Metrics.focus / 2, dy: Metrics.focus / 2), radius: corner - Metrics.focus / 2))
        context.setStrokeColor(warningRing.ns.cgColor)
        context.setLineWidth(Metrics.focus)
        context.strokePath()
    }

    private func castAround() {
        let surface = surface
        castShadow(surface.shadow, radius: corner)
        show(surface.glow, on: &glow)
        show(surface.hoverGlow, on: &hoverGlow)
    }

    /// At once and without an animation, so that nothing runs while the pointer rests.
    private func show(_ shade: Surface.Shade?, on glow: inout CALayer?) {
        guard isEnabled, let shade, !bounds.isEmpty else {
            glow?.removeFromSuperlayer()
            glow = nil
            return
        }
        let shown = glow ?? CALayer()
        if shown.superlayer !== layer {
            layer?.addSublayer(shown)
        }
        glow = shown
        Glow.show(shade, on: shown, around: bounds, radius: corner)
    }
}

/// The glow around a piece. The image is one for all the pieces with the same corners and color.
@MainActor
enum Glow {
    private struct Key: Hashable {
        let color: UInt32
        let alpha, blur, radius: CGFloat
    }

    /// Enough for the sharpest screen. The glow has no detail to lose.
    private static let scale: CGFloat = 2
    private static var images: [Key: CGImage] = [:]

    static func image(_ glow: Surface.Shade, radius: CGFloat) -> CGImage? {
        let color = glow.color.color, hex = UInt32(color.r) << 16 | UInt32(color.g) << 8 | UInt32(color.b)
        let key = Key(color: hex, alpha: glow.color.alpha, blur: glow.blur, radius: radius)
        if let image = images[key] { return image }
        let bitmap = GlowBitmap(glow, radius: radius, scale: scale)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: Data(bitmap.pixels) as CFData)
        else { return nil }
        let image = CGImage(
            width: bitmap.side, height: bitmap.side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bitmap.side * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
        images[key] = image
        return image
    }

    static func show(_ glow: Surface.Shade, on layer: CALayer, around rect: CGRect, radius: CGFloat) {
        // To a whole point, so that a piece that changes size a little does not ask for another image.
        let radius = radius.rounded()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = image(glow, radius: radius)
        layer.contentsScale = scale
        let length = GlowBitmap.length(glow, radius: radius), start = (radius + glow.blur) / length
        layer.contentsCenter = CGRect(x: start, y: start, width: 1 / length, height: 1 / length)
        layer.frame = rect.insetBy(dx: -glow.blur, dy: -glow.blur)
        CATransaction.commit()
    }
}

/// The same piece behind something of SwiftUI.
private struct SurfaceBackground: NSViewRepresentable {
    let kind: Surface.Kind
    let radius: CGFloat?
    let state: Surface.State
    let isEnabled: Bool
    let theme: Theme

    func makeNSView(context: Context) -> SurfaceView { SurfaceView(kind, radius: radius, theme: theme) }

    func updateNSView(_ view: SurfaceView, context: Context) {
        view.kind = kind
        view.radius = radius
        view.state = state
        view.isEnabled = isEnabled
        view.theme = theme
    }
}

extension View {
    /// Puts a piece of the design behind this one. Without a radius it is a capsule.
    func surface(
        _ kind: Surface.Kind, radius: CGFloat? = nil, state: Surface.State = .normal, isEnabled: Bool = true, theme: Theme
    ) -> some View {
        background(
            SurfaceBackground(kind: kind, radius: radius, state: state, isEnabled: isEnabled, theme: theme)
                .allowsHitTesting(false).accessibilityHidden(true)
        )
    }
}
