import Foundation

/// A worktree that can be removed, for the person to confirm.
public struct RemovalPreview: Codable, Equatable, Sendable {
    /// With more than this, nobody would read the list, and the worktree is not removed.
    public static let ignoredLimit = 1000
    /// In bytes, of all the names together.
    public static let ignoredSize = 1 << 20

    /// Good for one `removeWorktree`, of the window that asked, for a minute.
    public var ticket: UUID
    /// It stays in Git.
    public var branch: String
    /// Every file that Git ignores, from the folder of the worktree on. A folder that is ignored as a whole is a single one,
    /// with a bar at the end. The names are to be shown, without what is not to be seen in them.
    public var ignored: [String]

    public init(ticket: UUID, branch: String, ignored: [String]) {
        self.ticket = ticket
        self.branch = branch
        self.ignored = ignored
    }
}

/// Why a worktree is not removed.
public enum RemovalProblem: Error, Equatable, Sendable {
    // MARK: Somebody's work

    /// This many are in the worktree or belong to it, also the ones that only show their text.
    case terminals(Int)
    /// This many chats made in the worktree, or in a folder inside it, are working or wait for the person.
    case chats(Int)
    /// The system does not tell where some program of a terminal is, or which terminals the last session had.
    case terminalsUnknown
    /// A program that is in no terminal of Nexo is in the folder.
    case inUse
    /// How many files Git has with something that is not in a commit, conflicts included, and how many it does not have.
    case changes(files: Int, untracked: Int)
    /// In the middle of a merge, also of notes, a rebase, a cherry-pick, a revert or a bisect.
    case operationUnderway
    /// Git was told not to look at some file, or to leave it out of the folder, and it may have changed. Or there is one that
    /// it does not tell from another, or says nothing about.
    case hiddenFiles

    // MARK: The worktree

    /// The one the repository was made with.
    case mainWorktree
    /// The one that has the folder of the project, or of another one of the window.
    case projectWorktree
    case locked
    /// Without a branch, nothing would keep its commits.
    case detached
    /// The folder is not there, or has something else.
    case gone
    /// Some folder on the way to it is a link.
    case linked
    case hasSubmodule
    /// Something only of this worktree besides the usual, as a reference of its own or the file of another program.
    case extraRecord
    /// Another repository, or a worktree of one, is inside it. The clones that SwiftPM and Xcode make again do not count.
    case hasRepository
    /// It is another disk, or has one inside.
    case hasDisk
    /// More than `RemovalPreview.ignoredLimit`, or than `ignoredSize`.
    case tooManyIgnored
    /// The folder has more than anybody could look at.
    case tooManyFiles

    /// The same reasons for which one would not be made.
    case git(WorktreeProblem)
}

/// Response to `inspectRemoval`.
public enum RemovalReport: Equatable, Sendable {
    case clean(RemovalPreview)
    /// `nil` when nobody could tell the branch, or there is none.
    case blocked(RemovalProblem, branch: String?)
}

/// A worktree whose removal stopped halfway and that is not back, whole and with Git. Nothing of it was deleted.
public struct StrandedFolder: Codable, Equatable, Sendable {
    public var id: UUID
    /// Where it was. This and `place` are to be shown: what a name has that is not to be seen is not here.
    public var folder: String
    /// Where it is. The same as `folder` when it is back and Git does not take it, as when another worktree has its name there.
    /// `nil` when nobody knows: its disk is not there, somebody took it away, or macOS did and did not say where.
    public var place: String?
    /// Nobody knows where it is, and it had got to where macOS takes it to the Trash.
    public var mayBeInTrash: Bool

    public init(id: UUID, folder: String, place: String?, mayBeInTrash: Bool = false) {
        self.id = id
        self.folder = folder
        self.place = place
        self.mayBeInTrash = mayBeInTrash
    }
}

