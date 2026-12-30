import AppKit
import NexoCanvas

/// The window behind everything, with the desk and the rail sunk in it.
@MainActor
enum DeskPainting {
    static func draw(in bounds: CGRect, desk: CGRect, rail: CGRect?, _ theme: Theme, _ context: CGContext) {
        drawWindow(in: bounds, desk: desk, theme, context)
        let well = Surface.of(.well, theme, options: .current)
        well.draw(in: desk, radius: Metrics.Desk.radius(in: bounds.width), context: context)
        guard let rail else { return }
        drawLight(under: rail, radius: rail.width / 2, theme, context)
        well.draw(in: rail, radius: rail.width / 2, context: context)
    }

    /// Without the desk, but with the light on the edge under it.
    static func drawWindow(in bounds: CGRect, desk: CGRect, _ theme: Theme, _ context: CGContext) {
        var window = Surface.of(.window, theme, options: .current)
        // The edge of the window, and its corners, are of macOS.
        window.edge = nil
        window.draw(in: bounds, radius: 0, context: context)
        drawLight(under: desk, radius: Metrics.Desk.radius(in: bounds.width), theme, context)
    }

    private static func drawLight(under well: CGRect, radius: CGFloat, _ theme: Theme, _ context: CGContext) {
        guard let light = Surface.of(.well, theme, options: .current).shadow else { return }
        context.addPath(Surface.path(well.offsetBy(dx: 0, dy: light.y), radius: radius))
        context.setFillColor(light.color.ns.cgColor)
        context.fillPath()
    }
}

/// The window beyond one of the corners of the desk, over what the camera brings there. With the four of them, nothing on the
/// desk needs a mask.
final class DeskCorner: NSView {
    private var theme: Theme
    private(set) var canvas = CGRect.zero
    private var desk = CGRect.zero

    init(theme: Theme) {
        self.theme = theme
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(_ theme: Theme) {
        self.theme = theme
        needsDisplay = true
    }

    func place(at corner: CGRect, of desk: CGRect, in canvas: CGRect) {
        frame = corner
        guard desk != self.desk || canvas != self.canvas else { return }
        self.desk = desk
        self.canvas = canvas
        needsDisplay = true
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.clip(to: bounds)
        context.translateBy(x: -frame.minX, y: -frame.minY)
        context.addRect(frame)
        context.addPath(Surface.path(desk, radius: Metrics.Desk.radius(in: canvas.width)))
        context.clip(using: .evenOdd)
        DeskPainting.drawWindow(in: canvas, desk: desk, theme, context)
    }
}
