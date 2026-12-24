import Foundation

/// A project folder, which has one canvas.
public struct Workspace: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var folder: String
    /// Identifies the repository when the folder moves. 40 or 64 hexadecimal digits.
    public var firstCommit: String?
    /// `nil` while nobody knows.
    public var usesGit: Bool?
    /// The last one seen.
    public var branch: String?

    public init(id: UUID, folder: String) {
        self.id = id
        self.folder = folder
    }

    public var name: String { URL(filePath: folder).lastPathComponent }
}

/// The projects the person opened, the most recent first.
public struct WorkspaceList: Codable, Equatable, Sendable {
    static let currentVersion = 1
    static let limit = 1000

    private(set) var version = currentVersion
    public private(set) var workspaces: [Workspace]

    public init(_ workspaces: [Workspace] = []) {
        self.workspaces = workspaces
    }

    public func workspace(_ id: UUID) -> Workspace? { workspaces.first { $0.id == id } }
    public func workspace(at folder: String) -> Workspace? { workspaces.first { $0.folder == folder } }

    /// Puts it at the top.
    public mutating func touch(_ id: UUID) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        workspaces.insert(workspaces.remove(at: i), at: 0)
    }

    /// Adds, at the end, a project that has terminals or a layout and is not in the list.
    public mutating func adopt(_ id: UUID, folder: String) {
        guard workspace(id) == nil else { return }
        // Two projects never have the same folder in the list, and this one cannot be left out: nobody would see its
        // terminals. One more slash is the same folder for macOS.
        var free = folder
        while workspace(at: free) != nil { free = "/" + free }
        workspaces.append(Workspace(id: id, folder: free))
    }

    var isValid: Bool {
        version == Self.currentVersion && workspaces.count <= Self.limit
            && Set(workspaces.map(\.id)).count == workspaces.count
            && Set(workspaces.map(\.folder)).count == workspaces.count
            && workspaces.allSatisfy { workspace in
                workspace.folder.hasPrefix("/") && !workspace.folder.utf8.contains(0)
                    && workspace.firstCommit.map(Self.isCommit) != false
            }
    }

    private static func isCommit(_ text: String) -> Bool {
        [40, 64].contains(text.utf8.count) && text.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
    }
}
