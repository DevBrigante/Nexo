import Foundation
import NexoProtocol
import NexoStorage
import Synchronization

/// Everything it takes to make a worktree or to remove one, away from the queue of the terminals. Two at the same time are
/// always of different repositories.
final class WorktreeMaker: Sendable {
    private struct State {
        /// Where Git keeps each repository that is making or removing one.
        var repositories: Set<String> = []
        /// Only copies reserve memory for a selected file. Plain creation and removal have no such limit.
        var copies: [String: String] = [:]
        /// Of the ones with something being written.
        var folders: Set<String> = []
        /// Of the ones on their way out. Nothing opens there.
        var leaving: Set<String> = []
        /// The records in the journal that are of these.
        var departures: Set<UUID> = []

        /// Not when another one has it, is inside it or has it inside, also of another repository.
        func mayReserve(_ folder: String) -> Bool {
            !folders.union(leaving).contains { Self.overlap($0, folder) }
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
    private let places: FreshReadings<Place, Bool>
    private let recoveries: FreshReadings<Bool, [StrandedFolder]>
    /// Without it, nothing is removed.
    private let journal: RemovalJournal?
    private let moves: FolderMoves
    private let inspections = LocalInspections()
    private let writes: LocalWrites
    private let unfinished: FreshReadings<String, Bool>

    private struct Place: Hashable {
        var path: String
        var folder: String
    }

    /// Why the terminals do not let a folder go.
    typealias Occupation = @Sendable (_ folder: String) async -> RemovalProblem?

    /// `journal` is a folder of the service, for what it is removing.
    init(
        git: GitCommand?, limits: WorktreeCreation.Limits = WorktreeCreation.Limits(), journal: PrivateFolder? = nil,
        moves: FolderMoves = FolderMoves(), writes: LocalWrites = LocalWrites()
    ) {
        self.git = git
        self.limits = limits
        self.journal = journal.map(RemovalJournal.init)
        self.moves = moves
        self.writes = writes
        unfinished = FreshReadings(queue: queue)
        places = FreshReadings(queue: queue)
        recoveries = FreshReadings(queue: queue)
        lists = FreshReadings(queue: queue)
        checks = FreshReadings(queue: queue)
    }

    var folders: Set<String> { state.withLock { $0.folders } }
    var isWorking: Bool { state.withLock { !$0.repositories.isEmpty } }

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
        return await perform { [self] in make(plan, git) }
    }

    func inspectLocalFiles(_ plan: WorktreePlan, _ number: Int, _ stop: GitCommand.Stop) async -> LocalInspections.Answer {
        await inspections.read(plan, number, stop, git: git, limits: limits)
    }

    func createWithFiles(_ plan: WorktreePlan, _ survey: LocalSurvey, _ ids: [UUID]) async -> LocalFilesOutcome {
        guard let git else { return .refused(.reviewRequired) }
        return await perform { [self] in
            do {
                let copy = LocalFileCopy(survey, try survey.select(plan, ids: ids), writes)
                let outcome = make(plan, git, copy: copy)
                return LocalFilesOutcome(outcome, phase: copy.phase, problem: copy.problem)
            } catch let problem as LocalFilesProblem { return .refused(problem) }
            catch { return .refused(.reviewRequired) }
        }
    }

    private func make(_ plan: WorktreePlan, _ git: GitCommand, copy: LocalFileCopy? = nil) -> WorktreeOutcome {
        guard let repository = WorktreeCreation.Repository(project: plan.project) else {
            return .failed(.other, leavesWorktree: false)
        }
        let key = repository.records.common
        guard state.withLock({ state in
            guard copy == nil || state.copies.count < 2, state.repositories.insert(key).inserted else { return false }
            state.copies[key] = copy?.survey.destination
            return true
        }) else { return .failed(.gitBusy, leavesWorktree: false) }
        defer {
            state.withLock {
                $0.copies[key] = nil
                $0.repositories.remove(key)
            }
        }
        var reserved: String?
        defer { if let reserved { state.withLock { _ = $0.folders.remove(reserved) } } }
        return WorktreeCreation(git: git, plan: plan, limits: limits, stop: end, copy: copy).create(in: repository) { folder in
            guard state.withLock({ $0.mayReserve(folder) && $0.folders.insert(folder).inserted }) else { return false }
            reserved = folder
            return true
        }
    }

    // MARK: Removing

