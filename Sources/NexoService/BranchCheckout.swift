import Foundation
import NexoProtocol

/// Changes the branch of a registered worktree. Inspection and execution share the same checks.
struct BranchCheckout: GitWorker {
    let git: GitCommand
    let stop: GitCommand.Stop
    let history: BranchHistory
    let plan: BranchChangePlan
    /// With a `nil`, there may be others that nobody can tell.
    var runningPrograms: () -> [RunningProgram?] = { [] }

    struct RunningProgram: Sendable {
        var folder: String
        var name: String?
    }

    private struct Prepared {
        var end: WorktreeIntegration.End
        var head: BranchHead
        var base: BranchHead
        var name: String
        var isCreation: Bool
        var changesBase: Bool
        var changes: [TreeChange]
        /// What the index lists. A refused checkout may write the same list again.
        var entries: Data
        var tracked: Int
        var untracked: Int
    }

    func run(
        in repository: WorktreeCreation.Repository, writing: Bool, allowRunningProgram: Bool, mayWrite: () -> Bool
    ) -> BranchChangeOutcome {
        let deadline = GitCommand.Deadline(awakeFor: .seconds(60))
        do {
            let seen = try prepare(in: repository, until: deadline)
            if !writing {
                try confirmProgram(seen, in: repository, allow: false)
                return .ready(tracked: seen.tracked, untracked: seen.untracked)
            }
            // Stand clear of the checkout's HEAD lock. These locks only verify the source and the base refs.
            let lone = LoneRecord()
            let common = repository.records.common
            guard let record = lone.path(in: common, at: seen.head.commit) else { throw BranchProblem.unsafePath }
            var heads = [seen.head]
            if !Self.same(seen.head, seen.base) { heads.append(seen.base) }
            let held = try git.holdChecking(
                heads, record: record, in: repository.top, until: deadline,
                .init(settings: seen.end.settings + WorktreeIntegration.keeping(seen.name), stop: stop)
            )
            let hold: GitCommand.BranchChange
            switch held {
            case .ready(let change): hold = change
            case .refused(let answer): throw answer.branchProblem ?? .branchChanged
            }
            defer { hold.giveUp() }

            let ready = try prepare(in: repository, until: deadline, filesAlreadyChecked: seen)
            try confirmFree(ready, until: deadline)
            try confirmStillReady(ready, in: repository, until: deadline)
            try confirmProgram(ready, in: repository, allow: allowRunningProgram)
            guard mayWrite() else { throw BranchProblem.git(.interrupted) }
            return checkout(ready, in: repository, until: .init(awakeFor: .seconds(600)))
        } catch let problem as BranchProblem {
            return .problem(problem)
        } catch let problem as WorktreeProblem {
            return .problem(.git(problem))
        } catch let failure as GitCommand.Failure {
            return .problem(BranchProblem(failure))
        } catch let refusal as WorktreeIntegration.Refusal {
            return .problem(Self.problem(refusal))
        } catch {
            return .problem(.git(.other))
        }
    }

