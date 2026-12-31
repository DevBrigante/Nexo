import Foundation
import NexoProtocol

/// Inspects, removes and restores local refs. All writes are made while the caller holds the repository.
struct BranchDeletion: GitWorker {
    let git: GitCommand
    let stop: GitCommand.Stop
    let history: BranchHistory

    struct Upstream: Equatable, Sendable {
        var remote: Data
        var merge: Data
    }

    struct Snapshot: Sendable {
        var request: BranchDeletionRequest
        var repositoryID: String
        var commit: String
        var integratedIn: String?
        var exclusive: Set<String>
        var upstream: Upstream
    }

    enum Result: Sendable {
        case deleted(Snapshot)
        case problem(BranchProblem)
    }

    func inspect(_ request: BranchDeletionRequest) throws(BranchProblem) -> (Snapshot, [BranchCommit]) {
        try checking {
            let repository = try repository(request.project)
            let deadline = GitCommand.Deadline(awakeFor: .seconds(30))
            let branches = try check(request, in: repository, until: deadline)
            let primary = try history.protection(branches, repository, until: deadline).primary
            let branch = try exact(request.branch, branches)
            let usable = branches.filter(\.isUsable)
            let integrated = try history.integratedIn(
                branch, primary: primary, others: usable, in: repository.top, until: deadline
            )
            let exclusive = integrated == nil
                ? try history.exclusive(branch.commit, excluding: usable.filter { !$0.isNamed(branch.name) },
                                        in: repository.top, until: deadline) : []
            guard let id = InitialBranches.identity(of: repository.records.common) else { throw BranchProblem.notRepository }
            let found = Snapshot(
                request: request, repositoryID: id, commit: branch.commit, integratedIn: integrated, exclusive: Set(exclusive),
                upstream: try upstream(branch.name, repository, until: deadline)
            )
            return (found, try subjects(exclusive.prefix(3), repository, until: deadline))
        }
    }

    func remove(
        _ seen: Snapshot, allowUnintegrated: Bool, afterRemovingWorktree: Bool, mayWrite: () -> Bool
    ) -> Result {
        do {
            return try checking {
                guard (seen.request.removingWorktree != nil) == afterRemovingWorktree else { throw BranchProblem.reviewExpired }
                if afterRemovingWorktree, seen.integratedIn == nil { throw BranchProblem.integrationRequired }
                if seen.integratedIn == nil, !allowUnintegrated { throw BranchProblem.confirmationRequired }
                let repository = try repository(seen.request.project)
                let deadline = GitCommand.Deadline(awakeFor: .seconds(30))
                var request = seen.request
                request.removingWorktree = nil
                // Use a detached administrative directory so the transaction cannot write to the real HEAD or its reflog.
                let lone = LoneRecord()
                let common = repository.records.common
                guard InitialBranches.identity(of: common) == seen.repositoryID,
                      let record = lone.path(in: common, at: seen.commit) else { throw BranchProblem.branchChanged }
                let prefix = ["--git-dir", record]
                let programs = try safePrograms(in: repository.top, prefix, until: deadline)
                let settings = programs.off + WorktreeIntegration.keeping(request.branch)
                let witness: GitCommand.BranchChange?
                if let containing = seen.integratedIn {
                    let branches = try localBranches(repository, until: deadline)
                    let target = try exact(containing, branches)
                    guard WorktreeIntegration.isOwn("refs/heads/" + containing, in: common) else { throw BranchProblem.unsafePath }
                    let held = try git.holdChecking(
                        [BranchHead(branch: containing, commit: target.commit)], record: record,
                        in: repository.top, until: deadline, .init(settings: settings, stop: stop)
                    )
                    guard case .ready(let lock) = held else { throw BranchProblem.branchChanged }
                    witness = lock
                } else {
                    witness = nil
                }
                defer { witness?.giveUp() }

                let branches = try validate(seen, request: request, in: repository, until: deadline)
                // Recheck occupancy after the potentially long history walk, just before the compare-and-delete.
                try confirmUse(request, branch: exact(request.branch, branches), repository, until: deadline)
                guard mayWrite() else { throw WorktreeProblem.interrupted }
                let answer: GitCommand.Answer
                do {
                    answer = try git.run(
                        prefix + ["update-ref", "--no-deref", "-d", "refs/heads/" + request.branch, seen.commit],
                        in: repository.top, until: deadline, limit: 64 << 10, .init(settings: settings, isWriting: true)
                    )
                } catch {
                    throw BranchProblem.unconfirmed
                }
                guard answer.code == 0 else {
                    guard (try? exact(request.branch, localBranches(repository, until: deadline)).commit) == seen.commit
                    else { throw BranchProblem.branchChanged }
                    throw answer.complaint == .busy ? BranchProblem.git(.gitBusy) : .unconfirmed
                }
                return .deleted(seen)
            }
        } catch {
            return .problem(error)
        }
    }

