import CoreGraphics

/// One press on the canvas that draws an area: from where it started to the pointer, in any direction. It does not know
/// what the area is for.
public struct AreaDrawing: Sendable {
    private let start: CGPoint
    private let minimum: CGSize
    /// `nil` until the pointer moves far enough to not be a click.
    public private(set) var area: CGRect?

    public init(from start: CGPoint, minimum: CGSize) {
        self.start = start
        self.minimum = minimum
    }

    /// Smaller than the minimum, the area grows to the side of the drag. It stays whole in the visible area and below the
    /// toolbar.
    public mutating func move(to pointer: CGPoint, visibleArea: CGRect) {
        if area == nil, !CanvasMetrics.isDrag(from: start, to: pointer) { return }
        let top = max(visibleArea.minY, CanvasMetrics.topInset)
        let x = Self.span(from: start.x, to: pointer.x, minimum: minimum.width, in: visibleArea.minX...visibleArea.maxX)
        let y = Self.span(from: start.y, to: pointer.y, minimum: minimum.height, in: top...max(top, visibleArea.maxY))
        area = CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    private static func span(
        from start: CGFloat, to end: CGFloat, minimum: CGFloat, in limits: ClosedRange<CGFloat>
    ) -> (start: CGFloat, length: CGFloat) {
        func inside(_ value: CGFloat) -> CGFloat { min(max(value, limits.lowerBound), limits.upperBound) }
        let from = inside(start), to = inside(end)
        let length = max(abs(to - from), minimum)
        // With no room for the minimum on that side, it moves back.
        let first = min(end < start ? from - length : from, limits.upperBound - length)
        return (max(first, limits.lowerBound), length)
    }
}