    private func prepare(
        in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline, filesAlreadyChecked: Prepared? = nil
    ) throws -> Prepared {
        guard GitCommand.isPath(plan.folder), let folder = GitCommand.resolved(plan.folder),
              GitCommand.isWorktree(folder, plan.worktree), !WorktreeCreation.hasLink(in: folder, to: ".git")
        else { throw BranchProblem.worktreeChanged }
        let branches = try localBranches(repository, until: deadline)
        let name: String, requestedBase: BranchHead?, isCreation: Bool
        switch plan.change {
        case .switchTo(let target):
            guard let branch = target.branch else { throw BranchProblem.branchMissing }
            (name, requestedBase, isCreation) = (branch, target, false)
        case .create(let branch, let base):
            (name, requestedBase, isCreation) = (branch, base, true)
        }
        try validate(name, new: isCreation, in: repository, until: deadline)
        if isCreation, let problem = WorktreeCreation.conflict(of: name, with: branches) { throw problem }

        let integration = WorktreeIntegration(
            git: git, plan: WorktreeIntegrationPlan(
                project: plan.worktree.project, sourcePath: folder, sourceBranch: "", targetBranch: name,
                expectedSourceCommit: plan.expectedHead.commit, expectedTargetCommit: plan.expectedHead.commit
            ), stop: stop, busyFolders: { [] }, mayWrite: { false }
        )
        let common = repository.records.common
        try integration.confirmPlaces(common)
        let reference = "refs/heads/" + name
        guard WorktreeIntegration.isOwn(reference, in: common) else { throw BranchProblem.unsafePath }
        if isCreation {
            // A broken or symbolic ref can be absent from the branch list.
            guard WorktreeCreation.links(ofFile: common + "/" + reference) == 0, try ask(
                ["symbolic-ref", "--quiet", reference], in: repository.top, until: deadline,
                settings: WorktreeIntegration.keeping(name)
            ).code == 1 else { throw WorktreeProblem.branchExists }
            // What was left of another branch with this name would silently tie the new one to the server.
            guard try !branchSettings(name, repository, until: deadline).contains(where: \.isTracking)
            else { throw BranchProblem.upstreamChanged }
        }
        let end = try integration.end(plan.expectedHead.commit, folder, repository, missing: .targetMissing, until: deadline)
        guard let headVersion = end.head, end.rules.keepsBranchesInFiles,
              ["HEAD", "ORIG_HEAD", "index", "logs/HEAD", "logs/ORIG_HEAD"].allSatisfy({ WorktreeIntegration.isOwn($0, in: end.record) })
        else { throw BranchProblem.unsafePath }
        try confirmNoLocks(end, newBranch: isCreation ? common + "/" + reference : nil)

        let head = try readHead(end, until: deadline, stop: stop)
        guard Self.same(head, plan.expectedHead) else { throw BranchProblem.worktreeChanged }
        let base = requestedBase ?? head
        for selected in [head, base] {
            if let branch = selected.branch {
                let found = try exact(branch, among: branches)
                guard found.commit == selected.commit else { throw BranchProblem.branchChanged }
                guard WorktreeIntegration.isOwn("refs/heads/" + branch, in: common) else { throw BranchProblem.unsafePath }
            } else if !Self.same(head, selected) { throw BranchProblem.branchMissing }
        }
        guard !GitWorktreeActivity.isOngoing(in: end.record) else { throw BranchProblem.operationUnderway }
        let listed = try worktreeList(repository, until: deadline)
        let local = GitCommand.parseWorktrees(listed).worktrees.first {
            $0.commit == head.commit && GitCommand.resolved($0.path) == folder
        }
        guard let local, local.creation == .done, Self.same(head, BranchHead(branch: local.branch, commit: local.commit))
        else { throw BranchProblem.worktreeChanged }
        if !isCreation {
            guard !Self.same(head, base) else { throw BranchProblem.sameBranch }
            guard !GitCommand.hasWorktree(of: name, in: listed),
                  !GitWorktreeActivity.reserves(name, in: common) else { throw BranchProblem.branchInUse }
            let resolved = try ask(
                end.prefix + ["rev-parse", "--symbolic-full-name", "--verify", "--end-of-options", name],
                in: end.place, until: deadline,
                settings: end.settings + WorktreeIntegration.keeping(name) + [(name: "core.warnAmbiguousRefs", value: "true")]
            )
            guard resolved.code == 0 else { throw BranchProblem.branchChanged }
            guard resolved.data.elementsEqual((reference + "\n").utf8) else { throw BranchProblem.ambiguousBranchName }
        }
        let changesBase = !isCreation || !Self.same(head, base)
        if changesBase, head.branch == nil {
            let left = try history.exclusive(head.commit, excluding: branches.filter(\.isUsable), in: folder, until: deadline)
            guard left.isEmpty else { throw BranchProblem.detachedCommits(left.count) }
        }
        guard !end.rules.isSparse, try integration.showsEverything(end, until: deadline) else { throw BranchProblem.sparseCheckout }

        let changes: [TreeChange]
        if let previous = filesAlreadyChecked {
            guard previous.end.record == end.record, previous.end.identity == end.identity, previous.end.head == headVersion,
                  previous.end.settings.map({ $0.name + "=" + $0.value }).sorted() == end.settings.map({ $0.name + "=" + $0.value }).sorted()
            else { throw BranchProblem.worktreeChanged }
            changes = previous.changes
        } else {
            changes = try integration.changes(from: head.commit, to: base.commit, end, until: deadline)
        }
        let touched = Set(changes.map(\.path))
        if !touched.isEmpty {
            guard !end.rules.hasMovingAttributes else { throw BranchProblem.git(.needsPrograms) }
            try checkTrees([head.commit, base.commit], touching: touched, integration, end, until: deadline)
        }
        let entries = try checkIndex(end, touching: touched, until: deadline)
        let (tracked, untracked) = try changesInFolder(end, until: deadline, stop: stop)
        if changesBase {
            if tracked > 0 { throw BranchProblem.changes(tracked: tracked, untracked: untracked) }
            if untracked > 0 { throw BranchProblem.untrackedFiles(untracked) }
        }
        let prepared = Prepared(
            end: end, head: head, base: base, name: name, isCreation: isCreation, changesBase: changesBase,
            changes: changes, entries: entries, tracked: tracked, untracked: untracked
        )
        if filesAlreadyChecked == nil { try confirmFree(prepared, until: deadline) }
        return prepared
    }