    func inspect(_ folder: String, _ claim: WorktreeClaim, _ terminals: @escaping Occupation) async -> WorktreeRemoval.Look {
        guard let git else { return .blocked(.git(.other), branch: nil) }
        return await perform { [self] in removal(folder, claim, git, terminals).look() }
    }

    enum Removal: Sendable {
        case ended(RemovalOutcome)
        /// Nothing was removed, and this is how it is now.
        case changed(WorktreeRemoval.Look)
    }

    /// Only what the person confirmed.
    func remove(
        _ confirmed: WorktreeRemoval.Found, _ folder: String, _ claim: WorktreeClaim, _ terminals: @escaping Occupation
    ) async -> Removal {
        guard let git, let journal else { return .changed(.blocked(.git(.other), branch: nil)) }
        return await perform { [self] in
            let removal = removal(folder, claim, git, terminals)
            guard let key = WorktreeCreation.Repository(project: claim.project)?.records.common else { return .changed(removal.look()) }
            let id = UUID()
            guard state.withLock({ state in
                guard !state.repositories.contains(key), state.mayReserve(folder) else { return false }
                state.repositories.insert(key)
                state.leaving.insert(folder)
                state.departures.insert(id)
                return true
            }) else { return .changed(.blocked(.git(.gitBusy), branch: confirmed.branch)) }
            defer {
                state.withLock {
                    $0.repositories.remove(key)
                    $0.leaving.remove(folder)
                    $0.departures.remove(id)
                }
            }
            let look = removal.look()
            guard case .found(let found) = look, found.isSame(as: confirmed) else { return .changed(look) }
            switch removal.remove(found, as: id, journal, moves) {
            case .trashed(isWhole: true): return .ended(.removed(branch: found.branch))
            case .trashed(isWhole: false): return .ended(.trashed(branch: found.branch))
            case .changed: return .changed(removal.look())
            case .refused: return .ended(.refused)
            case .stranded(let folder): return .ended(.stranded(folder))
            }
        }
    }

    /// How long the list of the terminals waits for it, at most. What is late comes in the next one.
    private static let recoveryLimit = Duration.seconds(2)

    /// Takes back what a service before this one left halfway. The answer is what could not go back.
    func recover() async -> [StrandedFolder] {
        guard let journal else { return [] }
        return await recoveries.read(true, within: Self.recoveryLimit) { [self] in
            journal.recover(moves) { id in state.withLock { $0.departures.contains(id) } }
        } ?? []
    }

    /// Also after restarting, and for a terminal opened without a worktree claim.
    func isUnfinished(_ folder: String) async -> Bool {
        let copies = state.withLock { Array($0.copies.values) }
        for path in copies where await isInside(folder, path) != false { return true }
        return await unfinished.read(folder, within: WorktreeReader.limit) {
            guard let resolved = GitCommand.resolved(folder), case .folder(let root) = GitCommand.repository(around: resolved),
                  let record = WorktreeRecords.record(of: root), let reason = LocalGit.content(of: record + "/locked")
            else { return false }
            return reason == WorktreeCreation.copyLockReason
        } ?? true
    }

    /// Also when nobody can tell.
    func isLeaving(_ folder: String) async -> Bool {
        for leaving in state.withLock({ $0.leaving }) where await isInside(folder, leaving) != false { return true }
        return false
    }

    /// Whether a path is in a folder. `nil` when the disk does not answer.
    func isInside(_ path: String, _ folder: String) async -> Bool? {
        if FolderPlace.writtenRest(of: path, in: folder) != nil { return true }
        return await places.read(Place(path: path, folder: folder), within: WorktreeReader.limit) {
            FolderPlace.rest(of: path, in: folder) != nil
        }
    }

    private func removal(
        _ folder: String, _ claim: WorktreeClaim, _ git: GitCommand, _ terminals: @escaping Occupation
    ) -> WorktreeRemoval {
        WorktreeRemoval(git: git, folder: folder, claim: claim, limits: limits, stop: end) { folder in
            // The thread is one of `queue`, so no task waits for it.
            let ended = DispatchSemaphore(value: 0), answer = Answer()
            Task {
                let problem = await terminals(folder)
                answer.problem.withLock { $0 = problem }
                ended.signal()
            }
            ended.wait()
            return answer.problem.withLock { $0 }
        }
    }

    private final class Answer: Sendable {
        let problem = Mutex<RemovalProblem?>(nil)
    }

    private func perform<Value: Sendable>(_ work: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: work()) } }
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
