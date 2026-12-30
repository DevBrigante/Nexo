import AppKit
import NexoCanvas

/// Views placed in document points, shown through the camera. Only this file knows how the document is scaled.
///
/// The bounds do it. Clicks, cursor and conversions need no math of their own, and each time a view draws, AppKit gives it
/// the pixels it takes on the screen. So the text is sharp at any scale, as long as someone asks for the drawing.
final class WorldView: LayerView {
    private var camera = Camera()
    private var resting: Task<Void, Never>?

    func show(_ camera: Camera) {
        let rescaled = camera.scale != self.camera.scale
        self.camera = camera
        let area = camera.toDocument(frame)
        if area.size != bounds.size {
            bounds = area
        } else if area.origin != bounds.origin {
            setBoundsOrigin(area.origin)
        }
        if rescaled { scaleChanged() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // AppKit would stretch the bounds along with the frame.
        show(camera)
    }

    /// Drawing many terminals takes longer than a frame. In a pinch only the first step draws, the next ones stretch what
    /// is there, and everything is drawn again once the scale rests.
    private func scaleChanged() {
        if resting == nil { Self.redraw(self) }
        resting?.cancel()
        resting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            resting = nil
            Self.redraw(self)
        }
    }

    private static func redraw(_ view: NSView) {
        view.needsDisplay = true
        view.subviews.forEach(redraw)
    }
}

/// Groups views without taking clicks on empty areas.
class LayerView: NSView {
    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let found = super.hitTest(point)
        return found === self ? nil : found
    }
}
