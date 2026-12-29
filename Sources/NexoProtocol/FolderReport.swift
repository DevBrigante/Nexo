import Foundation

/// How much to look at in a folder.
public enum FolderCheck: Hashable, Sendable {
    /// Only whether it is there. Quick, and macOS asks the person nothing.
    case presence
    /// Opens the folder and reads its repository. `knownCommit` is the first commit the project had, if any.
    /// A slow Git is `notChecked` in the report, unless the window says that it waits for it until the end.
    case git(knownCommit: String?, waitsForGit: Bool = false)
}

public enum FolderReport: Equatable, Sendable {
    /// With `git`, the path has no links and is spelled as on the disk. With `presence`, it is the one asked about.
    case ready(path: String, git: GitState)
    case missing
    case volumeMissing
    case denied
    case notResponding
}

public enum GitState: Equatable, Sendable {
    case notChecked
    /// The folder is not in a repository.
    case none
    /// Without Git on this Mac, or with one that failed or took too long. It says nothing about the folder.
    case unreadable
    /// Without `branch`, HEAD is detached. `firstCommit` is the known one whenever the repository has it.
    case repository(branch: String?, hasCommits: Bool, firstCommit: String?)
}

extension FolderCheck: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "presence":
            self = .presence
        case "git":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("git"))
            self = .git(
                knownCommit: try payload.decodeIfPresent(String.self, forKey: Key("knownCommit")),
                waitsForGit: try payload.decode(Bool.self, forKey: Key("waitsForGit"))
            )
        default:
            throw NexoError.unknownRequest
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .presence:
            _ = container.nestedContainer(keyedBy: Key.self, forKey: Key("presence"))
        case .git(let knownCommit, let waitsForGit):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("git"))
            try payload.encodeIfPresent(knownCommit, forKey: Key("knownCommit"))
            try payload.encode(waitsForGit, forKey: Key("waitsForGit"))
        }
    }
}

extension FolderReport: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "ready":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("ready"))
            self = .ready(
                path: try payload.decode(String.self, forKey: Key("path")),
                git: try payload.decode(GitState.self, forKey: Key("git"))
            )
        case "missing": self = .missing
        case "volumeMissing": self = .volumeMissing
        case "denied": self = .denied
        case "notResponding": self = .notResponding
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        func payload(_ name: String) -> KeyedEncodingContainer<Key> {
            container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }
        switch self {
        case .ready(let path, let git):
            var payload = payload("ready")
            try payload.encode(path, forKey: Key("path"))
            try payload.encode(git, forKey: Key("git"))
        case .missing: _ = payload("missing")
        case .volumeMissing: _ = payload("volumeMissing")
        case .denied: _ = payload("denied")
        case .notResponding: _ = payload("notResponding")
        }
    }
}

extension GitState: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "notChecked": self = .notChecked
        case "none": self = .none
        case "unreadable": self = .unreadable
        case "repository":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("repository"))
            self = .repository(
                branch: try payload.decodeIfPresent(String.self, forKey: Key("branch")),
                hasCommits: try payload.decode(Bool.self, forKey: Key("hasCommits")),
                firstCommit: try payload.decodeIfPresent(String.self, forKey: Key("firstCommit"))
            )
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        func payload(_ name: String) -> KeyedEncodingContainer<Key> {
            container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }
        switch self {
        case .notChecked: _ = payload("notChecked")
        case .none: _ = payload("none")
        case .unreadable: _ = payload("unreadable")
        case .repository(let branch, let hasCommits, let firstCommit):
            var payload = payload("repository")
            try payload.encodeIfPresent(branch, forKey: Key("branch"))
            try payload.encode(hasCommits, forKey: Key("hasCommits"))
            try payload.encodeIfPresent(firstCommit, forKey: Key("firstCommit"))
        }
    }
}
