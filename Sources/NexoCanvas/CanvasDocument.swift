import CoreGraphics
import Foundation
import NexoStorage

/// The place of something on the canvas.
public struct CanvasNode: Codable, Equatable, Sendable {
    /// Only a terminal ends with its shell. What is of another kind stays until the person takes it away.
    public enum Kind: Equatable, Sendable {
        case terminal
        /// By its name in the file. Without a `CanvasElement` for it, this build shows nothing there and keeps its place.
        case other(String)
    }

    /// Of the terminal, or of what else is here.
    public var id: UUID
    public var kind: Kind
    public var frame: CGRect
    /// The one it was opened in, wherever its shell goes. `nil` is the area of the project.
    public var area: UUID?
    /// The one it shows, when what it has is of the person and not of Nexo. Never what is in it.
    public var file: FileReference?
    /// The name the person gave this terminal. `nil` follows what is open in it.
    public var customTitle: String?
    /// Only of this terminal. `nil` is the look of Nexo.
    public var terminalAppearance: TerminalAppearance?

    public init(
        id: UUID, kind: Kind, frame: CGRect, area: UUID? = nil, file: FileReference? = nil, customTitle: String? = nil,
        terminalAppearance: TerminalAppearance? = nil
    ) {
        self.id = id
        self.kind = kind
        self.frame = frame
        self.area = area
        self.file = file
        self.customTitle = kind == .terminal ? customTitle.flatMap(TerminalTitle.clean) : nil
        self.terminalAppearance = kind == .terminal ? terminalAppearance.flatMap { $0.isDefault ? nil : $0 } : nil
    }

    public init(terminal: UUID, frame: CGRect, area: UUID? = nil) {
        self.init(id: terminal, kind: .terminal, frame: frame, area: area)
    }

    public var isTerminal: Bool { kind == .terminal }

    private enum Key: String, CodingKey {
        case terminal, id, kind, area, file, customTitle, terminalAppearance
    }

    /// A terminal has its id under its own name, as in the first version of the file.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        if container.contains(.terminal) {
            id = try container.decode(UUID.self, forKey: .terminal)
            kind = .terminal
        } else {
            id = try container.decode(UUID.self, forKey: .id)
            kind = .other(try container.decode(String.self, forKey: .kind))
        }
        frame = try CGRect(flat: decoder)
        // A bad one does not take the place away.
        area = try? container.decodeIfPresent(UUID.self, forKey: .area)
        // Without it there is nothing to show.
        file = try container.decodeIfPresent(FileReference.self, forKey: .file)
        guard kind == .terminal else { return }
        // Nor do these: a terminal without them only looks like the others.
        customTitle = (try? container.decodeIfPresent(String.self, forKey: .customTitle)).flatMap(TerminalTitle.clean)
        let look = try? container.decodeIfPresent(TerminalAppearance.self, forKey: .terminalAppearance)
        terminalAppearance = look.flatMap { $0.isDefault ? nil : $0 }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch kind {
        case .terminal: try container.encode(id, forKey: .terminal)
        case .other(let name):
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .kind)
        }
        try container.encodeIfPresent(area, forKey: .area)
        try container.encodeIfPresent(file, forKey: .file)
        try container.encodeIfPresent(customTitle, forKey: .customTitle)
        try container.encodeIfPresent(terminalAppearance, forKey: .terminalAppearance)
        try frame.encodeFlat(to: encoder)
    }
}

