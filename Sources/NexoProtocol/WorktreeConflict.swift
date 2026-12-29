import Foundation

/// What fits in a request and in an answer. Nothing is ever cut to fit: a merge with more than this is not resolved here.
public enum ConflictLimits {
    /// Of an integration.
    public static let files = 200
    /// Of the path of one file, from the top of the repository. A Mac does not open a longer one.
    public static let pathBytes = 1024
    /// Of one file, as each choice leaves it.
    public static let versionBytes = 1 << 20
    public static let versionLines = 20_000
    /// Of the version of the target and the one of the source, in all the files in conflict of an integration. It is counted
    /// before any is read, and in the same way for every request about it.
    public static let totalBytes = 40 << 20
    /// Of a whole `ConflictText`. What is not in conflict comes from both versions.
    public static let textLines = 2 * versionLines
    public static let textBytes = 3 << 20

    static func allows(path: Data) -> Bool { !path.isEmpty && path.count <= pathBytes }
}

/// A file that both branches changed in the same place.
public struct ConflictFile: Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Both changed the same lines.
        case contents
        /// Both have a new file with this name.
        case addedInBoth
        /// One took it away, and the other changed it.
        case deletedInSource, deletedInTarget
    }

    /// Relative path sanitized for display, as in `DiffFile`.
    public var path: String
    /// Exact raw path bytes when they differ from `path`, as in `DiffFile`.
    public var rawPath: Data?
    public var kind: Kind

    public init(path: String, rawPath: Data? = nil, kind: Kind) {
        self.path = path
        self.rawPath = rawPath
        self.kind = kind
    }

    /// What tells it from every other one, in `ConflictQuery` and in `ConflictChoice`.
    public var pathBytes: Data { rawPath ?? Data(path.utf8) }
}

/// One of the files of `IntegrationOutcome.conflicts`, in the same two commits.
public struct ConflictQuery: Hashable, Sendable {
    public var plan: WorktreeIntegrationPlan
    /// `ConflictFile.pathBytes`.
    public var path: Data

    public init(plan: WorktreeIntegrationPlan, path: Data) {
        self.plan = plan
        self.path = path
    }
}

/// A part of a file, in lines without their line break and safe to show, as in `DiffLine`.
public enum ConflictSegment: Equatable, Sendable {
    /// The same whatever the person chooses. It also has what only one of the branches changed.
    case common([String])
    /// What each branch has here. Either may be empty, and both are when an empty file is against none.
    case conflict(target: [String], source: [String])
}

/// The whole file, for the two versions and for what each choice gives. With a side chosen, the file is every `common` and
/// that side of every `conflict`, in this order. When a side took the file away there is a single `conflict`, that side of it
/// is empty, and `ConflictFile.kind` tells it from an empty file.
///
/// Only to show: what is written never comes from here.
public struct ConflictText: Equatable, Sendable {
    /// At least one is a `conflict`.
    public var segments: [ConflictSegment]
    /// The file that this choice gives ends in the middle of a line. It may be all that tells one side from the other.
    public var targetEndsWithoutNewline: Bool
    public var sourceEndsWithoutNewline: Bool

    public init(segments: [ConflictSegment], targetEndsWithoutNewline: Bool = false, sourceEndsWithoutNewline: Bool = false) {
        self.segments = segments
        self.targetEndsWithoutNewline = targetEndsWithoutNewline
        self.sourceEndsWithoutNewline = sourceEndsWithoutNewline
    }

    /// Whether it may be sent. The service asks before it answers, and a larger one is `unsupportedConflict`.
    public var isWithinLimits: Bool {
        var lines = 0, bytes = 0, hasConflict = false
        func count(_ part: [String]) {
            lines += part.count
            for line in part { bytes += line.utf8.count }
        }
        for segment in segments {
            switch segment {
            case .common(let part): count(part)
            case .conflict(let target, let source):
                hasConflict = true
                count(target)
                count(source)
            }
        }
        return hasConflict && segments.count <= ConflictLimits.textLines + 1
            && lines <= ConflictLimits.textLines && bytes <= ConflictLimits.textBytes
    }
}

/// Response to `readConflict`. Nothing is ever changed by it.
public enum ConflictReport: Equatable, Sendable {
    case text(ConflictText)
    /// As in `IntegrationOutcome`: a branch is not where the person saw it, and every choice is about something else.
    case headChanged(branch: String, currentCommit: String)
    case sourceChanged(branch: String, currentCommit: String)
    case problem(IntegrationProblem)
}

/// Which version gets the places in conflict of one file. What is not in conflict stays from both.
public struct ConflictChoice: Hashable, Sendable {
    public enum Side: String, Codable, Sendable {
        case target, source
    }

    /// `ConflictFile.pathBytes`.
    public var path: Data
    public var side: Side

    public init(path: Data, side: Side) {
        self.path = path
        self.side = side
    }
}

/// An integration with every conflict resolved: one choice for each file of `IntegrationOutcome.conflicts`, and no other.
public struct ResolvedIntegration: Hashable, Sendable {
    public var plan: WorktreeIntegrationPlan
    public var choices: [ConflictChoice]

    public init(plan: WorktreeIntegrationPlan, choices: [ConflictChoice]) {
        self.plan = plan
        self.choices = choices
    }
}

extension NexoClient {
    /// One file of `IntegrationOutcome.conflicts`. Closing the connection cancels it.
    public func readConflict(_ query: ConflictQuery) async throws -> ConflictReport {
        try await request(.readConflict(query), as: ConflictReport.self)
    }

