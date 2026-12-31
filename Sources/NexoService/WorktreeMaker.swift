import Foundation
import NexoProtocol
import NexoStorage
import Synchronization

/// Everything it takes to make a worktree or to remove one, away from the queue of the terminals. Two at the same time are
/// always of different repositories, and an integration counts as one more.
final class WorktreeMaker: Sendable {
    private struct State {
        /// Where Git keeps each repository that has something changing it here, and whether that already writes. The folder
        /// somebody opened does not matter: every worktree of a repository leads to the same one.
        var repositories: [String: Bool] = [:]
        /// Nothing starts to write anymore.
        var isEnding = false
        /// Only copies reserve memory for a selected file. Plain creation and removal have no such limit.
        var copies: [String: String] = [:]
        /// Of the ones with something being written.
        var folders: Set<String> = []
        /// Of the ones on their way out, or back. Nothing opens there.
        var leaving: [UUID: [String]] = [:]
        /// The ones in the journal that somebody here has in hand.
        var departures: Set<UUID> = []
        /// The ones that a service before this one left halfway, and that nobody here took back yet. Their places wait closed.
        var pending: Set<UUID> = []
        /// The ones in hand that are not a removal. A removal waits for the shells on their way, and these do not.
        var returning: Set<UUID> = []
        /// The ones that nobody could put back, as last seen.
        var stranded: [UUID: StrandedFolder] = [:]
        /// The ones that the person does not want to hear of anymore.
        var dismissed: Set<UUID> = []

        /// Whoever gets it takes it out of `repositories` in the end.
        mutating func hold(_ common: String) -> Bool {
            guard repositories[common] == nil else { return false }
            repositories[common] = false
            return true
        }

        /// With where it waits, which is as closed as its place. Whoever gets it calls `letGo` in the end.
        mutating func take(_ id: UUID, _ places: [String], of common: String, isRemoval: Bool = false) -> Bool {
            guard !departures.contains(id), places.allSatisfy({ mayReserve($0, for: id) }), hold(common) else { return false }
            leaving[id] = places
            departures.insert(id)
            if !isRemoval { returning.insert(id) }
            return true
        }

        mutating func letGo(_ id: UUID, of common: String) {
            repositories[common] = nil
            if !pending.contains(id) { leaving[id] = nil }
            departures.remove(id)
            returning.remove(id)
        }

        /// Closes the places of all of them, before anyone waits for the first. One that nobody could take back is not closed:
        /// it may stay so forever. `left` is all that the journal has.
        mutating func wait(for left: [Departure]) {
            for id in pending.subtracting(left.map(\.id)) { settle(id) }
            for departure in left where departure.isValid && stranded[departure.id] == nil && !dismissed.contains(departure.id)
                && !departures.contains(departure.id) {
                pending.insert(departure.id)
                leaving[departure.id] = departure.places
            }
        }

        /// It is known how this one ended.
        mutating func settle(_ id: UUID) {
            pending.remove(id)
            if !departures.contains(id) { leaving[id] = nil }
        }

        /// Only by how they are written.
        func isLeaving(_ path: String) -> Bool { leaving.values.joined().contains { Self.has($0, path) } }

        /// The same, for a shell that was already on its way.
        func isReturning(_ path: String) -> Bool {
            leaving.contains { id, places in
                (pending.contains(id) || returning.contains(id)) && places.contains { Self.has($0, path) }
            }
        }

        /// Not when another one has it, is inside it or has it inside, also of another repository. Two that wait may be of the
        /// same place, and neither waits for the other.
        func mayReserve(_ folder: String, for id: UUID? = nil) -> Bool {
            let isPending = id.map(pending.contains) ?? false
            return !folders.contains { Self.overlap($0, folder) } && !leaving.contains { other, places in
                other != id && (!isPending || departures.contains(other)) && places.contains { Self.overlap($0, folder) }
            }
        }

        /// The disk of a Mac does not tell `Feat` from `feat`.
        private static func has(_ folder: String, _ path: String) -> Bool {
            GitCommand.parts(path.lowercased()).starts(with: GitCommand.parts(folder.lowercased()))
        }

