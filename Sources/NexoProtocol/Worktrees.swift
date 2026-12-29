import Foundation

/// One folder of a repository, with a branch of its own.
public struct Worktree: Equatable, Sendable {
    /// What the disk says of the folder, which Git may still have after it is gone.
    public enum Folder: String, Codable, Sendable {
        case ready, missing, volumeMissing, denied, notResponding
    }

    /// How far Nexo went in making it.
    public enum Creation: String, Codable, Sendable {
        /// Also of any that was made somewhere else.
        case done
        case underway
        /// It stopped halfway, and files of the branch are missing in the folder.
        case unfinished
    }

    /// Absolute, as Git has it.
    public var path: String
    /// `nil` with a detached HEAD. It carries no control characters and has a limit.
    public var branch: String?
    public var commit: String
    /// The one the repository was made with.
    public var isMain: Bool
    /// The innermost one that has the folder that was asked about.
    public var isCurrent: Bool
    public var folder: Folder
    /// Which worktree this is, wherever Git moves it: `mainIdentity`, or one that only this linked one has. `nil` when nobody
    /// could tell.
    public var identity: String?
    public var creation: Creation
    /// No linked one has it: theirs always have an `@`.
    public static let mainIdentity = "main"

    public init(
        path: String, branch: String?, commit: String, isMain: Bool = false, isCurrent: Bool = false, folder: Folder = .ready,
        identity: String? = nil, creation: Creation = .done
    ) {
        self.path = path
        self.branch = branch
        self.commit = commit
        self.isMain = isMain
        self.isCurrent = isCurrent
        self.folder = folder
        self.identity = identity
        self.creation = creation
    }

    /// The branch or, without one, the start of the commit: what `TerminalState.branch` says of a terminal in it.
    public var title: String { branch ?? String(commit.prefix(7)) }
}

/// What the folder of an area has to be for a terminal to open there: a worktree of the repository of this project.
public struct WorktreeClaim: Codable, Hashable, Sendable {
    /// The folder of the project.
    public var project: String
    /// `Worktree.identity`, when it is known. Without it, any worktree of the repository will do.
    public var identity: String?

    public init(project: String, identity: String?) {
        self.project = project
        self.identity = identity
    }
}

/// Response to `worktrees`.
public enum WorktreeReport: Equatable, Sendable {
    /// How much of what Git has is in a list. Only from a complete one does it follow that what is not there is gone.
    public enum Extent: String, Codable, Sendable {
        case complete
        /// There are more than these.
        case truncated
        /// Part of it could not be understood, or none of these is the one of the project.
        case partial
    }

    case repository([Worktree], Extent)
    /// The folder is not in a repository.
    case noRepository
    /// Without Git on this Mac, or with one that failed, took too long or said too much. It says nothing about the folder.
    case unreadable
}

extension Worktree: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        path = try container.decode(String.self, forKey: Key("path"))
        branch = try container.decodeIfPresent(String.self, forKey: Key("branch"))
        commit = try container.decode(String.self, forKey: Key("commit"))
        isMain = try container.decode(Bool.self, forKey: Key("isMain"))
        isCurrent = try container.decode(Bool.self, forKey: Key("isCurrent"))
        folder = try container.decode(Folder.self, forKey: Key("folder"))
        identity = try container.decodeIfPresent(String.self, forKey: Key("identity"))
        creation = try container.decodeIfPresent(Creation.self, forKey: Key("creation")) ?? .done
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(path, forKey: Key("path"))
        try container.encodeIfPresent(branch, forKey: Key("branch"))
        try container.encode(commit, forKey: Key("commit"))
        try container.encode(isMain, forKey: Key("isMain"))
        try container.encode(isCurrent, forKey: Key("isCurrent"))
        try container.encode(folder, forKey: Key("folder"))
        try container.encodeIfPresent(identity, forKey: Key("identity"))
        if creation != .done { try container.encode(creation, forKey: Key("creation")) }
    }
}

extension WorktreeReport: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "repository":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("repository"))
            self = .repository(
                try payload.decode([Worktree].self, forKey: Key("worktrees")),
                try payload.decode(Extent.self, forKey: Key("extent"))
            )
        case "noRepository": self = .noRepository
        case "unreadable": self = .unreadable
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        func payload(_ name: String) -> KeyedEncodingContainer<Key> {
            container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }
        switch self {
        case .repository(let worktrees, let extent):
            var payload = payload("repository")
            try payload.encode(worktrees, forKey: Key("worktrees"))
            try payload.encode(extent, forKey: Key("extent"))
        case .noRepository: _ = payload("noRepository")
        case .unreadable: _ = payload("unreadable")
        }
    }
}
