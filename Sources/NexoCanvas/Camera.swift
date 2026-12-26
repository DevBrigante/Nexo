import CoreGraphics

/// What part of the document the canvas shows, and how large. "View" is points of the canvas on the screen; "document" is
/// the saved coordinates.
public struct Camera: Equatable, Sendable {
    public static let scaleLimits: ClosedRange<CGFloat> = 0.1...3
    static let originLimits: ClosedRange<CGFloat> = -1_000_000...1_000_000

    /// The document point at the top left corner of the canvas.
    public let origin: CGPoint
    public let scale: CGFloat

    /// Out of the limits, goes to the nearest one.
    public init(origin: CGPoint = .zero, scale: CGFloat = 1) {
        self.origin = CGPoint(
            x: Self.clamp(origin.x, to: Self.originLimits, invalid: 0), y: Self.clamp(origin.y, to: Self.originLimits, invalid: 0)
        )
        self.scale = Self.clamp(scale, to: Self.scaleLimits, invalid: 1)
    }

    private static func clamp(_ value: CGFloat, to limits: ClosedRange<CGFloat>, invalid: CGFloat) -> CGFloat {
        value.isNaN ? invalid : min(max(value, limits.lowerBound), limits.upperBound)
    }

    // MARK: Conversion

    public func toDocument(_ point: CGPoint) -> CGPoint {
        CGPoint(x: origin.x + point.x / scale, y: origin.y + point.y / scale)
    }

    public func toDocument(_ rect: CGRect) -> CGRect {
        CGRect(
            origin: toDocument(rect.origin), size: CGSize(width: rect.width / scale, height: rect.height / scale)
        )
    }

    public func toView(_ rect: CGRect) -> CGRect {
        CGRect(
            x: (rect.minX - origin.x) * scale, y: (rect.minY - origin.y) * scale,
            width: rect.width * scale, height: rect.height * scale
        )
    }

    /// Whether any part of this document area shows in a canvas of this size.
    public func shows(_ rect: CGRect, in viewport: CGSize) -> Bool {
        toDocument(CGRect(origin: .zero, size: viewport)).intersects(rect)
    }

    // MARK: Movement

    /// The content follows the fingers. `delta` is in view points.
    public func panned(by delta: CGSize) -> Camera {
        Camera(origin: CGPoint(x: origin.x - delta.width / scale, y: origin.y - delta.height / scale), scale: scale)
    }

    /// What is under this view point stays there.
    public func zoomed(by factor: CGFloat, at point: CGPoint) -> Camera {
        zoomed(to: scale * factor, at: point)
    }

    public func zoomed(to scale: CGFloat, at point: CGPoint) -> Camera {
        let fixed = toDocument(point), scale = Camera(scale: scale).scale
        // At a limit nothing changes, not even by a rounding error.
        guard scale != self.scale else { return self }
        return Camera(origin: CGPoint(x: fixed.x - point.x / scale, y: fixed.y - point.y / scale), scale: scale)
    }

    /// Shows all the content in the middle of this view area, as large as possible up to its real size.
    public static func fitting(_ content: CGRect, in area: CGRect) -> Camera {
        let fits = min(area.width / content.width, area.height / content.height, 1)
        let scale = Camera(scale: fits).scale
        return Camera(
            origin: CGPoint(x: content.midX - area.midX / scale, y: content.midY - area.midY / scale), scale: scale
        )
    }

    /// The shortest movement that shows this rectangle of the document in this view area. When it does not fit, shows its top
    /// left corner.
    public func revealing(_ rect: CGRect, in area: CGRect) -> Camera {
        func movement(_ start: CGFloat, _ end: CGFloat, in limits: ClosedRange<CGFloat>) -> CGFloat {
            if start < limits.lowerBound || end - start > limits.upperBound - limits.lowerBound { return limits.lowerBound - start }
            return min(limits.upperBound - end, 0)
        }
        let shown = toView(rect)
        return panned(by: CGSize(
            width: movement(shown.minX, shown.maxX, in: area.minX...area.maxX),
            height: movement(shown.minY, shown.maxY, in: area.minY...area.maxY)
        ))
    }

    /// The nearest camera that puts the origin of the document on a whole pixel, so that what is aligned in the document
    /// stays sharp.
    public func aligned(toPixelsPerPoint pixels: CGFloat) -> Camera {
        func align(_ value: CGFloat) -> CGFloat { (value * scale * pixels).rounded() / (scale * pixels) }
        return Camera(origin: CGPoint(x: align(origin.x), y: align(origin.y)), scale: scale)
    }
}

/// The camera in the layout file, with the size the canvas had. That size tells which terminals were in view.
public struct SavedCamera: Codable, Equatable, Sendable {
    public var camera: Camera
    public var viewport: CGSize

    public init(camera: Camera, viewport: CGSize) {
        self.camera = camera
        self.viewport = viewport
    }

    private enum Key: String, CodingKey {
        case x, y, scale, width, height
    }

    /// Unlike `Camera.init`, refuses what is out of the limits: a file like that was not written by Nexo.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        func number(_ key: Key, _ isValid: (CGFloat) -> Bool) throws -> CGFloat {
            let value = CGFloat(try container.decode(Double.self, forKey: key))
            guard isValid(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "out of the limits")
            }
            return value
        }
        camera = Camera(
            origin: CGPoint(
                x: try number(.x, Camera.originLimits.contains), y: try number(.y, Camera.originLimits.contains)
            ),
            scale: try number(.scale, Camera.scaleLimits.contains)
        )
        viewport = CGSize(
            width: try number(.width) { $0 > 0 && $0.isFinite }, height: try number(.height) { $0 > 0 && $0.isFinite }
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(Double(camera.origin.x), forKey: .x)
        try container.encode(Double(camera.origin.y), forKey: .y)
        try container.encode(Double(camera.scale), forKey: .scale)
        try container.encode(Double(viewport.width), forKey: .width)
        try container.encode(Double(viewport.height), forKey: .height)
    }
}
