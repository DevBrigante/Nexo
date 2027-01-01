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
    /// The three of `WorkspaceLook`, as the person chose them.
    public private(set) var displayName: String?
    public private(set) var symbol: WorkspaceSymbol?
    public private(set) var accentColor: WorkspaceAccent?

    public init(id: UUID, folder: String) {
        self.id = id
        self.folder = folder
    }

    /// What is wrong in the look, as in a file that someone edited, counts as not chosen. The rest has to be right.
    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        folder = try fields.decode(String.self, forKey: .folder)
        firstCommit = try fields.decodeIfPresent(String.self, forKey: .firstCommit)
        usesGit = try fields.decodeIfPresent(Bool.self, forKey: .usesGit)
        branch = try fields.decodeIfPresent(String.self, forKey: .branch)
        look = WorkspaceLook(
            displayName: try? fields.decodeIfPresent(String.self, forKey: .displayName),
            symbol: try? fields.decodeIfPresent(WorkspaceSymbol.self, forKey: .symbol),
            accentColor: try? fields.decodeIfPresent(WorkspaceAccent.self, forKey: .accentColor)
        )
    }

    public var look: WorkspaceLook {
        get { WorkspaceLook(displayName: displayName, symbol: symbol, accentColor: accentColor) }
        set {
            let name = newValue.displayName.flatMap(WorkspaceLook.cleanName)
            // The name of the folder goes on changing with it.
            displayName = name == folderName ? nil : name
            symbol = newValue.symbol.flatMap { $0.isValid ? $0 : nil }
            accentColor = newValue.accentColor
        }
    }

    /// The one the person gave it or, without one, the one of the folder.
    public var name: String { displayName ?? folderName }
    /// Tells nothing of what the person calls it. To compare folders.
    public var folderName: String { Self.name(of: folder) }

    public static func name(of folder: String) -> String { URL(filePath: folder).lastPathComponent }
}

/// The projects the person opened, the most recent first.
public struct WorkspaceList: Codable, Equatable, Sendable {
    static let currentVersion = StorageFileVersion.workspaces
    static let limit = 1000

    private(set) var version = currentVersion
    public private(set) var workspaces: [Workspace]
    /// The ones the person took away from the list, the last one first. What is on their canvas stays on the disk, and their
    /// folder brings it back, unless another project is there now. `nil` without any, as in the files from before there was
    /// this.
    public private(set) var removed: [Workspace]?

    public init(_ workspaces: [Workspace] = []) {
        self.workspaces = workspaces
    }

    /// As a file has it. A removed one that is wrong, or that is also in the list, is only forgotten.
    init(_ workspaces: [Workspace], removed: [Workspace]) {
        self.workspaces = workspaces
        var ids = Set(workspaces.map(\.id))
        let kept = removed.filter { Self.isValid($0) && ids.insert($0.id).inserted }
        self.removed = kept.isEmpty ? nil : Array(kept.prefix(Self.limit))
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
        workspaces.first { Self.isSameFolder($0.folder, folder) }
    }
    /// The ones that the person took away from the list. One may have come after another in the same folder.
    public func removedWorkspaces(at folder: String) -> [Workspace] {
        (removed ?? []).filter { Self.isSameFolder($0.folder, folder) }
    }

    /// The same folder, even with one more slash in one of them. A link to it is another one here.
    public static func isSameFolder(_ first: String, _ second: String) -> Bool {
        withoutExtraSlashes(first) == withoutExtraSlashes(second)
    }

    /// See `adopt`.
    private static func withoutExtraSlashes(_ folder: String) -> String { "/" + folder.drop { $0 == "/" } }

    /// The project of this folder, or a new one. It goes to the top. One that was taken away only comes back with `bringBack`,
    /// because the folder alone does not tell that it is the same project.
    @discardableResult
    public mutating func open(folder: String) -> Workspace {
        let workspace = workspace(at: folder) ?? Workspace(id: UUID(), folder: folder)
        if self.workspace(workspace.id) == nil { workspaces.append(workspace) }
        touch(workspace.id)
        return workspace
    }

    /// One that was taken away, as it was, now in this folder. It goes to the top.
    public mutating func bringBack(_ id: UUID, in folder: String) {
        adopt(id, folder: folder)
        relocate(id, to: folder)
        touch(id)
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

    public mutating func setLook(_ look: WorkspaceLook, of id: UUID) {
        edit(id) { $0.look = look }
    }

    /// Takes it away from the list, and only from there.
    public mutating func remove(_ id: UUID) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        let gone = workspaces.remove(at: i)
        removed = Array(([gone] + (removed ?? []).filter { $0.id != gone.id }).prefix(Self.limit))
    }

    /// The canvas without a project has its own place, and never one in the list. Before that, this project of the home folder
    /// was in the list by itself: it leaves, and what is on its canvas stays. False when the person has it in another folder,
    /// and then it is a project as any other.
    public mutating func separate(_ id: UUID, from folder: String) -> Bool {
        let entries = (workspaces + (removed ?? [])).filter { $0.id == id }
        guard entries.allSatisfy({ Self.isSameFolder($0.folder, folder) }) else { return false }
        workspaces.removeAll { $0.id == id }
        forgetRemoved { $0.id == id }
        return true
    }

    private mutating func forgetRemoved(where isBack: (Workspace) -> Bool) {
        guard let removed else { return }
        let kept = removed.filter { !isBack($0) }
        self.removed = kept.isEmpty ? nil : kept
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
        let earlier = removed?.first { $0.id == id }
        var workspace = earlier ?? Workspace(id: id, folder: folder)
        workspace.folder = free(earlier?.folder ?? folder, for: id)
        workspaces.append(workspace)
        forgetRemoved { $0.id == id }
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
            && workspaces.allSatisfy(Self.isValid)
    }

    private static func isValid(_ workspace: Workspace) -> Bool {
        workspace.folder.hasPrefix("/") && !workspace.folder.utf8.contains(0) && workspace.firstCommit.map(isCommit) != false
    }

    private static func isCommit(_ text: String) -> Bool {
        [40, 64].contains(text.utf8.count) && text.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
        }
    }
}
