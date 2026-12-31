import Foundation

/// A read-only comparison between the committed changes of a worktree and a target branch.
public struct WorktreeCompareRequest: Codable, Hashable, Sendable {
    /// The folder of the project.
    public var project: String
    /// Empty when the source is an unattached local branch. Otherwise, the folder of the worktree to compare.
    public var sourcePath: String
    public var sourceIsUnattached: Bool { sourcePath.isEmpty }
    /// The branch expected in `sourcePath`.
    public var sourceBranch: String
    /// The target branch to compare against (for example, `"main"`).
    public var targetBranch: String

    public init(project: String, sourcePath: String?, sourceBranch: String, targetBranch: String) {
        self.project = project
        self.sourcePath = sourcePath ?? ""
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
    }
}

/// Lightweight diff counts for a worktree row and canvas area label.
public struct WorktreeDiffSummary: Codable, Equatable, Sendable {
    public var files: Int
    public var addedLines: Int
    public var removedLines: Int

    public init(files: Int, addedLines: Int, removedLines: Int) {
        self.files = files
        self.addedLines = addedLines
        self.removedLines = removedLines
    }
}

/// Response to `worktreeDiffSummary`.
public enum WorktreeDiffSummaryReport: Equatable, Sendable {
    case summary(WorktreeDiffSummary)
    case unavailable
}

/// Commits and metadata captured during a comparison, reused later when integrating.
public struct WorktreeDiffHeader: Codable, Equatable, Sendable {
    /// Whether uncommitted or untracked changes were checked in `sourcePath`.
    public enum SourceStatus: String, Codable, Equatable, Sendable {
        case clean
        case dirty
        case unknown
    }

    public var sourceBranch: String
    public var targetBranch: String
    /// Full commit hash of `sourceBranch`.
    public var sourceCommit: String
    /// Full commit hash of `targetBranch`.
    public var targetCommit: String
    /// Full commit hash of `merge-base(target, source)`, or `nil` when not applicable.
    public var mergeBase: String?
    /// Uncommitted/untracked state of `sourcePath` (excluded from the commit comparison).
    public var sourceStatus: SourceStatus

    public init(
        sourceBranch: String, targetBranch: String, sourceCommit: String, targetCommit: String,
        mergeBase: String?, sourceStatus: SourceStatus
    ) {
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
        self.sourceCommit = sourceCommit
        self.targetCommit = targetCommit
        self.mergeBase = mergeBase
        self.sourceStatus = sourceStatus
    }
}

public struct DiffLine: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case context, added, removed, note
    }

    public var kind: Kind
    /// Without the trailing line break, and with control and direction-override characters removed.
    public var text: String

    public init(kind: Kind, text: String) {
        self.kind = kind
        self.text = text
    }
}

public struct DiffHunk: Codable, Equatable, Sendable {
    public var header: String
    public var lines: [DiffLine]

    public init(header: String, lines: [DiffLine]) {
        self.header = header
        self.lines = lines
    }
}

public struct DiffFile: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case text, binary, symlink, submodule, tooLarge
    }

    public enum Change: String, Codable, Sendable {
        case added, modified, deleted, renamed, copied, typeChanged
    }

    /// Relative path sanitized for display.
    public var path: String
    /// Exact raw path bytes when they differ from `path` (for example, non-UTF-8 or control bytes).
    public var rawPath: Data?
    /// Previous path for renamed or copied files, sanitized for display.
    public var oldPath: String?
    public var change: Change
    public var kind: Kind
    public var addedLines: Int
    public var removedLines: Int
    public var oldBytes: Int64?
    public var newBytes: Int64?
    public var hunks: [DiffHunk]
    /// Whether the lines or content of this file were cut to stay within limits.
    public var isTruncated: Bool

    public init(
        path: String, rawPath: Data? = nil, oldPath: String? = nil, change: Change, kind: Kind,
        addedLines: Int = 0, removedLines: Int = 0, oldBytes: Int64? = nil, newBytes: Int64? = nil,
        hunks: [DiffHunk] = [], isTruncated: Bool = false
    ) {
        self.path = path
        self.rawPath = rawPath
        self.oldPath = oldPath
        self.change = change
        self.kind = kind
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.oldBytes = oldBytes
        self.newBytes = newBytes
        self.hunks = hunks
        self.isTruncated = isTruncated
    }
}

public struct WorktreeDiff: Codable, Equatable, Sendable {
    public var header: WorktreeDiffHeader
    public var addedLines: Int
    public var removedLines: Int
    /// Real number of changed files, which may be larger than `files.count` when truncated.
    public var totalFiles: Int
    public var files: [DiffFile]
    /// Whether the file list or diff payload was cut to stay within limits.
    public var isTruncated: Bool

    public init(
        header: WorktreeDiffHeader, addedLines: Int, removedLines: Int, totalFiles: Int,
        files: [DiffFile], isTruncated: Bool = false
    ) {
        self.header = header
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.totalFiles = totalFiles
        self.files = files
        self.isTruncated = isTruncated
    }
}

/// Why a comparison could not be produced. Never carries raw Git output or paths.
public enum WorktreeCompareProblem: String, Error, Codable, Equatable, Sendable {
    case notRepository
    case sourceMissing
    case branchMissing
    case sameBranch
    case detachedHead
    case unrelatedHistories
    case needsPrograms
    case conditionalSettings
    case partialClone
    case noAccess
    case timedOut
    case failed
}

/// Response to `compareWorktree`.
public enum WorktreeCompareReport: Equatable, Sendable {
    case diff(WorktreeDiff)
    case identical(WorktreeDiffHeader)
    case problem(WorktreeCompareProblem)
}

// Hand-written coding: the format must not depend on what the compiler generates.

extension WorktreeDiffSummaryReport: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "summary": self = .summary(try container.decode(WorktreeDiffSummary.self, forKey: Key("summary")))
        case "unavailable": self = .unavailable
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .summary(let summary): try container.encode(summary, forKey: Key("summary"))
        case .unavailable: _ = container.nestedContainer(keyedBy: Key.self, forKey: Key("unavailable"))
        }
    }
}

extension WorktreeCompareReport: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        switch try container.onlyName() {
        case "diff": self = .diff(try container.decode(WorktreeDiff.self, forKey: Key("diff")))
        case "identical": self = .identical(try container.decode(WorktreeDiffHeader.self, forKey: Key("identical")))
        case "problem": self = .problem(try container.decode(WorktreeCompareProblem.self, forKey: Key("problem")))
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .diff(let diff): try container.encode(diff, forKey: Key("diff"))
        case .identical(let header): try container.encode(header, forKey: Key("identical"))
        case .problem(let problem): try container.encode(problem, forKey: Key("problem"))
        }
    }
}