/// The place of a worktree on the canvas, other than the one of the project, which is always there and is not kept.
public struct CanvasArea: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    /// Where its terminals open. Another area may have the same: the one of a worktree that came to this folder later.
    public var folder: String
    /// The last one Git told. With a detached HEAD, the start of the commit.
    public var branch: String?
    /// Which worktree it is of, wherever Git moves it, also the main one. `nil` while nobody could tell, as in a file from
    /// before.
    public var identity: String?
    /// The branch this worktree started from, used as the default comparison target. `nil` in older layout files or when
    /// created from an existing branch or detached commit.
    public var origin: String?
    /// While it is empty. With terminals, it takes the place of all of them: see `CanvasModel.bounds`.
    public var frame: CGRect

    public init(
        id: UUID = UUID(), folder: String, branch: String?, identity: String? = nil, origin: String? = nil, frame: CGRect
    ) {
        self.id = id
        self.folder = folder
        self.branch = branch
        self.identity = identity
        self.origin = origin
        self.frame = frame
    }

    private enum Name: String, CodingKey {
        case id, folder, branch, identity, origin
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Name.self)
        id = try container.decode(UUID.self, forKey: .id)
        folder = try container.decode(String.self, forKey: .folder)
        branch = try? container.decodeIfPresent(String.self, forKey: .branch)
        identity = try? container.decodeIfPresent(String.self, forKey: .identity)
        origin = try? container.decodeIfPresent(String.self, forKey: .origin)
        frame = try CGRect(flat: decoder)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Name.self)
        try container.encode(id, forKey: .id)
        try container.encode(folder, forKey: .folder)
        try container.encodeIfPresent(branch, forKey: .branch)
        try container.encodeIfPresent(identity, forKey: .identity)
        try container.encodeIfPresent(origin, forKey: .origin)
        try frame.encodeFlat(to: encoder)
    }

    /// No two areas have the same.
    enum Key: Hashable {
        case worktree(String)
        /// Of one that nobody could tell which it is.
        case folder(String)
    }
    var key: Key { identity.map(Key.worktree) ?? .folder(folder) }

    /// Whether the layout file takes it.
    var isValid: Bool {
        folder.hasPrefix("/") && !folder.utf8.contains(0) && folder.utf8.count <= 1024 && CanvasMetrics.accepts(frame)
    }
}

/// Next to the other keys of whoever has the frame.
private extension CGRect {
    enum Key: String, CodingKey {
        case x, y, width, height
    }

    init(flat decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        self.init(
            x: try container.decode(Double.self, forKey: .x),
            y: try container.decode(Double.self, forKey: .y),
            width: try container.decode(Double.self, forKey: .width),
            height: try container.decode(Double.self, forKey: .height)
        )
    }

    func encodeFlat(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(Double(origin.x), forKey: .x)
        try container.encode(Double(origin.y), forKey: .y)
        // `size` and not `width`: `width` hides the sign of a negative width.
        try container.encode(Double(size.width), forKey: .width)
        try container.encode(Double(size.height), forKey: .height)
    }
}

public struct CanvasDocument: Codable, Equatable, Sendable {
    /// 2: the areas, and places that are not of terminals. 3: the wires. 4: the files of the person. 5: the groups. A Nexo from
    /// before them would write the file without them, and leaves alone the one of a newer version.
    public static let currentVersion = StorageFileVersion.layout

    public var version: Int
    public var id: UUID
    /// This is the drawing order: the last one is in front.
    public var nodes: [CanvasNode]
    /// `nil` until the camera moves or the window changes size.
    public var camera: SavedCamera?
    /// The worktrees on the canvas, in the order they came. The area of the project is not here.
    public var areas: [CanvasArea]
    /// Where a drawing on free space goes. `nil` is the area of the project.
    public var activeArea: UUID?
    /// Between terminals that have a place here. What each one lets through is not here: it ends with the service.
    public var wires: [CanvasWire]
    /// The same goes for them. Each terminal is inside one at the most.
    public var groups: [CanvasGroup]

    public init(
        id: UUID, nodes: [CanvasNode] = [], camera: SavedCamera? = nil, areas: [CanvasArea] = [], activeArea: UUID? = nil,
        wires: [CanvasWire] = [], groups: [CanvasGroup] = []
    ) {
        version = Self.currentVersion
        self.id = id
        self.nodes = nodes
        self.camera = camera
        self.areas = areas
        self.activeArea = activeArea
        self.wires = wires
        self.groups = groups
    }
}
