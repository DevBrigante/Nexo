import CoreGraphics
import Foundation

public enum ResizeHandle: CaseIterable, Sendable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left

    /// The edges it moves: -1 is the left or the top one, 1 is the right or the bottom one, and 0 is none.
    public var edges: (x: Int, y: Int) {
        switch self {
        case .topLeft: (-1, -1)
        case .top: (0, -1)
        case .topRight: (1, -1)
        case .right: (1, 0)
        case .bottomRight: (1, 1)
        case .bottom: (0, 1)
        case .bottomLeft: (-1, 1)
        case .left: (-1, 0)
        }
    }

    /// `nil` when no edge moves.
    public init?(x: Int, y: Int) {
        guard let found = Self.allCases.first(where: { $0.edges == (x, y) }) else { return nil }
        self = found
    }
}

/// One press that moves or resizes one or more elements. It changes nothing by itself: whoever has it shows the result,
/// and only the release takes it to the document. Everything here is in document points.
public struct ArrangeGesture: Sendable {
    public enum Kind: Equatable, Sendable { case move, resize(ResizeHandle) }

    public struct Result: Equatable, Sendable {
        public let frames: [UUID: CGRect]
        public let guides: [AlignmentGuide]
        /// Whether a side that is being resized cannot get smaller.
        public let isAtMinimum: Bool
    }

    public let kind: Kind
    public let original: [UUID: CGRect]
    /// `nil` while it is still a click.
    public private(set) var result: Result?
    private let start: CGPoint
    private let minimums: [UUID: CGSize]
    private let slack, snapDistance: CGFloat

    /// `minimums` has the smallest size of each of them, which is the one of its type. Up to `slack`, a press that moves is
    /// still a click.
    public init(
        _ kind: Kind, frames: [UUID: CGRect], from start: CGPoint, minimums: [UUID: CGSize], slack: CGFloat,
        snapDistance: CGFloat
    ) {
        self.kind = kind
        original = frames
        self.start = start
        self.minimums = minimums
        self.slack = slack
        self.snapDistance = snapDistance
    }

    /// `others` are the frames in view that stay where they are. They come at each step, because one may leave meanwhile.
    public mutating func move(to pointer: CGPoint, others: [CGRect], snapping: Bool) {
        let dx = pointer.x - start.x, dy = pointer.y - start.y
        if result == nil, hypot(dx, dy) <= slack + roundingError { return }
        let elements = Array(original.keys), frames = elements.compactMap { original[$0] }
        let sizes = elements.map { minimums[$0] ?? .zero }
        let handle: ResizeHandle? = if case .resize(let handle) = kind { handle } else { nil }

        func step(_ axis: AlignmentGuide.Axis, by delta: CGFloat, edge: Int?, minimums: [CGFloat]) -> Step {
            let extents = frames.map { Extent.across(axis, $0) }
            let around = snapping ? others.map { Extent.across(axis, $0) } : []
            guard let edge else { return Self.moved(extents, by: delta, others: around, reach: snapDistance) }
            return Self.resized(extents, edge: edge, by: delta, minimums: minimums, others: around, reach: snapDistance)
        }
        let x = step(.vertical, by: dx, edge: handle?.edges.x, minimums: sizes.map(\.width))
        let y = step(.horizontal, by: dy, edge: handle?.edges.y, minimums: sizes.map(\.height))

        let placed = zip(x.extents, y.extents).map { CGRect(x: $0.start, y: $1.start, width: $0.length, height: $1.length) }
        result = Result(
            frames: Dictionary(uniqueKeysWithValues: zip(elements, placed)),
            guides: [
                x.alignedAt.map { Self.guide(.vertical, at: $0, placed, others) },
                y.alignedAt.map { Self.guide(.horizontal, at: $0, placed, others) },
            ].compactMap { $0 },
            isAtMinimum: x.isAtMinimum || y.isAtMinimum
        )
    }

    // MARK: One axis

    private struct Step {
        var extents: [Extent]
        var alignedAt: CGFloat?
        var isAtMinimum = false
    }

