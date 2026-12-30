import AppKit
import NexoCanvas

/// Has the press on the node of a group: a click opens it, and a drag takes it to another place. `CanvasView` hands it the events.
/// Only the view moves during the drag. The document changes at the release, through `onMove`.
@MainActor
final class GroupInteraction {
    var onClick: ((UUID) -> Void)?
    var onMove: ((UUID, CGRect) -> Void)?
    private unowned let canvas: CanvasView
    private var gesture: (group: UUID, move: ArrangeGesture)?

    init(canvas: CanvasView) { self.canvas = canvas }

    func press(_ node: GroupNodeView, at point: CGPoint) {
        let id = node.group.id, scale = canvas.camera.scale
        let move = ArrangeGesture(
            .move, frames: [id: node.frame], from: canvas.camera.toDocument(point), minimums: [:],
            slack: CanvasMetrics.clickSlack / scale, snapDistance: 0
        )
        gesture = (id, move)
    }

    func drag(to point: CGPoint) {
        guard var gesture else { return }
        gesture.move.move(to: canvas.camera.toDocument(point), others: [], snapping: false)
        self.gesture = gesture
        if let result = gesture.move.result { canvas.place(result.frames) }
    }

    /// Whoever listens to `onMove` puts the node where the document says.
    func release() {
        guard let ended = gesture else { return }
        gesture = nil
        if let frame = ended.move.result?.frames[ended.group] { onMove?(ended.group, frame) } else { onClick?(ended.group) }
    }

    /// Puts it back where it was. Returns whether it was moving.
    @discardableResult
    func cancel() -> Bool {
        guard let cancelled = gesture else { return false }
        gesture = nil
        guard cancelled.move.result != nil else { return false }
        canvas.place(cancelled.move.original)
        return true
    }

    /// The one that follows the pointer. A press that is still a click does not count.
    var moving: UUID? { gesture?.move.result == nil ? nil : gesture?.group }

    /// Without a gesture there is none to miss.
    var hasItsNode: Bool { gesture.map { canvas.groupNode($0.group) != nil } ?? true }

    var cursorInUse: NSCursor? { moving == nil ? nil : .closedHand }
}
