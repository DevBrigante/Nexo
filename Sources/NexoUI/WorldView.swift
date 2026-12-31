import AppKit
import NexoCanvas

/// Views placed in document points, shown through the camera. Only this file knows how the document is scaled.
///
/// The bounds scale the document, while `stage` translates it via its frame origin so panning updates only the GPU layer
/// position and never invalidates descendant subviews. Clicks, cursor and conversions need no math of their own, and each
/// time a view draws, AppKit gives it the pixels it takes on the screen.
final class WorldView: LayerView {
    /// Holds the document-space views so panning moves only its frame origin without touching `WorldView.bounds`.
    let stage = StageView()
    private var camera = Camera()
    private var resting: Task<Void, Never>?

    init() {
        super.init(frame: .zero)
        addSubview(stage)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHidden: Bool {
        didSet { stage.isHidden = isHidden }
    }

    func show(_ camera: Camera) {
        let rescaled = camera.scale != self.camera.scale
        self.camera = camera
        let area = camera.toDocument(frame)
        if bounds.origin != .zero || bounds.size != area.size {
            bounds = CGRect(origin: .zero, size: area.size)
        }
        let offset = CGPoint(x: -area.minX, y: -area.minY)
        if stage.frame.origin != offset {
            stage.setFrameOrigin(offset)
        }
        if rescaled { scaleChanged() }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return stage.hitTest(convert(point, from: superview))
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        // AppKit would stretch the bounds along with the frame.
        show(camera)
    }

    /// Drawing many terminals takes longer than a frame. In a pinch only the first step draws, the next ones stretch what
    /// is there, and everything is drawn again once the scale rests.
    private func scaleChanged() {
        if resting == nil { stage.subviews.forEach(Self.redraw) }
        resting?.cancel()
        resting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            resting = nil
            stage.subviews.forEach(Self.redraw)
        }
    }

    private static func redraw(_ view: NSView) {
        view.needsDisplay = true
        view.subviews.forEach(redraw)
    }
}

/// Unclipped container for document-space views inside a `WorldView`.
///
/// Its subviews live at arbitrary document coordinates (including negative ones), so hit testing converts into local space
/// and delegates directly to subviews without testing `frame.contains(_:)`.
final class StageView: NSView {
    init() {
        // Non-empty bounds keep AppKit's display and snapshot traversals from short-circuiting on an empty container.
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: Metrics.border, height: Metrics.border)))
        clipsToBounds = false
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        for subview in subviews.reversed() {
            if let hit = subview.hitTest(local) { return hit }
        }
        return nil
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