    /// The distance between them stays, and the box around them stops at a whole point.
    private static func moved(_ extents: [Extent], by delta: CGFloat, others: [Extent], reach: CGFloat) -> Step {
        let box = Extent.around(extents), limit = CanvasMetrics.positionLimit
        let farthest = extents.map(\.start).max() ?? box.start
        let allowed = -limit...max((limit - (farthest - box.start)).rounded(.down), -limit)
        let wanted = Extent(start: box.start + delta, length: box.length)
        let alignment = Alignment.nearest(of: wanted.marks, to: others, reach: reach) {
            allowed.contains((wanted.start + $0).rounded())
        }
        let start = clamp((wanted.start + (alignment?.offset ?? 0)).rounded(), to: allowed)
        return Step(
            extents: extents.map { Extent(start: start + ($0.start - box.start), length: $0.length) },
            alignedAt: alignment?.position
        )
    }

    /// One edge of the box around them moves, the opposite one stays, and each of them follows in proportion. None gets
    /// smaller than its minimum. One that already is, no smaller than it is.
    private static func resized(
        _ extents: [Extent], edge: Int, by delta: CGFloat, minimums: [CGFloat], others: [Extent], reach: CGFloat
    ) -> Step {
        guard edge != 0 else { return Step(extents: extents) }
        let box = Extent.around(extents), direction = CGFloat(edge), limit = CanvasMetrics.positionLimit
        let fixed = edge > 0 ? box.start : box.end, moving = edge > 0 ? box.end : box.start

        // How long the box may be, from what each of them may be. `lowest` is what keeps their positions in the limits.
        var shortest: CGFloat = 0, lowest: CGFloat = 0, longest = CGFloat.infinity
        for (extent, minimum) in zip(extents, minimums) {
            let ratio = box.length / extent.length, offset = extent.start - fixed
            shortest = max(shortest, min(extent.length, minimum) * ratio)
            longest = min(longest, CanvasMetrics.sizeLimit * ratio)
            guard offset != 0 else { continue }
            let ends = [-limit - fixed, limit - fixed].map { $0 * (box.length / offset) }
            lowest = max(lowest, min(ends[0], ends[1]))
            longest = min(longest, max(ends[0], ends[1]))
        }
        // In whole points, except for the length it already has.
        func whole(_ length: CGFloat, _ rule: FloatingPointRoundingRule, slack: CGFloat) -> CGFloat {
            abs(length - box.length) <= roundingError ? box.length : (length + slack).rounded(rule)
        }
        shortest = whole(shortest, .up, slack: -roundingError)
        lowest = max(whole(lowest, .up, slack: -roundingError), shortest)
        longest = max(whole(longest, .down, slack: roundingError), lowest)

        let wanted = moving + delta
        func length(at edge: CGFloat) -> CGFloat { (edge.rounded() - fixed) * direction }
        let alignment = Alignment.nearest(of: [.init(position: wanted, isEdge: true)], to: others, reach: reach) {
            (lowest - roundingError...longest + roundingError).contains(length(at: wanted + $0))
        }
        let updated = clamp(length(at: wanted + (alignment?.offset ?? 0)), to: lowest...longest)
        var step = Step(extents: extents, alignedAt: alignment?.position, isAtMinimum: updated <= shortest + roundingError)
        guard abs(updated - box.length) > roundingError else { return step }

        func scaled(_ position: CGFloat) -> CGFloat {
            if position == fixed { return fixed }
            if position == moving { return fixed + direction * updated }
            return (fixed + (position - fixed) * (updated / box.length)).rounded()
        }
        step.extents = zip(extents, minimums).map { extent, minimum in
            let start = scaled(extent.start)
            // Two rounded edges may take a point from the length.
            let length = max(scaled(extent.end) - start, min(extent.length, minimum))
            return Extent(start: start, length: min(length, CanvasMetrics.sizeLimit))
        }
        return step
    }

    private static func clamp(_ value: CGFloat, to limits: ClosedRange<CGFloat>) -> CGFloat {
        min(max(value, limits.lowerBound), limits.upperBound)
    }

    // MARK: Guides

    private static func guide(
        _ axis: AlignmentGuide.Axis, at position: CGFloat, _ frames: [CGRect], _ others: [CGRect]
    ) -> AlignmentGuide {
        let met = others.filter { other in
            Extent.across(axis, other).marks.contains { abs($0.position - position) <= roundingError }
        }
        let along = Extent.around((frames + met).map { Extent.across(axis == .vertical ? .horizontal : .vertical, $0) })
        return AlignmentGuide(axis: axis, position: position, span: along.start...along.end)
    }
}
