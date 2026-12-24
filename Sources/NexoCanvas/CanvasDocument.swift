import CoreGraphics
import Foundation

public struct CanvasNode: Codable, Equatable, Sendable {
    public var terminal: UUID
    public var frame: CGRect

    public init(terminal: UUID, frame: CGRect) {
        self.terminal = terminal
        self.frame = frame
    }

    private enum Key: String, CodingKey {
        case terminal, x, y, width, height
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        terminal = try container.decode(UUID.self, forKey: .terminal)
        frame = CGRect(
            x: try container.decode(Double.self, forKey: .x),
            y: try container.decode(Double.self, forKey: .y),
            width: try container.decode(Double.self, forKey: .width),
            height: try container.decode(Double.self, forKey: .height)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(terminal, forKey: .terminal)
        try container.encode(Double(frame.origin.x), forKey: .x)
        try container.encode(Double(frame.origin.y), forKey: .y)
        // `size` and not `width`: `width` hides the sign of a negative width.
        try container.encode(Double(frame.size.width), forKey: .width)
        try container.encode(Double(frame.size.height), forKey: .height)
    }
}

public struct CanvasDocument: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version: Int
    public var id: UUID
    /// This is the drawing order: the last one is in front.
    public var nodes: [CanvasNode]
    /// `nil` until the camera moves or the window changes size.
    public var camera: SavedCamera?

    public init(id: UUID, nodes: [CanvasNode] = [], camera: SavedCamera? = nil) {
        version = Self.currentVersion
        self.id = id
        self.nodes = nodes
        self.camera = camera
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        id = try container.decode(UUID.self, forKey: .id)
        nodes = try container.decode([CanvasNode].self, forKey: .nodes)
        // A bad camera must not take the place of the terminals with it.
        camera = try? container.decodeIfPresent(SavedCamera.self, forKey: .camera)
    }
}
