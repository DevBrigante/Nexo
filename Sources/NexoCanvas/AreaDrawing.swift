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
/// what the area is for. Everything here is in document points.
public struct AreaDrawing: Sendable {
    private let start: CGPoint
    private let slack: CGFloat
    private var end: CGPoint
    /// Exactly the stroke, in whole points and inside the visible area. `nil` until the pointer moves far enough to not be
    /// a click.
    public private(set) var area: CGRect?

    /// Up to `slack`, a press that moves is still a click.
    public init(from start: CGPoint, slack: CGFloat) {
        self.start = start
        self.slack = slack
        end = start
    }

    public mutating func move(to pointer: CGPoint, visibleArea: CGRect) {
        end = pointer
        if area == nil, hypot(pointer.x - start.x, pointer.y - start.y) <= slack { return }
        area = stroke(minimum: .zero, visibleArea: visibleArea)
    }

    /// The same area, unless an axis is smaller than the minimum: that one grows to the side of the drag. With no room, it
    /// pulls back, and starts at the corner of the visible area when not even the minimum fits.
    public func finalArea(minimum: CGSize, visibleArea: CGRect) -> CGRect? {
        area == nil ? nil : stroke(minimum: minimum, visibleArea: visibleArea)
    }

    private func stroke(minimum: CGSize, visibleArea: CGRect) -> CGRect {
        let x = Self.span(from: start.x, to: end.x, minimum: minimum.width, in: visibleArea.minX...visibleArea.maxX)
        let y = Self.span(from: start.y, to: end.y, minimum: minimum.height, in: visibleArea.minY...visibleArea.maxY)
        return CGRect(x: x.start, y: y.start, width: x.length, height: y.length)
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
