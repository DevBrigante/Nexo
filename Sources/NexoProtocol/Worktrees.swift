import Foundation

/// One folder of a repository, with a branch of its own.
public struct Worktree: Equatable, Sendable {
    /// What the disk says of the folder, which Git may still have after it is gone.
    public enum Folder: String, Codable, Sendable {
        case ready, missing, volumeMissing, denied, notResponding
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

    public init(
        path: String, branch: String?, commit: String, isMain: Bool = false, isCurrent: Bool = false, folder: Folder = .ready
    ) {
        self.path = path
        self.branch = branch
        self.commit = commit
        self.isMain = isMain
        self.isCurrent = isCurrent
        self.folder = folder
    }

    /// The branch or, without one, the start of the commit: what `TerminalState.branch` says of a terminal in it.
    public var title: String { branch ?? String(commit.prefix(7)) }
}

/// Response to `worktrees`.
public enum WorktreeReport: Equatable, Sendable {
    /// `truncated` when there are more than these.
    case repository([Worktree], truncated: Bool)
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
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(path, forKey: Key("path"))
        try container.encodeIfPresent(branch, forKey: Key("branch"))
        try container.encode(commit, forKey: Key("commit"))
        try container.encode(isMain, forKey: Key("isMain"))
        try container.encode(isCurrent, forKey: Key("isCurrent"))
        try container.encode(folder, forKey: Key("folder"))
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
                truncated: try payload.decode(Bool.self, forKey: Key("truncated"))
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
        case .repository(let worktrees, let truncated):
            var payload = payload("repository")
            try payload.encode(worktrees, forKey: Key("worktrees"))
            try payload.encode(truncated, forKey: Key("truncated"))
        case .noRepository: _ = payload("noRepository")
        case .unreadable: _ = payload("unreadable")
        }
    }
}
