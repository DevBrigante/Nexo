import Foundation
import NexoProtocol
import Synchronization

/// Everything it takes to make a worktree, away from the queue of the terminals. Two may be made at the same time only in
/// different repositories.
final class WorktreeMaker: Sendable {
    private struct State {
        /// Where Git keeps each repository that is making one.
        var repositories: Set<String> = []
        /// Of the ones with something being written.
        var folders: Set<String> = []

        /// Not when another one has it, is inside it or has it inside, also of another repository.
        mutating func reserve(_ folder: String) -> Bool {
            guard !folders.contains(where: { Self.overlap($0, folder) }) else { return false }
            return folders.insert(folder).inserted
        }

        /// The disk of a Mac does not tell `Feat` from `feat`.
        private static func overlap(_ one: String, _ other: String) -> Bool {
            let one = GitCommand.parts(one.lowercased()), other = GitCommand.parts(other.lowercased())
            return one.starts(with: other) || other.starts(with: one)
        }
    }

    private let git: GitCommand?
    private let limits: WorktreeCreation.Limits
    private let end = GitCommand.Stop()
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "nexo.creation", attributes: .concurrent)
    private let lists: FreshReadings<String, BranchReport>
    private let checks: FreshReadings<WorktreePlan, WorktreeCheck>

    init(git: GitCommand?, limits: WorktreeCreation.Limits = WorktreeCreation.Limits()) {
        self.git = git
        self.limits = limits
        lists = FreshReadings(queue: queue)
        checks = FreshReadings(queue: queue)
    }

    var folders: Set<String> { state.withLock { $0.folders } }
    var isWorking: Bool { state.withLock { !$0.repositories.isEmpty } }

    /// Nobody makes a worktree in this repository, nor changes it in any other way here, while `work` goes on. `nil` when
    /// somebody already does. `common` is where Git keeps it.
    func holding<Value>(_ common: String, _ work: () -> Value) -> Value? {
        guard state.withLock({ $0.repositories.insert(common).inserted }) else { return nil }
        defer { state.withLock { _ = $0.repositories.remove(common) } }
        return work()
    }

    /// For good. What is being made stays as it is, and is `unfinished`.
    func stop() { end.ask() }

    func branches(of folder: String) async -> BranchReport {
        guard let git, GitCommand.isPath(folder) else { return .unreadable }
        return await lists.read(folder, within: WorktreeReader.limit) {
            git.branches(of: folder, until: ContinuousClock.now + WorktreeReader.limit)
        } ?? .unreadable
    }

    func check(_ plan: WorktreePlan) async -> WorktreeCheck {
        guard let git else { return WorktreeCheck(problem: .other) }
        return await checks.read(plan, within: limits.check) { [limits, end] in
            guard let repository = WorktreeCreation.Repository(project: plan.project) else { return WorktreeCheck(problem: .other) }
            let creation = WorktreeCreation(git: git, plan: plan, limits: limits, stop: end)
            return WorktreeCheck(problem: creation.check(in: repository))
        } ?? WorktreeCheck(problem: .tooSlow)
    }

    func create(_ plan: WorktreePlan) async -> WorktreeOutcome {
        guard let git else { return .failed(.other, leavesWorktree: false) }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: make(plan, git)) }
        }
    }

    private func make(_ plan: WorktreePlan, _ git: GitCommand) -> WorktreeOutcome {
        guard let repository = WorktreeCreation.Repository(project: plan.project) else {
            return .failed(.other, leavesWorktree: false)
        }
        let key = repository.records.common
        guard state.withLock({ $0.repositories.insert(key).inserted }) else {
            return .failed(.gitBusy, leavesWorktree: false)
        }
        defer { state.withLock { _ = $0.repositories.remove(key) } }
        var reserved: String?
        defer { if let reserved { state.withLock { _ = $0.folders.remove(reserved) } } }
        return WorktreeCreation(git: git, plan: plan, limits: limits, stop: end).create(in: repository) { folder in
            guard state.withLock({ $0.reserve(folder) }) else { return false }
            reserved = folder
            return true
        }
    }
}

extension WorktreeReport {
    /// Git tells one that is being made from one that stopped halfway in no way.
    func marking(_ underway: Set<String>) -> WorktreeReport {
        guard case .repository(var worktrees, let extent) = self, !underway.isEmpty else { return self }
        for i in worktrees.indices where underway.contains(worktrees[i].path) { worktrees[i].creation = .underway }
        return .repository(worktrees, extent)
    }
}
