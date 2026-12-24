import CoreGraphics

/// Each element type has a single minimum size. Creating and, later, resizing use this one.
public enum CanvasElement: Sendable {
    case terminal

    public var minimumSize: CGSize {
        switch self {
        case .terminal: CGSize(width: 120, height: 110)
        }
    }
}

/// One press on the canvas that draws an area: from where it started to the pointer, in any direction. It does not know
/// what the area is for.
public struct AreaDrawing: Sendable {
    private let start: CGPoint
    private var end: CGPoint
    /// Exactly the stroke, inside the visible area and below the toolbar. `nil` while it is a click (up to 4 pt).
    public private(set) var area: CGRect?

    public init(from start: CGPoint) {
        self.start = start
        end = start
    }

    public mutating func move(to pointer: CGPoint, visibleArea: CGRect) {
        end = pointer
        if area == nil, !CanvasMetrics.isDrag(from: start, to: pointer) { return }
        let top = max(visibleArea.minY, CanvasMetrics.topInset)
        let x = Self.clamp(from: start.x, to: pointer.x, in: visibleArea.minX...visibleArea.maxX)
        let y = Self.clamp(from: start.y, to: pointer.y, in: top...max(top, visibleArea.maxY))
        area = CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    /// Each axis smaller than the minimum grows to the side of the drag. With no room, it pulls back.
    public func finalArea(minimum: CGSize, visibleArea: CGRect) -> CGRect? {
        guard area != nil else { return nil }
        let top = max(visibleArea.minY, CanvasMetrics.topInset)
        let x = Self.span(from: start.x, to: end.x, minimum: minimum.width, in: visibleArea.minX...visibleArea.maxX)
        let y = Self.span(from: start.y, to: end.y, minimum: minimum.height, in: top...max(top, visibleArea.maxY))
        return CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
    }

    private static func clamp(
        from start: CGFloat, to end: CGFloat, in limits: ClosedRange<CGFloat>
    ) -> (start: CGFloat, length: CGFloat) {
        func inside(_ value: CGFloat) -> CGFloat { min(max(value, limits.lowerBound), limits.upperBound) }
        let from = inside(start), to = inside(end)
        return (min(from, to), abs(to - from))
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
