import CoreGraphics

/// One press on the grid that picks terminals: from where it started to the pointer, in any direction. Everything here is
/// in document points.
public struct Lasso: Sendable {
    private let start: CGPoint
    private let slack: CGFloat
    /// `nil` while it is still a click.
    public private(set) var area: CGRect?

    /// Up to `slack`, a press that moves is still a click.
    public init(from start: CGPoint, slack: CGFloat) {
        self.start = start
        self.slack = slack
    }

    public mutating func move(to pointer: CGPoint) {
        if area == nil, hypot(pointer.x - start.x, pointer.y - start.y) <= slack + roundingError { return }
        area = CGRect(
            x: min(start.x, pointer.x), y: min(start.y, pointer.y), width: abs(pointer.x - start.x), height: abs(pointer.y - start.y)
        )
    }

    /// The edge is enough. A straight line, which has no area, also touches.
    public func touches(_ frame: CGRect) -> Bool {
        guard let area else { return false }
        return area.minX <= frame.maxX && frame.minX <= area.maxX && area.minY <= frame.maxY && frame.minY <= area.maxY
    }
}
