import AppKit
import NexoProtocol

/// What shows on the desk around the elements, and while the person draws, moves or chooses them.
@MainActor
enum DeskMarks {
    /// The place of a worktree without terminals. The one in use has a line as thick as the ring of an element.
    static func drawArea(_ area: CGRect, isInUse: Bool, _ tokens: Tokens) {
        typealias A = Metrics.Area
        let thickness = isInUse ? A.activeBorder : A.border
        draw(
            area.insetBy(dx: thickness / 2, dy: thickness / 2), radius: A.radius - thickness / 2, thickness: thickness,
            fill: isInUse ? AlphaColor(0x3781FC, 0.08) : tokens.emptyAreaFill,
            line: isInUse ? tokens.accent : tokens.emptyAreaBorder
        )
    }

    /// Around the chosen elements.
    static func drawChosen(_ area: CGRect, _ tokens: Tokens) {
        typealias S = Metrics.Selection
        draw(
            area, radius: S.boxRadius, thickness: S.boxThickness, fill: AlphaColor(0x3781FC, 0.05), line: tokens.accent,
            dash: S.boxDash
        )
    }

    static func drawLasso(_ area: CGRect, _ tokens: Tokens) {
        draw(area, radius: Metrics.Selection.lassoRadius, thickness: Metrics.border, fill: tokens.lassoFill, line: tokens.accent)
    }

    /// Where an element will be.
    static func drawPlace(_ area: CGRect, _ tokens: Tokens) {
        typealias P = Metrics.TerminalPreview
        let inset = P.thickness / 2
        let place = area.insetBy(dx: min(inset, area.width / 2), dy: min(inset, area.height / 2))
        draw(place, radius: P.radius - inset, thickness: P.thickness, fill: tokens.previewFill, line: tokens.accent, dash: P.dash)
    }

    /// A point that resizes.
    static func drawHandle(at middle: CGPoint, side: CGFloat, _ tokens: Tokens, _ theme: Theme) {
        let thickness = Metrics.Arrange.handleThickness
        // The line is centered on the path, so half of it goes inside.
        let inner = side - thickness
        let circle = NSBezierPath(ovalIn: CGRect(x: middle.x - inner / 2, y: middle.y - inner / 2, width: inner, height: inner))
        circle.lineWidth = thickness
        Surface.solid(.raised, theme).ns.setFill()
        circle.fill()
        tokens.accent.ns.setStroke()
        circle.stroke()
    }

    private static func draw(
        _ area: CGRect, radius: CGFloat, thickness: CGFloat, fill: AlphaColor, line: ColorValue, dash: [CGFloat] = []
    ) {
        let radius = max(0, min(radius, min(area.width, area.height) / 2))
        let outline = NSBezierPath(roundedRect: area, xRadius: radius, yRadius: radius)
        fill.ns.setFill()
        outline.fill()
        outline.lineWidth = thickness
        outline.setLineDash(dash, count: dash.count, phase: 0)
        line.ns.setStroke()
        outline.stroke()
    }
}
