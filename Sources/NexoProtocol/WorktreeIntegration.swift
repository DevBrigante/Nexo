import Foundation

/// The branch of a worktree to bring into another one, exactly as the person saw both in a comparison.
public struct WorktreeIntegrationPlan: Codable, Hashable, Sendable {
    /// The folder of the project.
    public var project: String
    /// The folder of the worktree that has `sourceBranch`. Nothing changes in it.
    public var sourcePath: String
    public var sourceBranch: String
    public var targetBranch: String
    /// The full commits of `WorktreeDiffHeader`. When one of the branches is somewhere else by now, nothing happens.
    public var expectedSourceCommit: String
    public var expectedTargetCommit: String

    public init(
        project: String, sourcePath: String, sourceBranch: String, targetBranch: String,
        expectedSourceCommit: String, expectedTargetCommit: String
    ) {
        self.project = project
        self.sourcePath = sourcePath
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
        self.expectedSourceCommit = expectedSourceCommit
        self.expectedTargetCommit = expectedTargetCommit
    }
}

public struct MergeResult: Codable, Equatable, Sendable {
    public var sourceBranch: String
    public var targetBranch: String
    /// Where the target branch was taken to.
    public var commit: String
    /// The target branch only moved to the commit of the source. Otherwise there is a new one, with both as parents.
    public var wasFastForward: Bool

    public init(sourceBranch: String, targetBranch: String, commit: String, wasFastForward: Bool) {
        self.sourceBranch = sourceBranch
        self.targetBranch = targetBranch
        self.commit = commit
        self.wasFastForward = wasFastForward
    }
}

/// Why nothing was integrated. None carries what Git said, or a path. Except for the last ones, everything is as it was.
public enum IntegrationProblem: String, Error, Codable, Equatable, Sendable, CaseIterable {
    // MARK: What was asked

    case notRepository
    /// The folder of the source is gone, or is of something else.
    case sourceMissing
    case branchMissing
    case sameBranch
    /// The worktree of the source is not in its branch anymore.
    case detachedHead
    /// The target already has everything.
    case nothingToMerge
    case unrelatedHistories

    // MARK: The files

    /// Both sides changed the same thing.
    case hasConflicts
    /// Something that Git does not keep, such as an ignored file, is where a file of the source would go. Also when two of the
    /// new files would have the same name on this disk.
    case wouldOverwrite
    /// Changes without a commit, or new files.
    case sourceDirty
    case targetDirty
    /// The target worktree is in the middle of a merge, a rebase or another operation of Git, or is not whole yet.
    case targetBusy
    /// The target worktree does not have every file, or Git was told not to look at some of them.
    case targetPartial
    /// A program runs in a terminal of the target worktree.
    case targetTerminalRunning
    case targetOpenTwice
    /// The target is open in a worktree whose folder is not there.
    case targetMissing

    // MARK: The repository

    /// Git does not know who the author would be.
    case missingIdentity
    /// The settings ask for signed commits, and Nexo does not sign.
    case signatureRequired
    /// Without the programs of the repository, such as Git LFS or a merge driver, the result would be wrong. Nexo does not run
    /// them.
    case needsPrograms
    /// Its settings change with the folder or with the branch, so nobody can tell beforehand what they would run.
    case conditionalSettings
    case partialClone
    /// The repository does not keep each branch in a file of its own, and an open target could not be held meanwhile.
    case unsupportedStorage
    /// Git does not have all the files here.
    case filesMissing
    /// This Git cannot merge without writing files.
    case gitTooOld
    /// More files than what can be looked at.
    case tooLarge
    /// Another operation has the repository.
    case gitBusy

    // MARK: The way

    case noSpace
    case noAccess
    case timedOut
    /// The window left, or the service was ending, before anything was written.
    case cancelled
    case failed

    // MARK: Halfway

    /// The branch did not move, and the folder of the target may have part of the changes. Nothing was taken away.
    case targetUnfinished
    /// The branch has the changes, but its folder is not as it should be, or could not be read.
    case unconfirmed
}

/// Response to `startIntegration`.
public enum IntegrationOutcome: Equatable, Sendable {
    /// Only after the branch and its folder were read again.
    case merged(MergeResult)
    /// The target is not in the commit that the person saw. Nothing changed.
    case headChanged(branch: String, currentCommit: String)
    /// The same, of the source.
    case sourceChanged(branch: String, currentCommit: String)
    case problem(IntegrationProblem)
}

extension NexoClient {
    /// Closing the connection cancels it, but only before the service starts to write. From there on it goes to the end.
    public func integrate(_ plan: WorktreeIntegrationPlan) async throws -> IntegrationOutcome {
        try await request(.startIntegration(plan), as: IntegrationOutcome.self)
    }
}

// Hand-written coding: the format must not depend on what the compiler generates.

extension IntegrationOutcome: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        func moved() throws -> (branch: String, commit: String) {
            let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
            return (try payload.decode(String.self, forKey: Key("branch")), try payload.decode(String.self, forKey: Key("currentCommit")))
        }
        switch name {
        case "merged": self = .merged(try container.decode(MergeResult.self, forKey: Key(name)))
        case "headChanged":
            let (branch, commit) = try moved()
            self = .headChanged(branch: branch, currentCommit: commit)
        case "sourceChanged":
            let (branch, commit) = try moved()
            self = .sourceChanged(branch: branch, currentCommit: commit)
        case "problem": self = .problem(try container.decode(IntegrationProblem.self, forKey: Key(name)))
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        func encode(_ name: String, _ branch: String, _ commit: String) throws {
            var payload = container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
            try payload.encode(branch, forKey: Key("branch"))
            try payload.encode(commit, forKey: Key("currentCommit"))
        }
        switch self {
        case .merged(let result): try container.encode(result, forKey: Key("merged"))
        case .headChanged(let branch, let commit): try encode("headChanged", branch, commit)
        case .sourceChanged(let branch, let commit): try encode("sourceChanged", branch, commit)
        case .problem(let problem): try container.encode(problem, forKey: Key("problem"))
        }
    }
}