    /// The folder has not moved yet. An outdated branch confirmation must not authorize removing it.
    func confirmBeforeRemoval(_ seen: Snapshot, folder: String, branch: String, commit: String, project: String) throws(BranchProblem) {
        try checking {
            guard seen.request.project.utf8.elementsEqual(project.utf8), seen.request.removingWorktree == folder,
                  seen.request.branch.utf8.elementsEqual(branch.utf8), seen.commit == commit else { throw BranchProblem.branchChanged }
            guard seen.integratedIn != nil else { throw BranchProblem.integrationRequired }
            _ = try validate(seen, request: seen.request, in: repository(project), until: .init(awakeFor: .seconds(30)))
        }
    }

    func undo(_ seen: Snapshot, mayWrite: () -> Bool) -> BranchChangeOutcome {
        do {
            return try checking {
                let repository = try repository(seen.request.project), name = seen.request.branch
                let common = repository.records.common
                let deadline = GitCommand.Deadline(awakeFor: .seconds(30))
                let lone = LoneRecord()
                guard InitialBranches.identity(of: common) == seen.repositoryID,
                      let record = lone.path(in: common, at: seen.commit) else { throw BranchProblem.branchChanged }
                let prefix = ["--git-dir", record], programs = try safePrograms(in: repository.top, prefix, until: deadline)
                let branches = try localBranches(repository, until: deadline)
                if let problem = WorktreeCreation.conflict(of: name, with: branches) { throw problem }
                try confirmRefPaths(name, common)
                if GitWorktreeActivity.exists(common + "/refs/heads/" + name) { throw WorktreeProblem.branchExists }
                guard !GitCommand.hasWorktree(of: name, in: try worktreeList(repository, until: deadline)),
                      !GitWorktreeActivity.reserves(name, in: common) else { throw BranchProblem.branchInUse }
                guard try upstream(name, repository, until: deadline) == seen.upstream else { throw BranchProblem.upstreamChanged }
                guard mayWrite() else { throw WorktreeProblem.interrupted }
                let answer: GitCommand.Answer
                do {
                    answer = try git.run(
                        prefix + ["update-ref", "--no-deref", "refs/heads/" + name, seen.commit, String(repeating: "0", count: seen.commit.count)],
                        in: repository.top, until: deadline, limit: 64 << 10,
                        .init(settings: programs.off + WorktreeIntegration.keeping(name), isWriting: true)
                    )
                } catch {
                    throw BranchProblem.unconfirmed
                }
                guard answer.code == 0 else {
                    if (try? localBranches(repository, until: deadline).contains(where: { $0.isNamed(name) })) == true {
                        throw WorktreeProblem.branchExists
                    }
                    throw answer.complaint == .busy ? BranchProblem.git(.gitBusy) : .unconfirmed
                }
                return .changed(BranchHead(branch: name, commit: seen.commit))
            }
        } catch {
            return .problem(error)
        }
    }

