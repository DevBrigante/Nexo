import Foundation

/// Ignored and protected names never go on the wire. A selection carries just the opaque IDs.
public struct LocalFile: Codable, Equatable, Sendable {
    public let id: UUID
    public let path: String
    public let size: Int
    public let isAvailable: Bool

    public init(id: UUID, path: String, size: Int) {
        self.id = id
        self.path = path
        self.size = size
        isAvailable = size <= LocalFilesPreview.fileLimit
    }
}

public struct LocalFileCount: Codable, Equatable, Sendable {
    public let folder: String
    public let available: Int

    public init(folder: String, available: Int) {
        self.folder = folder
        self.available = available
    }
}

public struct LocalFilesPreview: Codable, Equatable, Sendable {
    public static let fileLimit = 50 << 20
    public static let selectionLimit = 500
    public static let totalLimit = 500 << 20
    public static let listLimit = 1_000

    public let ticket: UUID
    public let sourceFolder: String
    public let sourceBranch: String
    public let targetBranch: String
    public let files: [LocalFile]
    public let hasProtected: Bool
    public let hasIgnored: Bool

    public init(
        ticket: UUID, sourceFolder: String, sourceBranch: String, targetBranch: String, files: [LocalFile],
        hasProtected: Bool, hasIgnored: Bool
    ) {
        self.ticket = ticket
        self.sourceFolder = sourceFolder
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
        self.files = files
        self.hasProtected = hasProtected
        self.hasIgnored = hasIgnored
    }
}

public enum LocalFilesProblem: String, Codable, Error, Sendable {
    case unavailable, operationUnderway, unsafeIndex, tooManyFiles, fileTooLarge, selectionTooLarge, reviewRequired
}

public typealias LocalFilesReport = LocalFilesResult<LocalFilesPreview>
public typealias LocalFileCountReport = LocalFilesResult<LocalFileCount>

/// Response to inspection. Repository and form failures keep the same reasons as plain creation.
public enum LocalFilesResult<Value: Equatable & Sendable & Codable>: Equatable, Sendable, Codable {
    case ready(Value)
    case blocked(LocalFilesProblem)
    case git(WorktreeProblem)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        switch name {
        case "ready": self = .ready(try container.decode(Value.self, forKey: Key(name)))
        case "blocked": self = .blocked(try container.decode(LocalFilesProblem.self, forKey: Key(name)))
        case "git": self = .git(try container.decode(WorktreeProblem.self, forKey: Key(name)))
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .ready(let preview): try container.encode(preview, forKey: Key("ready"))
        case .blocked(let problem): try container.encode(problem, forKey: Key("blocked"))
        case .git(let problem): try container.encode(problem, forKey: Key("git"))
        }
    }
}

/// The phase distinguishes a rejected selection from an interrupted write, even without a surviving Git record.
public struct LocalFilesOutcome: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable { case checking, creating, copying, unlocking }
    public let outcome: WorktreeOutcome
    public let phase: Phase
    public let problem: LocalFilesProblem?

    public init(_ outcome: WorktreeOutcome, phase: Phase, problem: LocalFilesProblem? = nil) {
        self.outcome = outcome
        self.phase = phase
        self.problem = problem
    }

    public static func refused(_ problem: LocalFilesProblem) -> Self {
        Self(.failed(.other, leavesWorktree: false), phase: .checking, problem: problem)
    }
}

extension NexoClient {
    public func countLocalFiles(project: String, branch: String) async throws -> LocalFileCountReport {
        try await request(.countLocalFiles(project: project, branch: branch), as: LocalFileCountReport.self, isCancellable: true)
    }

    public func inspectLocalFiles(_ plan: WorktreePlan) async throws -> LocalFilesReport {
        let (report, number) = try await numbered(.inspectLocalFiles(plan), as: LocalFilesReport.self, isCancellable: true)
        // The service only has the last one that was asked for.
        if case .ready(let preview) = report, number > localFiles?.number ?? 0 { localFiles = (preview.ticket, number) }
        return report
    }

    /// Nobody will use this list, and the service need not keep it. Nobody waits for the answer, either. Nothing is sent about
    /// a list that was already used, or that gave way to another.
    public func releaseLocalFiles(_ ticket: UUID) {
        guard let list = localFiles, list.ticket == ticket else { return }
        localFiles = nil
        post(.cancelLocalFiles(request: list.number))
    }

    public func createWorktreeWithFiles(_ plan: WorktreePlan, ticket: UUID, fileIDs: [UUID]) async throws -> LocalFilesOutcome {
        // The service takes it once, however it goes.
        if localFiles?.ticket == ticket { localFiles = nil }
        return try await request(.createWorktreeWithFiles(plan, ticket: ticket, fileIDs: fileIDs), as: LocalFilesOutcome.self)
    }
}
