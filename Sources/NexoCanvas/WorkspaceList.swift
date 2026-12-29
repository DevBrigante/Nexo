import Foundation
import NexoStorage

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

    public var name: String { Self.name(of: folder) }

    public static func name(of folder: String) -> String { URL(filePath: folder).lastPathComponent }
}

/// The projects the person opened, the most recent first.
public struct WorkspaceList: Codable, Equatable, Sendable {
    static let currentVersion = StorageFileVersion.workspaces
    static let limit = 1000

    private(set) var version = currentVersion
    public private(set) var workspaces: [Workspace]

    public init(_ workspaces: [Workspace] = []) {
        self.workspaces = workspaces
    }

    /// No other project may be opened.
    public var isFull: Bool { workspaces.count >= Self.limit }

    /// What the file takes. Only a project that came by itself passes the limit: its terminals are alive, and bring it back
    /// the next time. One that is already in the file, which `saved` has, never gives its place.
    public func fitting(besides saved: WorkspaceList?) -> WorkspaceList {
        var fitting = self
        while fitting.workspaces.count > Self.limit {
            let new = fitting.workspaces.lastIndex { saved?.workspace($0.id) == nil }
            fitting.workspaces.remove(at: new ?? fitting.workspaces.count - 1)
        }
        return fitting
    }

    public func workspace(_ id: UUID) -> Workspace? { workspaces.first { $0.id == id } }
    public func workspace(at folder: String) -> Workspace? {
        workspaces.first { Self.withoutExtraSlashes($0.folder) == Self.withoutExtraSlashes(folder) }
    }

    /// See `adopt`.
    private static func withoutExtraSlashes(_ folder: String) -> String { "/" + folder.drop { $0 == "/" } }

    /// The project of this folder, or a new one. It goes to the top.
    @discardableResult
    public mutating func open(folder: String) -> Workspace {
        let workspace = workspace(at: folder) ?? Workspace(id: UUID(), folder: folder)
        if self.workspace(workspace.id) == nil { workspaces.append(workspace) }
        touch(workspace.id)
        return workspace
    }

    /// The same project, now in this folder.
    public mutating func relocate(_ id: UUID, to folder: String) {
        let free = free(folder, for: id)
        edit(id) { $0.folder = free }
    }

    /// What Git said last. A first commit that is known stays, because it is what tells this project from another.
    public mutating func update(_ id: UUID, usesGit: Bool?, branch: String?, firstCommit: String?) {
        edit(id) {
            $0.usesGit = usesGit
            $0.branch = branch
            $0.firstCommit = $0.firstCommit ?? firstCommit
        }
    }

    private mutating func edit(_ id: UUID, _ change: (inout Workspace) -> Void) {
        if let i = workspaces.firstIndex(where: { $0.id == id }) { change(&workspaces[i]) }
    }

    /// Puts it at the top.
    public mutating func touch(_ id: UUID) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        workspaces.insert(workspaces.remove(at: i), at: 0)
    }

    /// Adds, at the end, a project that has terminals or a layout and is not in the list.
    public mutating func adopt(_ id: UUID, folder: String) {
        guard workspace(id) == nil else { return }
        workspaces.append(Workspace(id: id, folder: free(folder, for: id)))
    }

    /// Two projects never have the same folder in the list, and none can be left out: nobody would see its terminals. One
    /// more slash is the same folder for macOS.
    private func free(_ folder: String, for id: UUID) -> String {
        var free = folder
        while workspaces.contains(where: { $0.id != id && $0.folder == free }) { free = "/" + free }
        return free
    }

    /// Projects whose name or path matches `text`, ignoring case and accents.
    public func matching(_ text: String) -> [Workspace] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return workspaces }
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return workspaces.filter { workspace in
            workspace.name.range(of: query, options: options) != nil
                || workspace.folder.range(of: query, options: options) != nil
        }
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