/// Response to `removeWorktree`.
public enum RemovalOutcome: Equatable, Sendable {
    /// The folder is in the Trash, and the branch is in Git, in the same commit.
    case removed(branch: String)
    /// The folder is in the Trash, and the rest did not go as expected. Git may still have the worktree in its list, without
    /// the folder.
    case trashed(branch: String)
    /// Nothing was removed: it is not what the person saw anymore. This is how it is now, and may be good to confirm again.
    case changed(RemovalReport)
    /// Nothing was looked at: the ticket was used, is too old or is of another window.
    case expired
    /// macOS did not let the folder leave its place or go to the Trash. It is where it was.
    case refused
    case stranded(StrandedFolder)
}

// Hand-written coding: the format must not depend on what the compiler generates.

extension RemovalProblem: Codable {
    /// The ones that say nothing else.
    private static let plain: [(name: String, problem: RemovalProblem)] = [
        ("terminalsUnknown", .terminalsUnknown), ("inUse", .inUse), ("operationUnderway", .operationUnderway),
        ("hiddenFiles", .hiddenFiles),
        ("mainWorktree", .mainWorktree), ("projectWorktree", .projectWorktree), ("locked", .locked), ("detached", .detached),
        ("gone", .gone), ("linked", .linked), ("hasSubmodule", .hasSubmodule), ("extraRecord", .extraRecord),
        ("hasRepository", .hasRepository), ("hasDisk", .hasDisk), ("tooManyIgnored", .tooManyIgnored),
        ("tooManyFiles", .tooManyFiles),
    ]

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        switch name {
        case "terminals": self = .terminals(try container.decode(Int.self, forKey: Key(name)))
        case "chats": self = .chats(try container.decode(Int.self, forKey: Key(name)))
        case "changes":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
            self = .changes(
                files: try payload.decode(Int.self, forKey: Key("files")),
                untracked: try payload.decode(Int.self, forKey: Key("untracked"))
            )
        case "git": self = .git(try container.decode(WorktreeProblem.self, forKey: Key(name)))
        default:
            guard let found = Self.plain.first(where: { $0.name == name }) else { throw NexoError.invalidResponse }
            self = found.problem
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .terminals(let count): try container.encode(count, forKey: Key("terminals"))
        case .chats(let count): try container.encode(count, forKey: Key("chats"))
        case .changes(let files, let untracked):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("changes"))
            try payload.encode(files, forKey: Key("files"))
            try payload.encode(untracked, forKey: Key("untracked"))
        case .git(let problem): try container.encode(problem, forKey: Key("git"))
        default:
            guard let found = Self.plain.first(where: { $0.problem == self }) else { throw NexoError.invalidResponse }
            _ = container.nestedContainer(keyedBy: Key.self, forKey: Key(found.name))
        }
    }
}

extension RemovalReport: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "clean": self = .clean(try container.decode(RemovalPreview.self, forKey: Key("clean")))
        case "blocked":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("blocked"))
            self = .blocked(
                try payload.decode(RemovalProblem.self, forKey: Key("problem")),
                branch: try payload.decodeIfPresent(String.self, forKey: Key("branch"))
            )
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .clean(let preview): try container.encode(preview, forKey: Key("clean"))
        case .blocked(let problem, let branch):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("blocked"))
            try payload.encode(problem, forKey: Key("problem"))
            try payload.encodeIfPresent(branch, forKey: Key("branch"))
        }
    }
}

extension RemovalOutcome: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        switch name {
        case "removed": self = .removed(branch: try container.decode(String.self, forKey: Key(name)))
        case "trashed": self = .trashed(branch: try container.decode(String.self, forKey: Key(name)))
        case "changed": self = .changed(try container.decode(RemovalReport.self, forKey: Key(name)))
        case "expired": self = .expired
        case "refused": self = .refused
        case "stranded": self = .stranded(try container.decode(StrandedFolder.self, forKey: Key(name)))
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .removed(let branch): try container.encode(branch, forKey: Key("removed"))
        case .trashed(let branch): try container.encode(branch, forKey: Key("trashed"))
        case .changed(let report): try container.encode(report, forKey: Key("changed"))
        case .expired: _ = container.nestedContainer(keyedBy: Key.self, forKey: Key("expired"))
        case .refused: _ = container.nestedContainer(keyedBy: Key.self, forKey: Key("refused"))
        case .stranded(let folder): try container.encode(folder, forKey: Key("stranded"))
        }
    }
}