    /// As `integrate`, with what the person chose. The outcome is never `conflicts`.
    public func finishIntegration(_ resolved: ResolvedIntegration) async throws -> IntegrationOutcome {
        try await request(.finishIntegration(resolved), as: IntegrationOutcome.self)
    }
}

// Hand-written coding: the format must not depend on what the compiler generates. The limits count on both sides.

extension KeyedDecodingContainer<Key> {
    func decodeConflictPath(_ name: String) throws -> Data {
        let path = try decode(Data.self, forKey: Key(name))
        guard ConflictLimits.allows(path: path) else { throw NexoError.invalidResponse }
        return path
    }
}

extension KeyedEncodingContainer<Key> {
    mutating func encodeConflictPath(_ path: Data, _ name: String) throws {
        guard ConflictLimits.allows(path: path) else { throw NexoError.invalidResponse }
        try encode(path, forKey: Key(name))
    }
}

extension ConflictFile: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        path = try container.decode(String.self, forKey: Key("path"))
        rawPath = try container.decodeIfPresent(Data.self, forKey: Key("rawPath"))
        kind = try container.decode(Kind.self, forKey: Key("kind"))
        guard ConflictLimits.allows(path: pathBytes) else { throw NexoError.invalidResponse }
    }

    public func encode(to encoder: any Encoder) throws {
        guard ConflictLimits.allows(path: pathBytes) else { throw NexoError.invalidResponse }
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(path, forKey: Key("path"))
        try container.encodeIfPresent(rawPath, forKey: Key("rawPath"))
        try container.encode(kind, forKey: Key("kind"))
    }

    /// Whether these are the files of one integration.
    static func isList(_ files: [ConflictFile]) -> Bool {
        1...ConflictLimits.files ~= files.count && Set(files.map(\.pathBytes)).count == files.count
    }
}

extension ConflictQuery: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        plan = try container.decode(WorktreeIntegrationPlan.self, forKey: Key("plan"))
        path = try container.decodeConflictPath("path")
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(plan, forKey: Key("plan"))
        try container.encodeConflictPath(path, "path")
    }
}

extension ConflictSegment: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "common": self = .common(try container.decode([String].self, forKey: Key("common")))
        case "conflict":
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key("conflict"))
            self = .conflict(
                target: try payload.decode([String].self, forKey: Key("target")),
                source: try payload.decode([String].self, forKey: Key("source"))
            )
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .common(let lines): try container.encode(lines, forKey: Key("common"))
        case .conflict(let target, let source):
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key("conflict"))
            try payload.encode(target, forKey: Key("target"))
            try payload.encode(source, forKey: Key("source"))
        }
    }
}

extension ConflictText: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        segments = try container.decode([ConflictSegment].self, forKey: Key("segments"))
        targetEndsWithoutNewline = try container.decode(Bool.self, forKey: Key("targetEndsWithoutNewline"))
        sourceEndsWithoutNewline = try container.decode(Bool.self, forKey: Key("sourceEndsWithoutNewline"))
        guard isWithinLimits else { throw NexoError.invalidResponse }
    }

    public func encode(to encoder: any Encoder) throws {
        guard isWithinLimits else { throw NexoError.invalidResponse }
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(segments, forKey: Key("segments"))
        try container.encode(targetEndsWithoutNewline, forKey: Key("targetEndsWithoutNewline"))
        try container.encode(sourceEndsWithoutNewline, forKey: Key("sourceEndsWithoutNewline"))
    }
}

extension ConflictReport: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "text": self = .text(try container.decode(ConflictText.self, forKey: Key("text")))
        case "headChanged":
            let moved = try container.decode(MovedBranch.self, forKey: Key("headChanged"))
            self = .headChanged(branch: moved.branch, currentCommit: moved.currentCommit)
        case "sourceChanged":
            let moved = try container.decode(MovedBranch.self, forKey: Key("sourceChanged"))
            self = .sourceChanged(branch: moved.branch, currentCommit: moved.currentCommit)
        case "problem": self = .problem(try container.decode(IntegrationProblem.self, forKey: Key("problem")))
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .text(let text): try container.encode(text, forKey: Key("text"))
        case .headChanged(let branch, let commit):
            try container.encode(MovedBranch(branch: branch, currentCommit: commit), forKey: Key("headChanged"))
        case .sourceChanged(let branch, let commit):
            try container.encode(MovedBranch(branch: branch, currentCommit: commit), forKey: Key("sourceChanged"))
        case .problem(let problem): try container.encode(problem, forKey: Key("problem"))
        }
    }
}

/// Where a branch is now, in `IntegrationOutcome` and in `ConflictReport`.
struct MovedBranch: Codable {
    var branch: String
    var currentCommit: String
}

extension ConflictChoice: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        path = try container.decodeConflictPath("path")
        side = try container.decode(Side.self, forKey: Key("side"))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encodeConflictPath(path, "path")
        try container.encode(side, forKey: Key("side"))
    }
}

extension ResolvedIntegration: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        plan = try container.decode(WorktreeIntegrationPlan.self, forKey: Key("plan"))
        // One too many, one too few and one twice are for the service to refuse, with an outcome.
        choices = try container.decode([ConflictChoice].self, forKey: Key("choices"))
        guard choices.count <= ConflictLimits.files else { throw NexoError.invalidResponse }
    }

    public func encode(to encoder: any Encoder) throws {
        guard choices.count <= ConflictLimits.files else { throw NexoError.invalidResponse }
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(plan, forKey: Key("plan"))
        try container.encode(choices, forKey: Key("choices"))
    }
}