    private func validate(
        _ name: String, new: Bool, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws {
        if new, name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw WorktreeProblem.blankName }
        guard !name.isEmpty, name.utf8.first != UInt8(ascii: "-"),
              !GitCommand.hasControls(name), (!new || GitCommand.mayName(name)) else { throw WorktreeProblem.invalidName }
        let checked = try ask(
            ["check-ref-format", "--branch", name], in: repository.top, until: deadline, settings: WorktreeIntegration.keeping(name)
        )
        guard checked.code == 0, checked.data.elementsEqual((name + "\n").utf8) else { throw WorktreeProblem.invalidName }
    }

    private func exact(_ name: String, among branches: [BranchRecord]) throws(BranchProblem) -> BranchRecord {
        guard let branch = branches.first(where: { $0.isUsable && $0.isNamed(name) }) else { throw .branchMissing }
        guard branches.count(where: { $0.name.lowercased() == name.lowercased() }) == 1 else { throw .unsafePath }
        return branch
    }

    private func readHead(_ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline, stop: GitCommand.Stop?) throws -> BranchHead {
        let symbolic = try git.run(
            end.prefix + ["symbolic-ref", "--no-recurse", "--quiet", "HEAD"], in: end.place, until: deadline,
            limit: 4096, .init(settings: end.settings, stop: stop)
        )
        guard symbolic.isYesOrNo else { throw BranchProblem.worktreeChanged }
        let answer = try git.run(
            end.prefix + ["rev-parse", "--verify", "HEAD^{commit}"], in: end.place, until: deadline,
            limit: 4096, .init(settings: end.settings, stop: stop)
        )
        let commit = answer.text.trimmingCharacters(in: .newlines)
        guard answer.code == 0, GitCommand.isCommit(commit) else { throw BranchProblem.worktreeChanged }
        if symbolic.code == 1 { return BranchHead(branch: nil, commit: commit) }
        let ref = symbolic.text.trimmingCharacters(in: .newlines)
        guard let name = LocalGit.branchName(ofReference: ref), ref.utf8.elementsEqual(("refs/heads/" + name).utf8) else {
            throw BranchProblem.unsafePath
        }
        return BranchHead(branch: name, commit: commit)
    }

    private static func same(_ left: BranchHead, _ right: BranchHead) -> Bool {
        left.commit == right.commit && (left.branch.map { right.branch?.utf8.elementsEqual($0.utf8) == true } ?? (right.branch == nil))
    }

    private func checkTrees(
        _ commits: [String], touching paths: Set<Data>, _ integration: WorktreeIntegration,
        _ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline
    ) throws {
        try integration.inScratch(end) { scratch throws(WorktreeIntegration.Refusal) in
            for commit in Set(commits) {
                let files = try integration.demand(
                    ["ls-tree", "-rz", commit], at: scratch.end, until: deadline, limit: WorktreeIntegration.metadataLimit
                )
                guard !files.data.split(separator: 0).contains(where: { $0.starts(with: "160000 ".utf8) })
                else { throw .problem(.targetPartial) }
                guard try integration.files(IntegrationSettings.filtered, of: commit, scratch, until: deadline).isDisjoint(with: paths)
                else { throw .problem(.needsPrograms) }
            }
        }
    }

    private func indexEntries(_ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline) throws(BranchProblem) -> Data {
        try gitAt(["ls-files", "--stage", "-z"], end, until: deadline)
    }