        private static func overlap(_ one: String, _ other: String) -> Bool { has(one, other) || has(other, one) }
    }

    private let git: GitCommand?
    private let limits: WorktreeCreation.Limits
    private let end = GitCommand.Stop()
    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "nexo.creation", attributes: .concurrent)
    /// One at a time: each may read a whole folder, and one that a disk holds would hold a thread for every question.
    private let looks = DispatchQueue(label: "nexo.removal.look")
    private let lists: FreshReadings<String, BranchReport>
    private let checks: FreshReadings<WorktreePlan, WorktreeCheck>
    private let places: FreshReadings<Place, Bool>
    private let resolutions: FreshReadings<String, String>
    private let recoveries: FreshReadings<Bool, Bool>
    private let dismissals: FreshReadings<UUID, Bool>
    private let uses: FreshReadings<String, Bool?>
    /// Without it, nothing is removed.
    private let journal: RemovalJournal?
    private let initialBranches: InitialBranches
    private let moves: FolderMoves
    private let programs: @Sendable () -> Set<String>?
    private let inspections = LocalInspections()
    // A speculative count never takes a place from a list the person has asked for.
    private let counts = LocalInspections(queue: DispatchQueue(label: "nexo.local-files.count"))
    private let writes: LocalWrites
    private let unfinished: FreshReadings<String, Bool>

    private struct Place: Hashable {
        var path: String
        var folder: String
    }

    /// Why the terminals do not let a folder go.
    typealias Occupation = @Sendable (_ folder: String) async -> RemovalProblem?

    /// `journal` is a folder of the service, for what it is removing. What is halfway there is closed from the start, before
    /// anybody asks for anything. `programs` tells where the ones of the person are that are
    /// in no terminal.
    init(
        git: GitCommand?, limits: WorktreeCreation.Limits = WorktreeCreation.Limits(), journal: PrivateFolder? = nil,
        moves: FolderMoves = FolderMoves(), writes: LocalWrites = LocalWrites(), branchStore: PrivateFolder? = nil,
        programs: @escaping @Sendable () -> Set<String>? = RunningPrograms.folders
    ) {
        self.git = git
        self.limits = limits
        self.journal = journal.map(RemovalJournal.init)
        initialBranches = InitialBranches(folder: branchStore)
        self.moves = moves
        self.programs = programs
        self.writes = writes
        unfinished = FreshReadings(queue: queue)
        places = FreshReadings(queue: queue)
        resolutions = FreshReadings(queue: queue)
        recoveries = FreshReadings(queue: queue)
        dismissals = FreshReadings(queue: queue)
        uses = FreshReadings(queue: queue)
        lists = FreshReadings(queue: queue)
        checks = FreshReadings(queue: queue)
        if let left = self.journal?.departures(moves) { state.withLock { $0.wait(for: left) } }
    }

    var folders: Set<String> { state.withLock { $0.folders } }
    var pendingCounts: Int { counts.count }
    var isWorking: Bool { state.withLock { !$0.repositories.isEmpty } }
    /// Something is being written, whatever it is, and the service has to wait for it.
    var isWriting: Bool { state.withLock { $0.repositories.values.contains(true) } }

    /// Nobody makes a worktree in this repository, nor changes it in any other way here, while `work` goes on. `nil` when
    /// somebody already does. `common` is where Git keeps it.
    func holding<Value>(_ common: String, _ work: () -> Value) -> Value? {
        guard state.withLock({ $0.hold(common) }) else { return nil }
        defer { state.withLock { $0.repositories[common] = nil } }
        return work()
    }

    /// Whoever holds the repository asks right before the first thing it writes. False once the service is ending. Otherwise
    /// the service waits until the repository is free again.
    func startWriting(in common: String) -> Bool {
        state.withLock { state in
            guard !state.isEnding, state.repositories[common] != nil else { return false }
            state.repositories[common] = true
            return true
        }
    }

    /// For good. What is being made stays as it is, and is `unfinished`.
    func stop() {
        state.withLock { $0.isEnding = true }
        end.ask()
    }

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
        return await perform { [self] _ in make(plan, git) }
    }

    func countLocalFiles(project: String, branch: String, stop: GitCommand.Stop) async -> LocalFileCountReport {
        await counts.count(project: project, branch: branch, stop: stop, git: git, limit: limits.contents)
    }

    func inspectLocalFiles(_ plan: WorktreePlan, _ number: Int, _ stop: GitCommand.Stop) async -> LocalInspections.Answer {
        await inspections.read(plan, number, stop, git: git, limits: limits)
    }

    func createWithFiles(_ plan: WorktreePlan, _ survey: LocalSurvey, _ ids: [UUID]) async -> LocalFilesOutcome {
        guard let git else { return .refused(.reviewRequired) }
        return await perform { [self] _ in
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
            guard copy == nil || state.copies.count < 2, state.hold(key) else { return false }
            state.copies[key] = copy?.survey.destination
            return true
        }) else { return .failed(.gitBusy, leavesWorktree: false) }
        defer {
            state.withLock {
                $0.copies[key] = nil
                $0.repositories[key] = nil
            }
        }
        var reserved: String?
        defer { if let reserved { state.withLock { _ = $0.folders.remove(reserved) } } }
        let creation = WorktreeCreation(git: git, plan: plan, limits: limits, stop: end, copy: copy) { [self] in startWriting(in: key) }
        return creation.create(in: repository) { folder in
            guard state.withLock({ $0.mayReserve(folder) && $0.folders.insert(folder).inserted }) else { return false }
            reserved = folder
            return true
        }
    }

    // MARK: Local branches

    func rememberInitialBranch(of project: String, from report: WorktreeReport) async {
        guard case .repository(let worktrees, _) = report,
              let current = worktrees.first(where: { $0.isCurrent && $0.folder == .ready }) else { return }
        await perform(orElse: (), within: WorktreeReader.limit) { [initialBranches] _ in
            guard let repository = WorktreeCreation.Repository(project: project),
                  GitCommand.resolved(current.path) == repository.top,
                  let head = LocalGit.content(of: repository.records.own + "/HEAD"),
                  head.utf8.elementsEqual((current.branch.map { "ref: refs/heads/" + $0 } ?? current.commit).utf8)
            else { return }
            initialBranches.remember(current.branch, in: repository.records.common)
        }
    }

    func branchOverview(_ project: String) async -> BranchOverview? {
        guard let git else { return nil }
        return await perform { [self] _ in
            guard let repository = WorktreeCreation.Repository(project: project) else { return nil }
            return branchHistory(git).overview(repository, until: .init(awakeFor: limits.check))
        }
    }

    func changeBranch(
        _ plan: BranchChangePlan, writing: Bool, allowRunningProgram: Bool = false,
        runningPrograms: @escaping @Sendable () -> [BranchCheckout.RunningProgram]
    ) async -> BranchChangeOutcome {
        guard let git else { return .problem(.git(.other)) }
        return await perform { [self] _ in
            guard let repository = WorktreeCreation.Repository(project: plan.worktree.project) else { return .problem(.notRepository) }
            let work = BranchCheckout(git: git, stop: end, history: branchHistory(git), plan: plan) {
                // As in a removal: when macOS does not tell, there may be one here.
                let others = self.programs()?.map { BranchCheckout.RunningProgram(folder: $0, name: nil) as BranchCheckout.RunningProgram? }
                return runningPrograms() + (others ?? [nil])
            }
            let key = repository.records.common
            return holding(key) {
                work.run(in: repository, writing: writing, allowRunningProgram: allowRunningProgram) { startWriting(in: key) }
            } ?? .problem(.git(.gitBusy))
        }
    }

    typealias BranchInspection = Result<(BranchDeletion.Snapshot, [BranchCommit]), BranchProblem>

    func inspectBranchDeletion(_ request: BranchDeletionRequest) async -> BranchInspection {
        guard let git else { return .failure(.git(.other)) }
        return await perform { [self] _ in
            do { return .success(try branchDeletion(git).inspect(request)) }
            catch let error as BranchProblem { return .failure(error) }
            catch { return .failure(.git(.other)) }
        }
    }

    func deleteBranch(_ seen: BranchDeletion.Snapshot, allowUnintegrated: Bool) async -> BranchDeletion.Result {
        guard let git else { return .problem(.git(.other)) }
        return await perform { [self] _ in
            guard let key = WorktreeCreation.Repository(project: seen.request.project)?.records.common else { return .problem(.notRepository) }
            return holding(key) {
                branchDeletion(git).remove(seen, allowUnintegrated: allowUnintegrated, afterRemovingWorktree: false) { startWriting(in: key) }
            } ?? .problem(.git(.gitBusy))
        }
    }

    func undoBranchDeletion(_ seen: BranchDeletion.Snapshot) async -> BranchChangeOutcome {
        guard let git else { return .problem(.git(.other)) }
        return await perform { [self] _ in
            guard let key = WorktreeCreation.Repository(project: seen.request.project)?.records.common else { return .problem(.notRepository) }
            return holding(key) {
                branchDeletion(git).undo(seen) { startWriting(in: key) }
            } ?? .problem(.git(.gitBusy))
        }
    }

    private func branchHistory(_ git: GitCommand) -> BranchHistory {
        BranchHistory(git: git, stop: end, initial: initialBranches)
    }

    private func branchDeletion(_ git: GitCommand) -> BranchDeletion {
        BranchDeletion(git: git, stop: end, history: branchHistory(git))
    }

    // MARK: Removing

    func inspect(_ folder: String, _ claim: WorktreeClaim, _ terminals: @escaping Occupation) async -> WorktreeRemoval.Look {
        guard let git else { return .blocked(.git(.other), branch: nil) }
        let late = WorktreeRemoval.Look.blocked(.git(.tooSlow), branch: nil)
        return await perform(on: looks, orElse: late) { [self] _ in removal(folder, claim, git, terminals).look() }
    }

    enum Removal: Sendable {
        case ended(RemovalOutcome)
        case withBranch(RemovalOutcome, BranchDeletion.Result)
        /// Nothing was removed, and this is how it is now.
        case changed(WorktreeRemoval.Look)
    }

    /// Only what the person confirmed.
    func remove(
        _ confirmed: WorktreeRemoval.Found, _ folder: String, _ claim: WorktreeClaim, _ terminals: @escaping Occupation,
        deleting branch: BranchDeletion.Snapshot? = nil
    ) async -> Removal {
        guard let git, let journal else { return .changed(.blocked(.git(.other), branch: nil)) }
        let late = Removal.changed(.blocked(.git(.tooSlow), branch: confirmed.branch))
        return await perform(orElse: late) { [self] reply in
            let removal = removal(folder, claim, git, terminals)
            guard let key = WorktreeCreation.Repository(project: claim.project)?.records.common else { return .changed(removal.look()) }
            let id = UUID(), places = Departure.places(of: folder, id)
            guard state.withLock({ $0.take(id, places, of: key, isRemoval: true) })
            else { return .changed(.blocked(.git(.gitBusy), branch: confirmed.branch)) }
            defer { state.withLock { $0.letGo(id, of: key) } }
            let look = removal.look()
            guard case .found(let found) = look, found.isSame(as: confirmed) else { return .changed(look) }
            if let branch {
                do throws(BranchProblem) {
                    try branchDeletion(git).confirmBeforeRemoval(
                        branch, folder: folder, branch: found.branch, commit: found.commit, project: claim.project
                    )
                } catch {
                    return .withBranch(.refused, .problem(error))
                }
            }
            // From here on the answer is what happened, however long it takes.
            guard reply.hold() else { return late }
            guard startWriting(in: key) else { return .changed(.blocked(.git(.interrupted), branch: confirmed.branch)) }
            switch removal.remove(found, as: id, journal, moves) {
            case .trashed(isWhole: true):
                let outcome = RemovalOutcome.removed(branch: found.branch)
                guard let branch else { return .ended(outcome) }
                let deletion = branchDeletion(git).remove(branch, allowUnintegrated: false, afterRemovingWorktree: true) { true }
                return .withBranch(outcome, deletion)
            case .trashed(isWhole: false):
                let outcome = RemovalOutcome.trashed(branch: found.branch)
                return branch == nil ? .ended(outcome) : .withBranch(outcome, .problem(.worktreeChanged))
            case .changed: return .changed(removal.look())
            case .refused: return .ended(.refused)
            case .stranded(let folder):
                state.withLock { $0.stranded[id] = folder }
                return .ended(.stranded(folder))
            }
        }
    }

    /// How long the list of the terminals waits for it, at most. What is late comes in the next one.
    private static let recoveryLimit = Duration.seconds(2)

    /// Takes back what a service before this one left halfway. The answer is what could not go back, as last seen when the disk
    /// or Git take too long.
    func recover() async -> [StrandedFolder] {
        guard let journal else { return [] }
        _ = await recoveries.read(true, within: Self.recoveryLimit) { [self] in
            recover(journal)
            return true
        }
        return state.withLock { $0.stranded.sorted { $0.key.uuidString < $1.key.uuidString }.map(\.value) }
    }

    private func recover(_ journal: RemovalJournal) {
        guard let departures = journal.departures(moves) else { return }
        let left = Set(departures.map(\.id))
        state.withLock { state in
            // Somebody took these away from the journal.
            state.stranded = state.stranded.filter { left.contains($0.key) }
            state.wait(for: departures)
        }
        for departure in departures {
            let id = departure.id, key = Self.repository(ofRecord: departure.record), places = departure.places
            // One that is of this service is not halfway, and a repository that is busy gets it back next time.
            guard state.withLock({ !$0.dismissed.contains(id) && $0.take(id, places, of: key) }) else { continue }
            defer { state.withLock { $0.letGo(id, of: key) } }
            // Of this service, and over since the journal was read.
            guard journal.has(id) else {
                state.withLock { $0.settle(id) }
                continue
            }
            // And it may have written more of it.
            guard let departure = journal.departure(id, moves) else { continue }
            // The next service finds it where it is.
            guard startWriting(in: key) else { return }
            let recovery = departure.recover(answers)
            if recovery == .over { journal.remove(id) }
            if recovery == .invalid { journal.setAside(id) }
            if case .stranded(.some) = recovery, departure.isGoingToTrash {
                // macOS did not take it.
                departure.isGoingToTrash = false
                journal.write(departure)
            }
            state.withLock { state in
                state.settle(id)
                guard case .stranded(let place) = recovery, !state.dismissed.contains(id) else {
                    state.stranded[id] = nil
                    return
                }
                state.stranded[id] = departure.stranded(at: place)
            }
        }
    }

    /// As `WorktreeRecords.common`.
    private static func repository(ofRecord record: String) -> String {
        "/" + GitCommand.parts(record).dropLast(2).joined(separator: "/")
    }

    private struct Asker: GitWorker {
        let git: GitCommand
        let stop: GitCommand.Stop
    }

    /// Whether Git takes a folder for a worktree again, with its index and its branch.
    private func answers(_ folder: String) -> Bool {
        guard let git else { return false }
        let asker = Asker(git: git, stop: end), deadline = GitCommand.Deadline(awakeFor: limits.contents)
        do throws(WorktreeProblem) {
            let programs = try asker.programs(in: folder, until: deadline)
            try asker.demand(
                ["status", "--porcelain", "-z", "--untracked-files=no", "--ignore-submodules=all"], in: folder, until: deadline,
                limit: 64 << 20, settings: programs.off
            )
            return true
        } catch {
            return false
        }
    }

    /// The person knows of this one, and there is nothing else to do about it. One that still waits where Nexo put it stays in
    /// the journal: nobody else knows of it. False when the journal still has it, or may have, as with a repository that is busy,
    /// and before anybody tried to take it back.
    func dismiss(_ id: UUID) async -> Bool {
        guard let journal else { return true }
        return await dismissals.read(id, within: WorktreeReader.limit) { [self] in
            guard state.withLock({ !$0.isEnding && !$0.departures.contains(id) && !$0.pending.contains(id) }) else { return false }
            if let departure = journal.departures(moves)?.first(where: { $0.id == id }) {
                let key = Self.repository(ofRecord: departure.record), places = departure.places
                guard state.withLock({ $0.take(id, places, of: key) }) else { return false }
                defer { state.withLock { $0.letGo(id, of: key) } }
                guard startWriting(in: key), departure.dismiss(), journal.remove(id) else { return false }
            } else if journal.has(id) {
                return false
            }
            state.withLock { state in
                state.dismissed.insert(id)
                state.stranded[id] = nil
            }
            return true
        } ?? false
    }

    /// Whether a program of the person that is in no terminal is in a folder. `nil` when nobody can tell.
    func isInUse(_ folder: String) async -> Bool? {
        await uses.read(folder, within: WorktreeReader.limit) { [programs] in
            guard let name = RunningPrograms.name(of: folder), let folders = programs() else { return nil }
            return folders.contains { FolderPlace.writtenRest(of: $0, in: name) != nil }
        } ?? nil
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

    /// A folder that is not leaving, with where it really is. Whoever opens something there after waiting for anything else asks
    /// `isStillFree` in the same turn: another one may be on its way back meanwhile.
    struct FreePlace: Sendable {
        fileprivate let paths: Set<String>
    }

    /// `nil` also when nobody can tell. Only the disk of `folder` is asked: the one of what leaves may be what holds it, and
    /// whoever opens something else does not wait for that.
    func freePlace(of folder: String) async -> FreePlace? {
        guard !state.withLock({ $0.isLeaving(folder) }),
              let place = await resolutions.read(folder, within: WorktreeReader.limit, { FolderPlace.resolved(folder) })
        else { return nil }
        return state.withLock { $0.isLeaving(folder) || $0.isLeaving(place) } ? nil : FreePlace(paths: [folder, place])
    }

    func isStillFree(_ place: FreePlace) -> Bool { state.withLock { state in !place.paths.contains(where: state.isReturning) } }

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
            // The thread is not one of the tasks, so none of them waits for it.
            let ended = DispatchSemaphore(value: 0), answer = Answer()
            Task {
                let problem = await terminals(folder)
                answer.problem.withLock { $0 = problem }
                ended.signal()
            }
            guard ended.wait(timeout: .now() + Self.terminalsLimit) == .success else { return .terminalsUnknown }
            return answer.problem.withLock { $0 }
        }
    }

    /// They have limits of their own, a little shorter.
    private static let terminalsLimit = DispatchTimeInterval.seconds(60)

    private final class Answer: Sendable {
        let problem = Mutex<RemovalProblem?>(nil)
    }

    /// Whoever asks gets one answer: of the work, or that it is late.
    private final class Reply<Value: Sendable>: Sendable {
        private struct State {
            var asking: CheckedContinuation<Value, Never>?
            var isHeld = false
        }

        private let state: Mutex<State>

        init(_ asking: CheckedContinuation<Value, Never>) { state = Mutex(State(asking: asking)) }

        /// False when nobody waits anymore. Otherwise only the work answers from here on.
        func hold() -> Bool {
            state.withLock { state in
                state.isHeld = true
                return state.asking != nil
            }
        }

        var isOver: Bool { state.withLock { $0.asking == nil } }

        func send(_ value: Value, isLate: Bool = false) {
            let asking = state.withLock { state -> CheckedContinuation<Value, Never>? in
                guard !isLate || !state.isHeld else { return nil }
                defer { state.asking = nil }
                return state.asking
            }
            asking?.resume(returning: value)
        }
    }

    /// With `late`, that is the answer after the limit of a removal, and work that did not start by then never does.
    private func perform<Value: Sendable>(
        on queue: DispatchQueue? = nil, orElse late: Value? = nil, within limit: Duration? = nil,
        _ work: @escaping @Sendable (Reply<Value>) -> Value
    ) async -> Value {
        var timer: Task<Void, Never>?
        let value = await withCheckedContinuation { asking in
            let reply = Reply<Value>(asking)
            if let late {
                timer = Task { [limit = limit ?? limits.removal] in
                    try? await Task.sleep(for: limit, clock: .suspending)
                    reply.send(late, isLate: true)
                }
            }
            (queue ?? self.queue).async { if !reply.isOver { reply.send(work(reply)) } }
        }
        timer?.cancel()
        return value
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
