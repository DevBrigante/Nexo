import AppKit
import NexoCanvas

/// What the camera is asked to do. In view points.
enum CameraChange: Equatable {
    case pan(CGSize)
    case zoom(CGFloat, at: CGPoint)
    /// From the bar and the menu, around the middle of the canvas.
    case zoomIn, zoomOut, actualSize
    case fitAll
}

/// Two fingers, the wheel or a pinch over the canvas, apart from the `NSEvent` it came in.
struct PointerGesture: Equatable {
    enum Kind: Equatable {
        case scroll(CGSize)
        /// How much larger, as a factor.
        case magnify(CGFloat)
    }

    var kind: Kind
    /// In view points.
    var point: CGPoint
    /// Of the fingers, and of the inertia after them. A common wheel has neither.
    var phase: NSEvent.Phase = []
    var momentum: NSEvent.Phase = []
    var time: TimeInterval
}

extension PointerGesture {
    /// `nil` for any other event.
    init?(_ event: NSEvent, at point: CGPoint) {
        switch event.type {
        case .scrollWheel:
            // The trackpad counts points, and a common wheel, lines. A slow step may come as a fraction of one.
            func points(_ delta: CGFloat) -> CGFloat {
                event.hasPreciseScrollingDeltas ? delta : delta.rounded(.awayFromZero) * Metrics.Terminal.lineHeight
            }
            kind = .scroll(CGSize(width: points(event.scrollingDeltaX), height: points(event.scrollingDeltaY)))
            momentum = event.momentumPhase
        case .magnify:
            kind = .magnify(1 + event.magnification)
        default:
            return nil
        }
        phase = event.phase
        time = event.timestamp
        self.point = point
    }
}