    private func checkIndex(
        _ end: WorktreeIntegration.End, touching paths: Set<Data>, until deadline: GitCommand.Deadline
    ) throws -> Data {
        let entries = try indexEntries(end, until: deadline)
        for row in entries.split(separator: 0) {
            if row.starts(with: "160000 ".utf8) { throw BranchProblem.submodule }
            guard row.prefix(while: { $0 != 9 }).last == UInt8(ascii: "0") else { throw BranchProblem.operationUnderway }
        }
        if !paths.isEmpty {
            let filtered = try gitAt(["ls-files", "-z", "--"] + IntegrationSettings.filtered, end, until: deadline)
            guard paths.isDisjoint(with: filtered.split(separator: 0)) else { throw BranchProblem.git(.needsPrograms) }
        }
        return entries
    }

    private func changesInFolder(
        _ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline, stop: GitCommand.Stop? = nil
    ) throws -> (tracked: Int, untracked: Int) {
        let status = try git.run(
            end.prefix + ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames", "--ignore-submodules=none"],
            in: end.place, until: deadline, limit: WorktreeIntegration.metadataLimit, .init(settings: end.settings, stop: stop)
        )
        guard status.code == 0 else { throw status.branchProblem ?? .git(.other) }
        let entries = status.data.split(separator: 0)
        let untracked = entries.count { $0.starts(with: "?? ".utf8) }
        return (entries.count - untracked, untracked)
    }

    private func confirmProgram(
        _ ready: Prepared, in repository: WorktreeCreation.Repository, allow: Bool
    ) throws(BranchProblem) {
        guard ready.changesBase, !allow else { return }
        let programs = runningPrograms()
        let program = programs.compactMap(\.self).first { running in
            WorktreeIntegration.isInside(running.folder, ready.end.place, repository)
        }
        if let program { throw .programRunning(name: program.name) }
        guard !programs.contains(where: { $0 == nil }) else { throw .programRunning(name: nil) }
    }

    private func confirmFree(_ ready: Prepared, until deadline: GitCommand.Deadline) throws {
        let places = IntegrationPlaces(folder: ready.end.place, ready.changes, until: deadline, stop)
        let found = try places.obstructions(includingEmptyFolders: true)
        guard !found.unsafe else { throw BranchProblem.unsafePath }
        if let first = found.paths.min(by: { $0.lexicographicallyPrecedes($1) }) {
            let name = CleanName.withoutControls(String(decoding: first, as: UTF8.self))
            throw BranchProblem.wouldOverwrite(first: name.isEmpty ? "\u{FFFD}" : name, remaining: found.paths.count - 1)
        }
        guard try places.areOpen(), access(ready.end.place, W_OK | X_OK) == 0 else { throw WorktreeProblem.denied }
    }

