import CoreGraphics
import Foundation

public enum Direction: CaseIterable, Sendable {
    case left, right, up, down
}

extension CanvasModel {
    /// What the keyboard goes through: the elements, and the nodes of the groups.
    private var stops: [(id: UUID, frame: CGRect)] {
        shownNodes.map { ($0.id, $0.frame) } + groups.map { ($0.id, $0.frame) }
    }

    /// The nearest one that way, from middle to middle: being off to the side counts twice. `nil` when there is none.
    /// From none, the first one to pick. `viewport` is the size of the canvas, and `start` the one of `CanvasMetrics.desk`.
    public func neighbor(
        of element: UUID?, to direction: Direction, viewport: CGSize, from start: CGFloat? = nil
    ) -> UUID? {
        guard let from = stop(element)?.frame else { return first(in: viewport, from: start) }
        func distance(_ frame: CGRect) -> CGFloat? {
            let dx = frame.midX - from.midX, dy = frame.midY - from.midY
            let (ahead, aside) = switch direction {
            case .left: (-dx, dy)
            case .right: (dx, dy)
            case .up: (-dy, dx)
            case .down: (dy, dx)
            }
            return ahead > 0 ? ahead + 2 * abs(aside) : nil
        }
        return stops.compactMap { stop in distance(stop.frame).map { (stop.id, $0) } }.min { $0.1 < $1.1 }?.0
    }

    /// By reading order: from the top, then from the left, and around. It reaches every element.
    public func next(after element: UUID?, forward: Bool, viewport: CGSize, from start: CGFloat? = nil) -> UUID? {
        guard let current = stop(element) else { return first(in: viewport, from: start) }
        let ordered = stops.sorted {
            // Two in the same place change order when one comes to the front, and one of them would never be reached.
            ($0.frame.minY, $0.frame.minX, $0.id.uuidString) < ($1.frame.minY, $1.frame.minX, $1.id.uuidString)
        }
        guard let i = ordered.firstIndex(where: { $0.id == current.id }) else { return nil }
        return ordered[(i + (forward ? 1 : ordered.count - 1)) % ordered.count].id
    }

    private func stop(_ id: UUID?) -> (id: UUID, frame: CGRect)? { stops.first { $0.id == id } }

    /// The one in front among those in view. With none in view, among all.
    private func first(in viewport: CGSize, from start: CGFloat?) -> UUID? {
        let shown = shownNodes, desk = CanvasMetrics.desk(in: viewport, from: start)
        return (shown.last { camera.shows($0.frame, in: desk) } ?? shown.last)?.id
    }
}
