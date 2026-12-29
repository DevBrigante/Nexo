import CoreGraphics
import Foundation

public enum Direction: CaseIterable, Sendable {
    case left, right, up, down
}

extension CanvasModel {
    /// The nearest one that way, from middle to middle: being off to the side counts twice. `nil` when there is none.
    /// From no terminal, the first one to pick. `viewport` is the size of the canvas.
    public func neighbor(of terminal: UUID?, to direction: Direction, viewport: CGSize) -> UUID? {
        guard let from = node(terminal)?.frame else { return first(in: viewport) }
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
        return terminals.compactMap { node in distance(node.frame).map { (node.id, $0) } }.min { $0.1 < $1.1 }?.0
    }

    /// By reading order: from the top, then from the left, and around. It reaches every terminal.
    public func next(after terminal: UUID?, forward: Bool, viewport: CGSize) -> UUID? {
        guard let current = node(terminal) else { return first(in: viewport) }
        let ordered = terminals.sorted {
            // Two in the same place change order when one comes to the front, and one of them would never be reached.
            ($0.frame.minY, $0.frame.minX, $0.id.uuidString) < ($1.frame.minY, $1.frame.minX, $1.id.uuidString)
        }
        guard let i = ordered.firstIndex(of: current) else { return nil }
        return ordered[(i + (forward ? 1 : ordered.count - 1)) % ordered.count].id
    }

    private var terminals: [CanvasNode] { document.nodes.filter(\.isTerminal) }

    private func node(_ terminal: UUID?) -> CanvasNode? { terminals.first { $0.id == terminal } }

    /// The one in front among those in view. With none in view, among all.
    private func first(in viewport: CGSize) -> UUID? {
        (terminals.last { camera.shows($0.frame, in: viewport) } ?? terminals.last)?.id
    }
}
