import CoreGraphics

/// One press on the canvas that draws an area: from where it started to the pointer, in any direction. It does not know
/// what the area is for. Everything here is in document points.
public struct AreaDrawing: Sendable {
    private let start: CGPoint
    private let minimum: CGSize
    private let slack: CGFloat
    /// In whole points. `nil` until the pointer moves far enough to not be a click.
    public private(set) var area: CGRect?

    /// Up to `slack`, a press that moves is still a click.
    public init(from start: CGPoint, minimum: CGSize, slack: CGFloat) {
        self.start = start
        self.minimum = minimum
        self.slack = slack
    }

    /// Smaller than the minimum, the area grows to the side of the drag. It stays whole in the visible area, or starts at
    /// its corner when not even the minimum fits.
    public mutating func move(to pointer: CGPoint, visibleArea: CGRect) {
        if area == nil, hypot(pointer.x - start.x, pointer.y - start.y) <= slack { return }
        let x = Self.span(from: start.x, to: pointer.x, minimum: minimum.width, in: visibleArea.minX...visibleArea.maxX)
        let y = Self.span(from: start.y, to: pointer.y, minimum: minimum.height, in: visibleArea.minY...visibleArea.maxY)
        area = CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    private static func span(
        from start: CGFloat, to end: CGFloat, minimum: CGFloat, in limits: ClosedRange<CGFloat>
    ) -> (start: CGFloat, length: CGFloat) {
        func inside(_ value: CGFloat) -> CGFloat { min(max(value, limits.lowerBound), limits.upperBound) }
        let from = inside(start), to = inside(end)
        // The two edges are rounded, and not the length, so that each one stays under its end of the drag.
        let length = max((max(from, to)).rounded() - (min(from, to)).rounded(), minimum)
        // With no room for the minimum on that side, it moves back.
        let first = min(end < start ? from.rounded() - length : from.rounded(), limits.upperBound.rounded() - length)
        return (max(first, limits.lowerBound.rounded()), length)
    }
}
