import Foundation

/// A branch of a repository, by the name that Git has for it.
public struct Branch: Codable, Equatable, Sendable {
    public var name: String
    /// A worktree has it, and no other can have it at the same time.
    public var isInUse: Bool
    /// The folder of that one. `nil` also when the repository tells one that cannot be used.
    public var worktree: String?

    public init(name: String, isInUse: Bool = false, worktree: String? = nil) {
        self.name = name
        self.isInUse = isInUse
        self.worktree = worktree
    }
}

/// Response to `branches`.
public enum BranchReport: Equatable, Sendable {
    /// The ones with the newest commits first. Without any commit there is no branch.
    case branches([Branch], isTruncated: Bool)
    case unreadable
}

/// A worktree to make.
public struct WorktreePlan: Codable, Hashable, Sendable {
    public enum Base: Hashable, Sendable {
        case branch(String)
        /// Of a worktree without a branch.
        case commit(String)
    }

    public enum Start: Hashable, Sendable {
        case new(branch: String, from: Base)
        case existing(branch: String)
    }

    public init(from decoder: any Decoder) throws {
        let payload = try decoder.container(keyedBy: Key.self)
        guard payload.allKeys.count == 3 else { throw NexoError.unknownRequest }
        project = try payload.decode(String.self, forKey: Key("project"))
        folder = try payload.decode(String.self, forKey: Key("folder"))
        start = try payload.decode(Start.self, forKey: Key("start"))
    }

    /// The folder of the project.
    public var project: String
    public var start: Start
    /// Absolute. There is nothing in it, or it does not exist yet.
    public var folder: String

    public init(project: String, start: Start, folder: String) {
        self.project = project
        self.start = start
        self.folder = folder
    }
}

/// Why a worktree cannot be made, or was not. None carries what Git said.
public enum WorktreeProblem: Error, Equatable, Sendable {
    // MARK: The plan

    case blankName, invalidName, branchExists
    /// Git keeps `feat` and `feat/a` in the same place, and has only one of them.
    case nameConflict(branch: String)
    /// The one to start from, or the one to use, is gone.
    case branchMissing
    /// `nil` when the repository tells a folder that cannot be used.
    case branchInUse(folder: String?)
    /// Not a full path, or a link, or inside the repository of Git.
    case folderInvalid
    case folderOccupied
    case folderDenied

    // MARK: The repository

    /// Without the programs of the repository, such as Git LFS, its files would be wrong. Nexo does not run them.
    case needsPrograms
    /// Its settings change with the folder or with the branch, so nobody can tell beforehand what they would run.
    case conditionalSettings
    /// Git only has part of the files here, and would have to fetch the others.
    case filesMissing
    /// Another operation has the repository.
    case gitBusy

    // MARK: The way

    case noSpace
    /// The disk refused something inside the repository, or a file of the branch.
    case denied
    case tooSlow
    /// The service was ending.
    case interrupted
    case other
}

/// Response to `checkWorktree`.
public struct WorktreeCheck: Codable, Equatable, Sendable {
    /// `nil` when it can be made.
    public var problem: WorktreeProblem?

    public init(problem: WorktreeProblem?) {
        self.problem = problem
    }
}

/// Response to `createWorktree`.
public enum WorktreeOutcome: Equatable, Sendable {
    case created(Worktree)
    /// Nothing is taken away after a failure. With `leavesWorktree`, there is one in the list that is `unfinished`. Even
    /// without it, a new branch may have stayed, and also the whole worktree when only the last step went wrong.
    case failed(WorktreeProblem, leavesWorktree: Bool)
}

// Hand-written coding: the format must not depend on what the compiler generates.

extension BranchReport: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "branches":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("branches"))
            self = .branches(
                try payload.decode([Branch].self, forKey: Key("list")),
                isTruncated: try payload.decode(Bool.self, forKey: Key("isTruncated"))
            )
        case "unreadable": self = .unreadable
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .branches(let list, let isTruncated):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("branches"))
            try payload.encode(list, forKey: Key("list"))
            try payload.encode(isTruncated, forKey: Key("isTruncated"))
        case .unreadable:
            _ = container.nestedContainer(keyedBy: Key.self, forKey: Key("unreadable"))
        }
    }
}

extension WorktreePlan.Base: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "branch": self = .branch(try container.decode(String.self, forKey: Key("branch")))
        case "commit": self = .commit(try container.decode(String.self, forKey: Key("commit")))
        default: throw NexoError.unknownRequest
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .branch(let name): try container.encode(name, forKey: Key("branch"))
        case .commit(let commit): try container.encode(commit, forKey: Key("commit"))
        }
    }
}

extension WorktreePlan.Start: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        guard payload.allKeys.count == (name == "new" ? 2 : 1) else { throw NexoError.unknownRequest }
        let branch = try payload.decode(String.self, forKey: Key("branch"))
        switch name {
        case "new": self = .new(branch: branch, from: try payload.decode(WorktreePlan.Base.self, forKey: Key("from")))
        case "existing": self = .existing(branch: branch)
        default: throw NexoError.unknownRequest
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .new(let branch, let base):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("new"))
            try payload.encode(branch, forKey: Key("branch"))
            try payload.encode(base, forKey: Key("from"))
        case .existing(let branch):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("existing"))
            try payload.encode(branch, forKey: Key("branch"))
        }
    }
}

extension WorktreeProblem: Codable {
    /// The ones that say nothing else.
    private static let plain: [(name: String, problem: WorktreeProblem)] = [
        ("blankName", .blankName), ("invalidName", .invalidName), ("branchExists", .branchExists),
        ("branchMissing", .branchMissing), ("folderInvalid", .folderInvalid), ("folderOccupied", .folderOccupied),
        ("folderDenied", .folderDenied), ("needsPrograms", .needsPrograms), ("conditionalSettings", .conditionalSettings),
        ("filesMissing", .filesMissing), ("gitBusy", .gitBusy), ("noSpace", .noSpace), ("denied", .denied),
        ("tooSlow", .tooSlow), ("interrupted", .interrupted), ("other", .other),
    ]

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        switch name {
        case "nameConflict": self = .nameConflict(branch: try container.decode(String.self, forKey: Key(name)))
        case "branchInUse": self = .branchInUse(folder: try container.decode(String?.self, forKey: Key(name)))
        default:
            guard let found = Self.plain.first(where: { $0.name == name }) else { throw NexoError.invalidResponse }
            self = found.problem
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .nameConflict(let branch): try container.encode(branch, forKey: Key("nameConflict"))
        case .branchInUse(let folder): try container.encode(folder, forKey: Key("branchInUse"))
        default:
            guard let found = Self.plain.first(where: { $0.problem == self }) else { throw NexoError.invalidResponse }
            _ = container.nestedContainer(keyedBy: Key.self, forKey: Key(found.name))
        }
    }
}

extension WorktreeOutcome: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "created": self = .created(try container.decode(Worktree.self, forKey: Key("created")))
        case "failed":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("failed"))
            self = .failed(
                try payload.decode(WorktreeProblem.self, forKey: Key("problem")),
                leavesWorktree: try payload.decode(Bool.self, forKey: Key("leavesWorktree"))
            )
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .created(let worktree): try container.encode(worktree, forKey: Key("created"))
        case .failed(let problem, let leavesWorktree):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("failed"))
            try payload.encode(problem, forKey: Key("problem"))
            try payload.encode(leavesWorktree, forKey: Key("leavesWorktree"))
        }
    }
}
