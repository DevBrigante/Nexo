import AppKit

/// The card of the menu of what can be created. It goes around the button that opened it, which gives it light.
@MainActor
enum CreateMenuPainting {
    private typealias M = Metrics.CreateMenu

    /// From the corner of the button to the corner of the card, in points of the view.
    static func path(in size: CGSize) -> CGPath {
        let path = CGMutablePath(), left = M.cardX, right = size.width, bottom = size.height
        path.move(to: CGPoint(x: M.around, y: 0))
        path.addArc(tangent1End: CGPoint(x: right, y: 0), tangent2End: CGPoint(x: right, y: bottom), radius: M.radius)
        path.addArc(tangent1End: CGPoint(x: right, y: bottom), tangent2End: CGPoint(x: left, y: bottom), radius: M.radius)
        path.addArc(tangent1End: CGPoint(x: left, y: bottom), tangent2End: CGPoint(x: left, y: M.neckEnd), radius: M.radius)
        path.addLine(to: CGPoint(x: left, y: M.neckEnd))
        path.addCurve(
            to: CGPoint(x: M.around, y: M.around * 2), control1: CGPoint(x: left, y: M.neckEnd - 34),
            control2: CGPoint(x: left - 20, y: M.around * 2)
        )
        path.addArc(
            center: CGPoint(x: M.around, y: M.around), radius: M.around, startAngle: .pi / 2, endAngle: .pi * 3 / 2, clockwise: false
        )
        path.closeSubpath()
        return path
    }

    static func shadow(_ theme: Theme) -> Surface.Shade {
        Surface.Shade(color: AlphaColor(0x000014, theme == .light ? 0.2 : 0.55), y: 20, blur: 40)
    }

    static func draw(in rect: CGRect, _ theme: Theme, _ context: CGContext) {
        let shape = path(in: rect.size), options = DisplayOptions.current
        var card = Surface.of(.menu, theme, options: options)
        let strongEdge = options.increasesContrast ? card.edge?.gradient : nil
        card.edge = nil
        card.inner = []
        context.saveGState()
        defer { context.restoreGState() }
        context.addPath(shape)
        context.clip()
        card.draw(in: rect, radius: 0, context: context)
        if !options.reducesTransparency { drawLight(theme, context) }
        // Half of the line is out of the shape, and does not show.
        context.addPath(shape)
        context.setLineWidth(M.border * 2)
        context.replacePathWithStrokedPath()
        context.clip()
        let edge = Surface(fill: .linear(strongEdge ?? Self.edge(theme)))
        edge.draw(in: rect, radius: 0, context: context)
    }

    private static func edge(_ theme: Theme) -> SurfaceGradient {
        theme == .light
            ? SurfaceGradient(145, [(AlphaColor(0x3781FC, 0.9), 0), (AlphaColor(0x9AA7C8, 0.4), 0.5)])
            : SurfaceGradient(145, [(AlphaColor(0x8FB8FF, 0.9), 0), (AlphaColor(0xFFFFFF, 0.12), 0.5)])
    }

    private static func drawLight(_ theme: Theme, _ context: CGContext) {
        let first = AlphaColor(0x2E63FF, theme == .light ? 0.42 : 0.75), last = AlphaColor(0x2E63FF, 0)
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [first.ns.cgColor, last.ns.cgColor] as CFArray,
            locations: [0, 1]
        ) else { return }
        let middle = CGPoint(x: M.around, y: M.around + 4)
        context.drawRadialGradient(gradient, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: M.light, options: [])
    }
}
