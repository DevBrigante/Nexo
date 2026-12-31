import Foundation

public enum BranchIntegration: Codable, Equatable, Sendable {
    case integrated(inBranch: String)
    case notIntegrated
    case unknown
}

public struct LocalBranch: Codable, Equatable, Sendable {
    public var name: String
    public var commit: String
    public var worktree: String?
    public var isInUse: Bool
    public var isProtected: Bool
    public var integration: BranchIntegration

    public init(name: String, commit: String, worktree: String?, isInUse: Bool, isProtected: Bool, integration: BranchIntegration) {
        self.name = name
        self.commit = commit
        self.worktree = worktree
        self.isInUse = isInUse
        self.isProtected = isProtected
        self.integration = integration
    }
}

public struct BranchFolder: Codable, Equatable, Sendable {
    public var worktree: Worktree
    /// Commits reachable from the detached HEAD alone. Nil for an attached HEAD or an unavailable history.
    public var detachedCommits: Int?

    public init(worktree: Worktree, detachedCommits: Int?) {
        self.worktree = worktree
        self.detachedCommits = detachedCommits
    }
}

public struct BranchOverview: Codable, Equatable, Sendable {
    public var primary: String?
    public var branches: [LocalBranch]
    public var folders: [BranchFolder]
    public var isTruncated: Bool
    public var canDelete: Bool

    public init(primary: String?, branches: [LocalBranch], folders: [BranchFolder], isTruncated: Bool, canDelete: Bool) {
        self.primary = primary
        self.branches = branches
        self.folders = folders
        self.isTruncated = isTruncated
        self.canDelete = canDelete
    }

    /// The window already stores the origin of a worktree in its canvas.
    public func integrationTarget(for source: String, origin: String?) -> String? {
        guard primary?.utf8.elementsEqual(source.utf8) != true else { return nil }
        let original = origin.flatMap { name in
            branches.first { $0.name.utf8.elementsEqual(name.utf8) && !$0.name.utf8.elementsEqual(source.utf8) }?.name
        }
        return original ?? primary
    }
}

public enum BranchOverviewReport: Codable, Equatable, Sendable {
    case available(BranchOverview)
    case unavailable
}

public struct BranchHead: Codable, Equatable, Sendable {
    public var branch: String?
    public var commit: String

    public init(branch: String?, commit: String) {
        self.branch = branch
        self.commit = commit
    }
}

public enum BranchChange: Codable, Equatable, Sendable {
    case switchTo(BranchHead)
    /// A nil base creates at the current commit, including a detached HEAD.
    case create(name: String, base: BranchHead?)
}

public struct BranchChangePlan: Codable, Equatable, Sendable {
    public var worktree: WorktreeClaim
    public var folder: String
    public var expectedHead: BranchHead
    public var change: BranchChange

    public init(worktree: WorktreeClaim, folder: String, expectedHead: BranchHead, change: BranchChange) {
        self.worktree = worktree
        self.folder = folder
        self.expectedHead = expectedHead
        self.change = change
    }
}

public enum BranchProblem: Error, Codable, Equatable, Sendable {
    case notRepository, worktreeChanged, branchMissing, branchChanged, branchInUse, sameBranch, operationUnderway
    case noPrimary, protectedBranch, historyUnavailable, reviewExpired, integrationRequired, confirmationRequired
    case detachedCommits(Int)
    case changes(tracked: Int, untracked: Int)
    case untrackedFiles(Int)
    case programRunning(name: String?)
    case wouldOverwrite(first: String, remaining: Int)
    case unsafePath, sparseCheckout, submodule, upstreamChanged, ambiguousBranchName, tooLarge
    case git(WorktreeProblem)
    /// Git started writing and did not confirm the outcome. HEAD, the files, or the new branch may have changed.
    case unconfirmed
}

public enum BranchChangeOutcome: Codable, Equatable, Sendable {
    case ready(tracked: Int, untracked: Int)
    case changed(BranchHead)
    /// Only when undoing a deletion: the branch is back, and its settings, as the tie to the server, are not the ones it had.
    case changedWithoutSettings(BranchHead)
    case problem(BranchProblem)
}

public struct BranchDeletionRequest: Codable, Equatable, Sendable {
    public var project: String
    public var branch: String
    /// Set only when inspecting deletion as part of removing this worktree.
    public var removingWorktree: String?

    public init(project: String, branch: String, removingWorktree: String? = nil) {
        self.project = project
        self.branch = branch
        self.removingWorktree = removingWorktree
    }
}

public struct BranchCommit: Codable, Equatable, Sendable {
    public var commit: String
    public var subject: String
    public var date: Date

    public init(commit: String, subject: String, date: Date) {
        self.commit = commit
        self.subject = subject
        self.date = date
    }
}

public struct BranchDeletionPreview: Codable, Equatable, Sendable {
    public var ticket: UUID
    public var branch: String
    public var commit: String
    public var integratedIn: String?
    public var exclusiveCount: Int
    public var commits: [BranchCommit]

    public init(ticket: UUID, branch: String, commit: String, integratedIn: String?, exclusiveCount: Int, commits: [BranchCommit]) {
        self.ticket = ticket
        self.branch = branch
        self.commit = commit
        self.integratedIn = integratedIn
        self.exclusiveCount = exclusiveCount
        self.commits = commits
    }
}

public enum BranchDeletionReport: Codable, Equatable, Sendable {
    case ready(BranchDeletionPreview)
    case problem(BranchProblem)
}

public enum BranchDeletionOutcome: Codable, Equatable, Sendable {
    case deleted(branch: String, undo: UUID)
    case problem(BranchProblem)
}

public struct WorktreeBranchRemoval: Codable, Equatable, Sendable {
    public var removal: RemovalOutcome
    public var deletion: BranchDeletionOutcome?

    public init(removal: RemovalOutcome, deletion: BranchDeletionOutcome? = nil) {
        self.removal = removal
        self.deletion = deletion
    }
}
