import CoreGraphics

/// A line of the document where the edges or the middles of terminals meet.
public struct AlignmentGuide: Equatable, Sendable {
    public enum Axis: Sendable { case vertical, horizontal }

    public let axis: Axis
    /// The x of a vertical line, or the y of a horizontal one.
    public let position: CGFloat
    /// From the first to the last of the frames that meet there.
    public let span: ClosedRange<CGFloat>
}

/// What a camera with a fractional scale may add to a distance in the document.
let roundingError: CGFloat = 1e-6

/// One side of a frame, along x or along y.
struct Extent {
    var start, length: CGFloat

    var end: CGFloat { start + length }

    /// What a line of this axis may meet: a vertical one has a single x.
    static func across(_ axis: AlignmentGuide.Axis, _ frame: CGRect) -> Extent {
        axis == .vertical ? Extent(start: frame.minX, length: frame.width) : Extent(start: frame.minY, length: frame.height)
    }

    static func around(_ all: [Extent]) -> Extent {
        let start = all.map(\.start).min() ?? 0
        return Extent(start: start, length: (all.map(\.end).max() ?? 0) - start)
    }

    struct Mark {
        var position: CGFloat
        var isEdge: Bool
    }

    var marks: [Mark] {
        [Mark(position: start, isEdge: true), Mark(position: end, isEdge: true), Mark(position: start + length / 2, isEdge: false)]
    }
}

struct Alignment {
    /// From the mark that moves to the one it meets.
    let offset: CGFloat
    /// Of the one that is met.
    let position: CGFloat
    private let isEdge: Bool

    /// The nearest one within `reach`. At the same distance, two edges come before a middle.
    static func nearest(
        of moving: [Extent.Mark], to others: [Extent], reach: CGFloat, isAllowed: (_ offset: CGFloat) -> Bool
    ) -> Alignment? {
        var best: Alignment?
        for mark in moving {
            for other in others.flatMap(\.marks) {
                let found = Alignment(
                    offset: other.position - mark.position, position: other.position, isEdge: mark.isEdge && other.isEdge
                )
                guard abs(found.offset) <= reach + roundingError, isAllowed(found.offset) else { continue }
                if best.map(found.isBetter) ?? true { best = found }
            }
        }
        return best
    }

    private func isBetter(than other: Alignment) -> Bool {
        let difference = abs(offset) - abs(other.offset)
        return abs(difference) <= roundingError ? isEdge && !other.isEdge : difference < 0
    }
}