    private func validate(
        _ seen: Snapshot, request: BranchDeletionRequest, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws -> [BranchRecord] {
        guard InitialBranches.identity(of: repository.records.common) == seen.repositoryID else { throw BranchProblem.branchChanged }
        let branches = try check(request, in: repository, until: deadline)
        let branch = try exact(request.branch, branches)
        guard branch.commit == seen.commit, try upstream(branch.name, repository, until: deadline) == seen.upstream
        else { throw BranchProblem.branchChanged }
        if let integrated = seen.integratedIn {
            let retained = try exact(integrated, branches)
            guard try history.contains(seen.commit, in: retained.commit, folder: repository.top, until: deadline)
            else { throw BranchProblem.branchChanged }
        } else {
            let others = branches.filter { $0.isUsable && !$0.isNamed(branch.name) }
            let exclusive = try history.exclusive(seen.commit, excluding: others, in: repository.top, until: deadline)
            guard seen.exclusive == Set(exclusive) else { throw BranchProblem.branchChanged }
        }
        return branches
    }

    private func check(
        _ request: BranchDeletionRequest, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws -> [BranchRecord] {
        let branches = try localBranches(repository, until: deadline)
        let branch = try exact(request.branch, branches)
        let protection = try history.protection(branches, repository, until: deadline)
        guard protection.primary != nil else { throw BranchProblem.noPrimary }
        guard !protection.protects(branch.name) else { throw BranchProblem.protectedBranch }
        try confirmRefPaths(branch.name, repository.records.common)
        try confirmUse(request, branch: branch, repository, until: deadline)
        return branches
    }

    private func confirmUse(
        _ request: BranchDeletionRequest, branch: BranchRecord, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws {
        guard !GitWorktreeActivity.reserves(branch.name, in: repository.records.common) else { throw BranchProblem.operationUnderway }
        let listed = try worktreeList(repository, until: deadline)
        guard let removing = request.removingWorktree else {
            guard !branch.isInUse, !GitCommand.hasWorktree(of: branch.name, in: listed) else { throw BranchProblem.branchInUse }
            return
        }
        let entries = GitCommand.parseWorktrees(listed)
        let occupied = entries.worktrees.filter { $0.branch?.lowercased() == branch.name.lowercased() }
        guard entries.isWhole, occupied.count == 1, let only = occupied.first,
              only.branch?.utf8.elementsEqual(branch.name.utf8) == true,
              GitCommand.isPath(removing), let folder = GitCommand.resolved(removing), GitCommand.resolved(only.path) == folder,
              folder != repository.top, case .linked = repository.records.owner(of: folder), only.creation == .done
        else { throw BranchProblem.branchInUse }
        guard let record = WorktreeRecords.record(of: folder), !GitWorktreeActivity.isOngoing(in: record)
        else { throw BranchProblem.operationUnderway }
    }

    private func exact(_ name: String, _ branches: [BranchRecord]) throws(BranchProblem) -> BranchRecord {
        guard let branch = branches.first(where: { $0.isUsable && $0.isNamed(name) }) else { throw .branchMissing }
        guard branches.count(where: { $0.name.lowercased() == name.lowercased() }) == 1 else { throw .unsafePath }
        return branch
    }

    private func confirmRefPaths(_ branch: String, _ common: String) throws(BranchProblem) {
        let ref = "refs/heads/" + branch
        guard [ref, "logs/" + ref, "packed-refs"].allSatisfy({ WorktreeIntegration.isOwn($0, in: common) })
        else { throw .unsafePath }
    }

    private func safePrograms(
        in folder: String, _ prefix: [String], until deadline: GitCommand.Deadline
    ) throws -> GitPrograms {
        let answer = try demand(prefix + GitPrograms.question, in: folder, until: deadline, limit: GitPrograms.limit)
        guard let programs = GitPrograms(answer.data), !programs.isPartialClone,
              IntegrationSettings(answer.data, target: "").keepsBranchesInFiles else { throw BranchProblem.unsafePath }
        guard !programs.isConditional else { throw WorktreeProblem.conditionalSettings }
        try confirmOff(programs, in: folder, of: prefix, until: deadline)
        return programs
    }

    /// update-ref leaves branch configuration intact. Undo never overwrites configuration added by another process.
    private func upstream(
        _ branch: String, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws -> Upstream {
        func values(_ key: String) throws -> Data {
            let answer = try ask(
                ["config", "--includes", "--null", "--get-all", "branch." + branch + "." + key],
                in: repository.top, until: deadline, limit: 64 << 10
            )
            guard answer.isYesOrNo else { throw WorktreeProblem.other }
            return answer.data
        }
        return Upstream(remote: try values("remote"), merge: try values("merge"))
    }

    private func subjects(
        _ commits: ArraySlice<String>, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws -> [BranchCommit] {
        try commits.map { commit in
            let answer = try demand(
                ["show", "-s", "--no-notes", "--no-show-signature", "--format=%ct%x00%s", commit, "--"],
                in: repository.top, until: deadline, limit: 64 << 10
            )
            let fields = answer.data.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2, let time = Int64(String(decoding: fields[0], as: UTF8.self)) else { throw WorktreeProblem.other }
            let subject = CleanName.withoutControls(String(decoding: fields[1], as: UTF8.self).trimmingCharacters(in: .newlines))
            return BranchCommit(commit: commit, subject: String(subject.prefix(300)), date: Date(timeIntervalSince1970: Double(time)))
        }
    }

    private func repository(_ project: String) throws(BranchProblem) -> WorktreeCreation.Repository {
        guard let repository = WorktreeCreation.Repository(project: project) else { throw .notRepository }
        return repository
    }

    private func checking<Value>(_ work: () throws -> Value) throws(BranchProblem) -> Value {
        do { return try work() }
        catch let problem as BranchProblem { throw problem }
        catch let problem as WorktreeProblem { throw .git(problem) }
        catch { throw .git(.other) }
    }
}
