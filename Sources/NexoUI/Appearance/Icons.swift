import AppKit

/// Drawings from the design study, in a 20×20 box with y pointing down.
enum Icon: String, CaseIterable {
    case terminal, folder, close, minus, plus, expand, side, down, arrow

    private static let box: CGFloat = 20
    static let stroke: CGFloat = 1.5

    /// For a context with y pointing down (`isFlipped` views).
    func path(in rect: CGRect) -> CGPath {
        let drawing = CGMutablePath()
        let t = CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / Self.box, y: rect.height / Self.box)

        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        func move(_ x: CGFloat, _ y: CGFloat) { drawing.move(to: point(x, y), transform: t) }
        func line(_ x: CGFloat, _ y: CGFloat) { drawing.addLine(to: point(x, y), transform: t) }
        func curve(_ cx: CGFloat, _ cy: CGFloat, _ x: CGFloat, _ y: CGFloat) {
            drawing.addQuadCurve(to: point(x, y), control: point(cx, cy), transform: t)
        }

        switch self {
        case .terminal:
            move(4, 3); line(16, 3); curve(18, 3, 18, 5); line(18, 15); curve(18, 17, 16, 17)
            line(4, 17); curve(2, 17, 2, 15); line(2, 5); curve(2, 3, 4, 3)
            move(5, 7); line(8, 10); line(5, 13)
            move(10, 13); line(14, 13)
        case .folder:
            move(2, 4); line(8, 4); line(10, 6); line(18, 6); line(18, 17); line(2, 17)
            drawing.closeSubpath()
            move(2, 8); line(18, 8)
        case .close:
            move(5, 5); line(15, 15)
            move(15, 5); line(5, 15)
        case .minus:
            move(4, 10); line(16, 10)
        case .plus:
            move(4, 10); line(16, 10)
            move(10, 4); line(10, 16)
        case .expand:
            move(3, 8); line(3, 3); line(8, 3)
            move(12, 3); line(17, 3); line(17, 8)
            move(3, 12); line(3, 17); line(8, 17)
            move(12, 17); line(17, 17); line(17, 12)
        case .side:
            move(4, 3); line(16, 3); curve(18, 3, 18, 5); line(18, 15); curve(18, 17, 16, 17)
            line(4, 17); curve(2, 17, 2, 15); line(2, 5); curve(2, 3, 4, 3)
            move(8, 3); line(8, 17)
        case .down:
            move(5, 8); line(10, 13); line(15, 8)
        case .arrow:
            move(3, 10); line(17, 10)
            move(11, 4); line(17, 10); line(11, 16)
        }
        return drawing
    }

    @MainActor
    func draw(in rect: CGRect, color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(Self.stroke)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(path(in: rect))
        context.strokePath()
    }
}
