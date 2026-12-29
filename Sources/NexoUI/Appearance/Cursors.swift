import AppKit

/// Cursors of the design that macOS does not have.
@MainActor
enum Cursors {
    /// While the person draws an area. What it points at is exactly its middle.
    static let drawing: NSCursor = {
        let side = Metrics.DrawingCursor.side
        return NSCursor(image: drawingImage(), hotSpot: CGPoint(x: side / 2, y: side / 2))
    }()

    /// One drawing for each kind of screen: macOS would stretch a single one.
    static func drawingImage() -> NSImage {
        let side = Metrics.DrawingCursor.side
        let image = NSImage(size: CGSize(width: side, height: side))
        for scale in [1, 2] {
            guard let pixels = drawingPixels(perPoint: scale) else { continue }
            let representation = NSBitmapImageRep(cgImage: pixels)
            representation.size = image.size
            image.addRepresentation(representation)
        }
        return image
    }

    private static func drawingPixels(perPoint scale: Int) -> CGImage? {
        typealias C = Metrics.DrawingCursor
        let pixels = Int(C.side) * scale
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
            data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        // From here on, the middle is zero.
        context.translateBy(x: C.side / 2, y: C.side / 2)
        context.setLineCap(.round)
        // The same in both themes: the outline is what sets it apart from a dark canvas.
        let tokens = Tokens.of(.light)
        for (color, thickness) in [(tokens.cursorOutline, C.outlineThickness), (tokens.cursorLines, C.thickness)] {
            for (x, y) in [(0, -1), (0, 1), (-1, 0), (1, 0)] as [(CGFloat, CGFloat)] {
                context.move(to: CGPoint(x: x * C.lineStart, y: y * C.lineStart))
                context.addLine(to: CGPoint(x: x * C.lineEnd, y: y * C.lineEnd))
            }
            context.setStrokeColor(color.ns.cgColor)
            context.setLineWidth(thickness)
            context.strokePath()
        }
        context.setFillColor(tokens.cursorMiddle.ns.cgColor)
        context.fillEllipse(in: CGRect(x: -C.middle / 2, y: -C.middle / 2, width: C.middle, height: C.middle))
        return context.makeImage()
    }
}
