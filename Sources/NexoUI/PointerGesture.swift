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
}

extension PointerGesture {
    /// `nil` for any other event.
    init?(_ event: NSEvent, at point: CGPoint) {
        switch event.type {
        case .scrollWheel:
            // A common wheel counts lines, and the trackpad, points.
            let unit = event.hasPreciseScrollingDeltas ? 1 : Metrics.Terminal.lineHeight
            kind = .scroll(CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit))
        case .magnify:
            kind = .magnify(1 + event.magnification)
        default:
            return nil
        }
        self.point = point
    }
}