    private func confirmStillReady(
        _ ready: Prepared, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws {
        let end = ready.end
        guard GitCommand.isWorktree(end.place, plan.worktree), WorktreeRecords.record(of: end.place) == end.record,
              !WorktreeCreation.hasLink(in: end.place, to: ".git"), FileVersion(end.record + "/HEAD") == end.head,
              Self.same(try readHead(end, until: deadline, stop: stop), ready.head) else { throw BranchProblem.worktreeChanged }
        guard !GitWorktreeActivity.isOngoing(in: end.record) else { throw BranchProblem.operationUnderway }
        let newRef = ready.isCreation ? repository.records.common + "/refs/heads/" + ready.name : nil
        try confirmNoLocks(end, newBranch: newRef)
        if !ready.isCreation {
            let list = try worktreeList(repository, until: deadline)
            guard !GitCommand.hasWorktree(of: ready.name, in: list),
                  !GitWorktreeActivity.reserves(ready.name, in: repository.records.common)
            else { throw BranchProblem.branchInUse }
        }
    }

    private func confirmNoLocks(_ end: WorktreeIntegration.End, newBranch: String?) throws(BranchProblem) {
        var paths = [end.record + "/index.lock", end.record + "/HEAD.lock"]
        if let newBranch { paths.append(newBranch + ".lock") }
        guard !paths.contains(where: GitWorktreeActivity.exists) else { throw .git(.gitBusy) }
    }

    private func checkout(
        _ ready: Prepared, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) -> BranchChangeOutcome {
        var arguments = ["checkout", "--no-overwrite-ignore", "--no-guess", "--no-recurse-submodules"]
        arguments += ready.isCreation ? ["--no-track", "-b", ready.name, ready.base.commit, "--"] : [ready.name, "--"]
        let end = ready.end
        let index = end.record + "/index", indexVersion = FileVersion(index)
        let result: GitCommand.Answer?, reason: WorktreeProblem
        do throws(GitCommand.Failure) {
            let answer = try git.run(
                end.prefix + arguments, in: end.place, until: deadline, limit: 64 << 10,
                .init(settings: end.settings + WorktreeIntegration.keeping(ready.name), isWriting: true)
            )
            (result, reason) = (answer, .other)
        } catch .notStarted {
            return .problem(.git(.other))
        } catch {
            (result, reason) = (nil, WorktreeProblem(error))
        }
        let wanted = BranchHead(branch: ready.name, commit: ready.base.commit)
        let check = GitCommand.Deadline(awakeFor: .seconds(10))
        guard let head = try? readHead(end, until: check, stop: nil) else { return .problem(.unconfirmed) }
        if result?.code == 0, Self.same(head, wanted) { return .changed(wanted) }
        guard Self.same(head, ready.head), FileVersion(end.record + "/HEAD") == end.head,
              // A Git that did not end by itself leaves its lock.
              result != nil || !GitWorktreeActivity.exists(index + ".lock"),
              indexVersion != nil && FileVersion(index) == indexVersion
                || (try? indexEntries(end, until: check)) == ready.entries
        else { return .problem(.unconfirmed) }
        if ready.isCreation {
            guard let branches = try? localBranches(repository, until: check),
                  WorktreeCreation.conflict(of: ready.name, with: branches) == nil,
                  WorktreeCreation.links(ofFile: repository.records.common + "/refs/heads/" + ready.name) == 0
            else { return .problem(.unconfirmed) }
        }
        if result?.obstacle != nil || ready.changesBase {
            guard let changes = try? changesInFolder(end, until: check) else { return .problem(.unconfirmed) }
            if result?.obstacle != nil, changes.tracked > 0 {
                return .problem(.changes(tracked: changes.tracked, untracked: changes.untracked))
            }
            if result?.obstacle != nil, changes.untracked > 0 { return .problem(.untrackedFiles(changes.untracked)) }
            guard changes.tracked == ready.tracked, changes.untracked == ready.untracked else { return .problem(.unconfirmed) }
            // An ignored file that Git already wrote is in no list of changes, but it is in the way now.
            do { try confirmFree(ready, until: check) }
            catch let problem as BranchProblem where result?.obstacle == .untracked { return .problem(problem) }
            catch let problem as WorktreeProblem { return .problem(.git(problem)) }
            catch { return .problem(.unconfirmed) }
        }
        return .problem(result?.branchProblem ?? .git(reason))
    }

    private func gitAt(
        _ arguments: [String], _ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline
    ) throws(BranchProblem) -> Data {
        try read(end.prefix + arguments, in: end.place, until: deadline, limit: WorktreeIntegration.metadataLimit, settings: end.settings)
    }

    private static func problem(_ refusal: WorktreeIntegration.Refusal) -> BranchProblem {
        switch refusal {
        case .problem(.needsPrograms): .git(.needsPrograms)
        case .problem(.conditionalSettings): .git(.conditionalSettings)
        case .problem(.partialClone), .problem(.filesMissing): .git(.filesMissing)
        case .problem(.timedOut): .git(.tooSlow)
        case .problem(.cancelled): .git(.interrupted)
        case .problem(.noAccess): .git(.denied)
        case .problem(.gitBusy): .git(.gitBusy)
        case .problem(.noSpace): .git(.noSpace)
        case .problem(.tooLarge): .tooLarge
        case .problem(.targetMissing): .worktreeChanged
        case .problem(.targetPartial): .submodule
        default: .unsafePath
        }
    }
}

extension GitCommand.Answer {
    /// Why Git refused, when it told.
    var branchProblem: BranchProblem? {
        switch complaint {
        case .busy: .git(.gitBusy)
        case .denied: .git(.denied)
        case .noSpace: .git(.noSpace)
        case nil: nil
        }
    }
}
