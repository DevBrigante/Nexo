import AppKit

/// Drawings from the design study, in a 20×20 box with y pointing down.
enum Icon: String, CaseIterable, Sendable {
    case terminal, folder, file, close, minus, plus, expand, side, down, arrow, bothWays, pause, branch, find, map, check, clock
    case alert, note, dots, tasks, bell
    /// How something ended.
    case done, failed
    /// The X of the frame of a terminal, which is a little wider than the one of the panels.
    case frameClose

    private static let box: CGFloat = 20

    var strokeWidth: CGFloat {
        switch self {
        case .frameClose, .expand: 1.2
        default: 1.5
        }
    }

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
        case .file:
            move(4, 2); line(12, 2); line(16, 6); line(16, 18); line(4, 18)
            drawing.closeSubpath()
            move(12, 2); line(12, 6); line(16, 6)
        case .close:
            move(5, 5); line(15, 15)
            move(15, 5); line(5, 15)
        case .frameClose:
            // From 6.5 to 17.5 in a box of 24.
            let start = 6.5 * Self.box / 24, end = 17.5 * Self.box / 24
            move(start, start); line(end, end)
            move(end, start); line(start, end)
        case .minus:
            move(4, 10); line(16, 10)
        case .plus:
            move(4, 10); line(16, 10)
            move(10, 4); line(10, 16)
        case .expand:
            // Two arrows, from the middle to two corners.
            let near = 5 * Self.box / 24, far = 19 * Self.box / 24, short = 10 * Self.box / 24, long = 14 * Self.box / 24
            let before = 11 * Self.box / 24, after = 13 * Self.box / 24
            move(long, near); line(far, near); line(far, short)
            move(short, far); line(near, far); line(near, long)
            move(far, near); line(after, before)
            move(near, far); line(before, after)
        case .side:
            move(4, 3); line(16, 3); curve(18, 3, 18, 5); line(18, 15); curve(18, 17, 16, 17)
            line(4, 17); curve(2, 17, 2, 15); line(2, 5); curve(2, 3, 4, 3)
            move(8, 3); line(8, 17)
        case .down:
            move(5, 8); line(10, 13); line(15, 8)
        case .arrow:
            move(3, 10); line(17, 10)
            move(11, 4); line(17, 10); line(11, 16)
        case .bothWays:
            move(3, 10); line(17, 10)
            move(12, 5); line(17, 10); line(12, 15)
            move(8, 5); line(3, 10); line(8, 15)
        case .pause:
            move(7, 5); line(7, 15)
            move(13, 5); line(13, 15)
        case .branch:
            move(5, 6); line(5, 14)
            move(5, 13); drawing.addCurve(to: point(15, 6), control1: point(5, 8), control2: point(15, 13), transform: t)
            drawing.addEllipse(in: CGRect(x: 3, y: 2, width: 4, height: 4), transform: t)
            drawing.addEllipse(in: CGRect(x: 13, y: 2, width: 4, height: 4), transform: t)
            drawing.addEllipse(in: CGRect(x: 3, y: 14, width: 4, height: 4), transform: t)
        case .find:
            drawing.addEllipse(in: CGRect(x: 2, y: 2, width: 13, height: 13), transform: t)
            move(13, 13); line(18, 18)
        case .map:
            move(2, 4); line(7, 2); line(13, 4); line(18, 2); line(18, 16); line(13, 18); line(7, 16); line(2, 18)
            drawing.closeSubpath()
            move(7, 2); line(7, 16)
            move(13, 4); line(13, 18)
        case .check:
            move(4, 10); line(8, 14); line(16, 5)
        case .clock:
            drawing.addEllipse(in: CGRect(x: 2, y: 2, width: 16, height: 16), transform: t)
            move(10, 5); line(10, 10); line(13, 12)
        case .alert:
            drawing.addEllipse(in: CGRect(x: 2, y: 2, width: 16, height: 16), transform: t)
            move(10, 6); line(10, 11)
            move(10, 14); line(10, 14.2)
        case .done:
            drawing.addEllipse(in: CGRect(x: 2, y: 2, width: 16, height: 16), transform: t)
            move(6.5, 10.2); line(9, 12.7); line(13.5, 7.5)
        case .failed:
            drawing.addEllipse(in: CGRect(x: 2, y: 2, width: 16, height: 16), transform: t)
            move(7.3, 7.3); line(12.7, 12.7)
            move(12.7, 7.3); line(7.3, 12.7)
        case .note:
            move(3, 2); line(17, 2); line(17, 12); line(11, 18); line(3, 18)
            drawing.closeSubpath()
            move(11, 18); line(11, 12); line(17, 12)
        case .dots:
            for x in [3, 9.5, 16] as [CGFloat] {
                move(x, 10)
                line(x + 1, 10)
            }
        case .tasks:
            move(2, 5); line(4, 7); line(7, 3)
            move(10, 5); line(18, 5)
            move(2, 14); line(4, 16); line(7, 12)
            move(10, 14); line(18, 14)
        case .bell:
            move(3, 15); line(17, 15); curve(15, 13, 15, 9); line(15, 8)
            drawing.addArc(center: point(10, 8), radius: 5, startAngle: 0, endAngle: .pi, clockwise: true, transform: t)
            line(5, 9); curve(5, 13, 3, 15)
            move(8, 17); curve(10, 20, 12, 17)
            move(10, 2); line(10, 1)
        }
        return drawing
    }

    @MainActor
    func draw(in rect: CGRect, color: NSColor) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.setStrokeColor(color.cgColor)
        context.setLineWidth(strokeWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(path(in: rect))
        context.strokePath()
    }
}
