import CoreGraphics
import Foundation

public enum Direction: CaseIterable, Sendable {
    case left, right, up, down
}

extension CanvasModel {
    /// The nearest one that way, from middle to middle: being off to the side counts twice. `nil` when there is none.
    /// From none, the first one to pick. `viewport` is the size of the canvas.
    public func neighbor(of element: UUID?, to direction: Direction, viewport: CGSize) -> UUID? {
        guard let from = node(element)?.frame else { return first(in: viewport) }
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
        return shownNodes.compactMap { node in distance(node.frame).map { (node.id, $0) } }.min { $0.1 < $1.1 }?.0
    }

    /// By reading order: from the top, then from the left, and around. It reaches every element.
    public func next(after element: UUID?, forward: Bool, viewport: CGSize) -> UUID? {
        guard let current = node(element) else { return first(in: viewport) }
        let ordered = shownNodes.sorted {
            // Two in the same place change order when one comes to the front, and one of them would never be reached.
            ($0.frame.minY, $0.frame.minX, $0.id.uuidString) < ($1.frame.minY, $1.frame.minX, $1.id.uuidString)
        }
        guard let i = ordered.firstIndex(of: current) else { return nil }
        return ordered[(i + (forward ? 1 : ordered.count - 1)) % ordered.count].id
    }

    private func node(_ element: UUID?) -> CanvasNode? { shownNodes.first { $0.id == element } }

    /// The one in front among those in view. With none in view, among all.
    private func first(in viewport: CGSize) -> UUID? {
        let shown = shownNodes
        return (shown.last { camera.shows($0.frame, in: viewport) } ?? shown.last)?.id
    }
}
