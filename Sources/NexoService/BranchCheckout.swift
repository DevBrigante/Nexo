import Foundation
import NexoProtocol

/// Changes the branch of a registered worktree. Inspection and execution share the same checks.
struct BranchCheckout: GitWorker {
    let git: GitCommand
    let stop: GitCommand.Stop
    let history: BranchHistory
    let plan: BranchChangePlan
    var runningPrograms: () -> [RunningProgram] = { [] }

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
                try confirmProgram(seen, allow: false)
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
            guard case .ready(let hold) = held else { throw BranchProblem.branchChanged }
            defer { hold.giveUp() }

            let ready = try prepare(in: repository, until: deadline, filesAlreadyChecked: seen)
            try confirmFree(ready, until: deadline)
            try confirmStillReady(ready, in: repository, until: deadline)
            try confirmProgram(ready, allow: allowRunningProgram)
            guard mayWrite() else { throw BranchProblem.git(.interrupted) }
            return checkout(ready, until: .init(awakeFor: .seconds(600)))
        } catch let problem as BranchProblem {
            return .problem(problem)
        } catch let problem as WorktreeProblem {
            return .problem(.git(problem))
        } catch let failure as GitCommand.Failure {
            return .problem(.git(WorktreeProblem(failure)))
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
            guard !GitWorktreeActivity.exists(common + "/" + reference), try ask(
                ["symbolic-ref", "--quiet", reference], in: repository.top, until: deadline,
                settings: WorktreeIntegration.keeping(name)
            ).code == 1 else { throw WorktreeProblem.branchExists }
        }
        let end = try integration.end(plan.expectedHead.commit, folder, repository, missing: .targetMissing, until: deadline)
        guard let headVersion = end.head, end.rules.keepsBranchesInFiles,
              ["HEAD", "ORIG_HEAD", "index", "logs/HEAD", "logs/ORIG_HEAD"].allSatisfy({ WorktreeIntegration.isOwn($0, in: end.record) })
        else { throw BranchProblem.unsafePath }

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
            // Reject names Git's revision parser would interpret as a different object.
            let resolved = try gitAt(["rev-parse", "--verify", "--end-of-options", name], end, until: deadline)
            guard resolved.data.elementsEqual((base.commit + "\n").utf8) else { throw BranchProblem.branchChanged }
        }
        let changesBase = !isCreation || !Self.same(head, base)
        if changesBase, head.branch == nil {
            let left = try history.exclusive(head.commit, excluding: branches.filter(\.isUsable), in: folder, until: deadline)
            guard left.isEmpty else { throw BranchProblem.detachedCommits(left.count) }
        }
        guard !end.rules.hasMovingAttributes else { throw BranchProblem.git(.needsPrograms) }
        guard !end.rules.isSparse, try integration.showsEverything(end, until: deadline) else { throw BranchProblem.sparseCheckout }

        let changes: [TreeChange]
        if let previous = filesAlreadyChecked {
            guard previous.end.record == end.record, previous.end.identity == end.identity, previous.end.head == headVersion,
                  previous.end.settings.map({ $0.name + "=" + $0.value }).sorted() == end.settings.map({ $0.name + "=" + $0.value }).sorted()
            else { throw BranchProblem.worktreeChanged }
            changes = previous.changes
        } else {
            changes = try integration.changes(from: head.commit, to: base.commit, end, until: deadline)
            try checkTrees([head.commit, base.commit], integration, end, until: deadline)
        }
        try checkIndex(end, until: deadline)
        let status = try gitAt(
            ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--no-renames", "--ignore-submodules=none"],
            end, until: deadline
        ).data
        let entries = status.split(separator: 0)
        let untracked = entries.count { $0.starts(with: "?? ".utf8) }
        let tracked = entries.count - untracked
        if changesBase {
            if tracked > 0 { throw BranchProblem.changes(tracked: tracked, untracked: untracked) }
            if untracked > 0 { throw BranchProblem.untrackedFiles(untracked) }
        }
        let prepared = Prepared(
            end: end, head: head, base: base, name: name, isCreation: isCreation, changesBase: changesBase,
            changes: changes, tracked: tracked, untracked: untracked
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
        _ commits: [String], _ integration: WorktreeIntegration, _ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline
    ) throws {
        try integration.inScratch(end) { scratch throws(WorktreeIntegration.Refusal) in
            for commit in Set(commits) {
                let files = try integration.demand(
                    ["ls-tree", "-rz", commit], at: scratch.end, until: deadline, limit: WorktreeIntegration.metadataLimit
                )
                guard !files.data.split(separator: 0).contains(where: { $0.starts(with: "160000 ".utf8) })
                else { throw .problem(.targetPartial) }
                guard try integration.files(IntegrationSettings.filtered, of: commit, scratch, until: deadline).isEmpty
                else { throw .problem(.needsPrograms) }
            }
        }
    }

    private func checkIndex(_ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline) throws {
        let files = try gitAt(["ls-files", "--stage", "-z"], end, until: deadline)
        for row in files.data.split(separator: 0) {
            if row.starts(with: "160000 ".utf8) { throw BranchProblem.submodule }
            guard row.prefix(while: { $0 != 9 }).last == UInt8(ascii: "0") else { throw BranchProblem.operationUnderway }
        }
        let filtered = try gitAt(["ls-files", "-z", "--"] + IntegrationSettings.filtered, end, until: deadline)
        guard filtered.data.isEmpty else { throw BranchProblem.git(.needsPrograms) }
    }

    private func confirmProgram(_ ready: Prepared, allow: Bool) throws(BranchProblem) {
        guard ready.changesBase, !allow else { return }
        let program = runningPrograms().first { running in
            let current = GitCommand.resolved(running.folder) ?? running.folder
            return FolderPlace.rest(of: current, in: ready.end.place) != nil
        }
        if let program { throw .programRunning(name: program.name) }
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
        if !ready.isCreation {
            let list = try worktreeList(repository, until: deadline)
            guard !GitCommand.hasWorktree(of: ready.name, in: list),
                  !GitWorktreeActivity.reserves(ready.name, in: repository.records.common)
            else { throw BranchProblem.branchInUse }
        }
    }

    private func checkout(_ ready: Prepared, until deadline: GitCommand.Deadline) -> BranchChangeOutcome {
        var arguments = ["checkout", "--no-overwrite-ignore", "--no-guess", "--no-recurse-submodules"]
        arguments += ready.isCreation ? ["--no-track", "-b", ready.name, ready.base.commit, "--"] : [ready.name, "--"]
        let end = ready.end
        let result = try? git.run(
            end.prefix + arguments, in: end.place, until: deadline, limit: 64 << 10,
            .init(settings: end.settings + WorktreeIntegration.keeping(ready.name), isWriting: true)
        )
        let wanted = BranchHead(branch: ready.name, commit: ready.base.commit)
        guard result?.code == 0, let head = try? readHead(end, until: .init(awakeFor: .seconds(10)), stop: nil), Self.same(head, wanted)
        else { return .problem(.unconfirmed) }
        return .changed(wanted)
    }

    private func gitAt(
        _ arguments: [String], _ end: WorktreeIntegration.End, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> GitCommand.Answer {
        try demand(end.prefix + arguments, in: end.place, until: deadline, limit: WorktreeIntegration.metadataLimit, settings: end.settings)
    }

    private static func problem(_ refusal: WorktreeIntegration.Refusal) -> BranchProblem {
        switch refusal {
        case .problem(.needsPrograms): .git(.needsPrograms)
        case .problem(.conditionalSettings): .git(.conditionalSettings)
        case .problem(.partialClone), .problem(.filesMissing): .git(.filesMissing)
        case .problem(.timedOut): .git(.tooSlow)
        case .problem(.cancelled): .git(.interrupted)
        case .problem(.noAccess): .git(.denied)
        case .problem(.targetMissing): .worktreeChanged
        case .problem(.targetPartial): .submodule
        default: .unsafePath
        }
    }
}
