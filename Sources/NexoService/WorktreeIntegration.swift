import Foundation
import NexoProtocol

/// Takes the branch of a worktree into another one, when there is no conflict. The repository may come from anyone: none of
/// its programs runs.
///
/// The merge is made only among the objects of Git, without a folder. Until everything was looked at twice nothing that the
/// person can see changes, and what is refused stays as it was. Then come the files of the target, if a worktree has it, and
/// only then the branch. The source never changes.
///
/// Blocks its thread until it is done.
struct WorktreeIntegration {
    struct Limits: Sendable {
        /// For each of the looks at the branches and the worktrees.
        var check = Duration.seconds(15)
        /// For looking at every file, and for the merge.
        var contents = Duration.seconds(60)
        var adding = Duration.seconds(30)
        /// As in `WorktreeCreation`: ending it halfway is worse than waiting.
        var files = Duration.seconds(600)
    }

    enum Refusal: Error {
        case problem(IntegrationProblem)
        case headChanged(String), sourceChanged(String)
    }

    let git: GitCommand
    let plan: WorktreeIntegrationPlan
    var limits = Limits()
    /// Only counts until `mayWrite`.
    var stop: GitCommand.Stop
    /// The folders of the terminals where a program runs now.
    let busyFolders: () -> [String]
    /// Asked once, right before the first change. From a yes on, nothing stops this.
    let mayWrite: () -> Bool

    func integrate(in repository: WorktreeCreation.Repository) -> IntegrationOutcome {
        do throws(Refusal) {
            let ends = try look(repository, until: .init(awakeFor: limits.check))
            let merge = try merge(ends)
            // The files may have taken long, and another program, commit or worktree may have come in the meantime.
            let now = try look(repository, until: .init(awakeFor: limits.check))
            guard now.isSame(as: ends) else { throw .problem(.failed) }
            if let open = now.target.folder, merge.places(in: open).areTaken() { throw .problem(.wouldOverwrite) }
            guard mayWrite() else { throw .problem(.cancelled) }
            // From here on it is one that nobody can ask: halfway is worse than late.
            var writer = self
            writer.stop = GitCommand.Stop()
            try writer.write(merge, now, repository)
            return .merged(MergeResult(
                sourceBranch: plan.sourceBranch, targetBranch: plan.targetBranch, commit: merge.commit,
                wasFastForward: merge.commit == ends.source.commit
            ))
        } catch {
            return switch error {
            case .problem(let problem): .problem(problem)
            case .headChanged(let commit): .headChanged(branch: plan.targetBranch, currentCommit: commit)
            case .sourceChanged(let commit): .sourceChanged(branch: plan.sourceBranch, currentCommit: commit)
            }
        }
    }

    // MARK: Before anything is written

    /// A branch, and from where Git is asked about it.
    private struct End {
        var commit: String
        /// Of its worktree, without links. `nil` when none has it.
        var folder: String?
        /// Where Git keeps what is of that worktree alone, or of the one of the project.
        var record: String
        var identity: String?
        /// Where Git runs.
        var place: String
        var programs: GitPrograms
        var rules: IntegrationSettings

        /// Before every command: with both folders written here, no setting takes the files anywhere else.
        var prefix: [String] { ["--git-dir", record] + (folder.map { ["--work-tree", $0] } ?? []) }
        var settings: [(name: String, value: String)] { programs.off + WorktreeIntegration.settings }
    }

    /// So that `status` tells of every change, whatever the repository says, and a merge runs no filter to compare lines.
    private static let settings = [
        ("core.untrackedCache", "false"), ("core.checkStat", "default"), ("core.trustctime", "true"), ("core.ignoreStat", "false"),
        ("merge.renormalize", "false"), ("i18n.commitEncoding", "UTF-8"),
    ].map { (name: $0.0, value: $0.1) }

    private struct Ends {
        var source: End
        var target: End
        /// The target has nothing that the source does not.
        var isAhead: Bool

        func isSame(as other: Ends) -> Bool {
            source.record == other.source.record && source.identity == other.source.identity
                && target.record == other.target.record && target.identity == other.target.identity
                && target.folder == other.target.folder && target.rules == other.target.rules && isAhead == other.isAhead
                && Set(target.programs.changedFiles) == Set(other.target.programs.changedFiles)
        }
    }

    /// Everything that can be told quickly, and without changing anything.
    private func look(
        _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> Ends {
        guard !plan.sourceBranch.utf8.elementsEqual(plan.targetBranch.utf8) else { throw .problem(.sameBranch) }
        let branches = try branches(repository, until: deadline)
        guard let sourceCommit = Self.commit(of: plan.sourceBranch, branches),
              let targetCommit = Self.commit(of: plan.targetBranch, branches) else { throw .problem(.branchMissing) }
        guard sourceCommit == plan.expectedSourceCommit else { throw .sourceChanged(sourceCommit) }
        guard targetCommit == plan.expectedTargetCommit else { throw .headChanged(targetCommit) }

        guard GitCommand.isPath(plan.sourcePath), let folder = GitCommand.resolved(plan.sourcePath) else {
            throw .problem(.sourceMissing)
        }
        let source = try end(sourceCommit, folder, repository, missing: .sourceMissing, until: deadline)
        let open = try targetFolder(branches, repository, deadline)
        let target = try end(targetCommit, open, repository, missing: .targetMissing, until: deadline)

        // A branch is also a file, and the disk may give the one of another: of `Feat` for `feat`, or with the accents written
        // in the other way.
        for (name, commit) in [(plan.sourceBranch, sourceCommit), (plan.targetBranch, targetCommit)] {
            guard try demand(
                ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(name)^{commit}"], at: target,
                keeping: name, until: deadline
            ).data.elementsEqual(Data("\(commit)\n".utf8)) else { throw .problem(.failed) }
        }
        try confirmHead(source, is: plan.sourceBranch, or: .detachedHead, until: deadline)

        let base = try ask(["merge-base", "--", targetCommit, sourceCommit], at: target, until: deadline)
        if base.code == 1 { throw .problem(.unrelatedHistories) }
        guard base.code == 0 else { throw Self.refusal(base) }
        let ancestor = base.text.trimmingCharacters(in: .newlines)
        guard ancestor != sourceCommit else { throw .problem(.nothingToMerge) }
        let ends = Ends(source: source, target: target, isAhead: ancestor == targetCommit)

        guard !target.rules.verifiesSignatures else { throw .problem(.signatureRequired) }
        if !ends.isAhead {
            // Only a commit made here would need one.
            guard !target.rules.signsCommits else { throw .problem(.signatureRequired) }
            guard !target.rules.hasDefaultDriver else { throw .problem(.needsPrograms) }
        }
        guard try changedFiles(of: source, until: deadline) == [] else { throw .problem(.sourceDirty) }
        try confirmTarget(target, repository, until: deadline)
        return ends
    }

    /// The settings of the folder, already sure that their programs can be turned off.
    private func end(
        _ commit: String, _ folder: String?, _ repository: WorktreeCreation.Repository, missing: IntegrationProblem,
        until deadline: GitCommand.Deadline
    ) throws(Refusal) -> End {
        var record = repository.records.own, identity: String?
        if let folder {
            switch repository.records.owner(of: folder) {
            case .main: break
            case .linked(let found): identity = found
            case .other: throw .problem(missing)
            case .unreadable(let reason): throw .problem([EACCES, EPERM].contains(reason) ? .noAccess : missing)
            }
            guard let found = WorktreeRecords.record(of: folder) else { throw .problem(missing) }
            record = found
        }
        let place = folder ?? repository.top, prefix = ["--git-dir", record] + (folder.map { ["--work-tree", $0] } ?? [])
        func read(_ off: [(name: String, value: String)]) throws(Refusal) -> (programs: GitPrograms, data: Data) {
            let answer = try run(
                prefix + GitPrograms.question, in: place, until: deadline, limit: GitPrograms.limit, .init(settings: off, stop: stop)
            )
            guard answer.code == 0 else { throw Self.refusal(answer) }
            guard let programs = GitPrograms(answer.data) else { throw .problem(.failed) }
            guard !programs.isConditional else { throw .problem(.conditionalSettings) }
            guard !programs.isPartialClone else { throw .problem(.partialClone) }
            return (programs, answer.data)
        }
        let found = try read([])
        // One that stays on, for any reason, is found here and not when it runs.
        guard try read(found.programs.off).programs.isOff else { throw .problem(.needsPrograms) }
        return End(
            commit: commit, folder: folder, record: record, identity: identity, place: place, programs: found.programs,
            rules: IntegrationSettings(found.data, target: plan.targetBranch)
        )
    }

    /// The folder of the worktree that has the target, if any does.
    private func targetFolder(
        _ branches: [BranchRecord], _ repository: WorktreeCreation.Repository, _ deadline: GitCommand.Deadline
    ) throws(Refusal) -> String? {
        let target = plan.targetBranch, reference = "refs/heads/" + target
        let answer = try run(
            ["worktree", "list", "--porcelain", "-z"], in: repository.top, until: deadline, limit: 1 << 20, .init(stop: stop)
        )
        guard answer.code == 0 else { throw Self.refusal(answer) }
        // The disk of a Mac does not tell `Feat` from `feat`, unless both are there.
        let open = answer.data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }.filter { field in
            guard field.lowercased() == "branch \(reference)".lowercased() else { return false }
            let name = String(field.dropFirst("branch refs/heads/".count))
            return name.utf8.elementsEqual(target.utf8) || !branches.contains { $0.isNamed(name) }
        }
        guard open.count <= 1 else { throw .problem(.targetOpenTwice) }
        guard !open.isEmpty else {
            // The list does not tell the branch of a repository that says it has no files, and it may have them all the same.
            let common = repository.records.common, head = LocalGit.content(of: common + "/HEAD")
            if Self.isThere(common + "/index"), head?.lowercased() == "ref: \(reference)".lowercased() {
                throw .problem(.targetMissing)
            }
            return nil
        }
        let left = Duration.seconds(max(0, deadline.remaining()))
        guard case .repository(let worktrees, _) = git.worktrees(of: repository.top, until: ContinuousClock.now + left),
              let worktree = worktrees.first(where: { $0.branch?.utf8.elementsEqual(target.utf8) == true })
        else { throw .problem(.targetMissing) }
        guard worktree.folder == .ready else { throw .problem(worktree.folder == .denied ? .noAccess : .targetMissing) }
        guard worktree.creation == .done else { throw .problem(.targetBusy) }
        guard let folder = GitCommand.resolved(worktree.path) else { throw .problem(.targetMissing) }
        return folder
    }

    /// That Git only writes in the target and in its repository, and that nothing there would be lost or confused.
    private func confirmTarget(
        _ target: End, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(Refusal) {
        let common = repository.records.common, reference = "refs/heads/" + plan.targetBranch
        guard !WorktreeCreation.hasLink(in: common, to: reference), !WorktreeCreation.hasLink(in: common, to: "logs/" + reference)
        else { throw .problem(.failed) }
        guard !isUnderway(in: common) else { throw .problem(.targetBusy) }

        guard let folder = target.folder else { return }
        guard access(folder, W_OK | X_OK) == 0 else { throw .problem(.noAccess) }
        for name in ["index", "HEAD", "logs/HEAD", "ORIG_HEAD"] {
            guard !WorktreeCreation.hasLink(in: target.record, to: name) else { throw .problem(.failed) }
        }
        let steps = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply", "sequencer"]
        guard !steps.contains(where: { Self.isThere(target.record + "/" + $0) }) else { throw .problem(.targetBusy) }
        try confirmHead(target, is: plan.targetBranch, or: .targetBusy, until: deadline)

        guard !target.rules.isSparse else { throw .problem(.targetPartial) }
        let files = try demand(["ls-files", "-v", "-z"], at: target, until: deadline, limit: Self.listLimit).data
        let capitals = UInt8(ascii: "A")...UInt8(ascii: "Z")
        // A small letter is of a file that Git was told to take as unchanged, and an `S` of one that it does not look at.
        guard files.split(separator: 0).allSatisfy({ capitals.contains($0[$0.startIndex]) && $0[$0.startIndex] != UInt8(ascii: "S") })
        else { throw .problem(.targetPartial) }
        guard try changedFiles(of: target, until: deadline) == [] else { throw .problem(.targetDirty) }
        guard !busyFolders().contains(where: { isInside($0, folder, repository) }) else { throw .problem(.targetTerminalRunning) }
    }

    /// Whether a rebase or a bisect of any worktree goes back to the target when it ends. Meanwhile the list does not show it
    /// there.
    private func isUnderway(in common: String) -> Bool {
        let target = plan.targetBranch.lowercased(), names = [target, "refs/heads/" + target]
        let linked = (try? FileManager.default.contentsOfDirectory(atPath: common + "/worktrees")) ?? []
        return ([common] + linked.map { common + "/worktrees/" + $0 }).contains { record in
            ["rebase-merge/head-name", "rebase-apply/head-name", "rebase-merge/update-refs", "BISECT_START"].contains {
                let file = record + "/" + $0
                guard Self.isThere(file) else { return false }
                // One that cannot be read may be of any branch.
                guard let text = LocalGit.content(of: file)?.lowercased() else { return true }
                return text.split(separator: "\n").contains { names.contains(String($0)) }
            }
        }
    }

    /// Another worktree may be inside the folder of the target, and what runs there is not in it.
    private func isInside(_ place: String, _ folder: String, _ repository: WorktreeCreation.Repository) -> Bool {
        guard let found = GitCommand.resolved(place) else { return FolderPlace.writtenRest(of: place, in: folder) != nil }
        guard FolderPlace.rest(of: found, in: folder) != nil else { return false }
        guard case .folder(let top) = GitCommand.repository(around: found), top != folder,
              case .linked = repository.records.owner(of: top) else { return true }
        return false
    }

    private func confirmHead(
        _ end: End, is branch: String, or problem: IntegrationProblem, until deadline: GitCommand.Deadline
    ) throws(Refusal) {
        let head = try ask(["symbolic-ref", "--quiet", "HEAD"], at: end, until: deadline)
        guard [0, 1].contains(head.code) else { throw Self.refusal(head) }
        // By the bytes: Swift takes as equal two names that Git tells apart.
        guard head.data.elementsEqual(Data("refs/heads/\(branch)\n".utf8)) else { throw .problem(problem) }
    }

    /// The files that are not as in the commit, also new ones that are not ignored. Of a submodule, only whether it is in
    /// another commit. `nil` when there are too many to tell.
    private func changedFiles(
        of end: End, untracked: String = "normal", until deadline: GitCommand.Deadline
    ) throws(Refusal) -> [Data]? {
        let answer: GitCommand.Answer
        do throws(GitCommand.Failure) {
            answer = try git.run(
                end.prefix + [
                    "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=" + untracked, "--ignore-submodules=dirty",
                ],
                in: end.place, until: deadline, limit: Self.metadataLimit, .init(settings: end.settings, stop: stop)
            )
        } catch .tooMuch {
            return nil
        } catch {
            throw Self.refusal(error)
        }
        guard answer.code == 0 else { throw Self.refusal(answer) }
        // Two letters and a space come before each one.
        return answer.data.split(separator: 0).map { Data($0.dropFirst(3)) }
    }

    // MARK: The merge, only among the objects of Git

    private struct Merge {
        var commit: String
        /// From the target to it.
        var changes: [TreeChange]

        func places(in folder: String) -> IntegrationPlaces { IntegrationPlaces(folder: folder, changes) }

        /// Whether Git may tell of this file after everything went well. The folder of a submodule stays as it was, as in any
        /// merge: getting the other commit, or taking the folder away, is up to the person.
        func isLeft(_ path: Data) -> Bool {
            let path = path.last == UInt8(ascii: "/") ? path.dropLast() : path
            return changes.contains { $0.isSubmodule && $0.path == path }
        }
    }

    private func merge(_ ends: Ends) throws(Refusal) -> Merge {
        let deadline = GitCommand.Deadline(awakeFor: limits.contents), target = ends.target, source = ends.source
        // Fails at the first file that is not here. Found while they are written, it would be too late.
        guard try ask(
            ["rev-list", "--objects", "--quiet", "--no-walk", target.commit, source.commit, "--"], at: target, until: deadline
        ).code == 0 else { throw .problem(.filesMissing) }

        // Git tells the attributes of a file by an index and a folder. Those of the person do not have these commits.
        let scratch = FileManager.default.temporaryDirectory.appending(path: "nexo-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )) != nil else { throw .problem(.failed) }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let empty = Empty(
            folder: scratch.appending(path: "files").path(percentEncoded: false),
            index: scratch.appending(path: "index").path(percentEncoded: false), of: target
        )
        guard mkdir(empty.folder, 0o700) == 0 else { throw .problem(.failed) }

        var tree = source.commit
        if !ends.isAhead {
            try confirmAuthor(target, until: deadline)
            tree = try mergedTree(ends, empty, until: deadline)
        }
        let changes = try changes(from: target.commit, to: tree, target, until: deadline)
        let filtered = target.programs.changedFiles
        if !filtered.isEmpty {
            let touched = Set(changes.map(\.path))
            for one in Set([target.commit, source.commit, tree]) {
                guard try files(filtered, of: one, empty, until: deadline).isDisjoint(with: touched) else { throw .problem(.needsPrograms) }
            }
        }
        if let folder = target.folder {
            let places = IntegrationPlaces(folder: folder, changes)
            guard !places.areTaken() else { throw .problem(.wouldOverwrite) }
            guard places.areOpen() else { throw .problem(.noAccess) }
        }
        guard !ends.isAhead else { return Merge(commit: source.commit, changes: changes) }

        let answer = try demand(
            [
                "commit-tree", tree, "-p", target.commit, "-p", source.commit, "-m",
                "Merge branch '\(plan.sourceBranch)' into \(plan.targetBranch)",
            ],
            at: target, settings: Self.author, until: .init(awakeFor: limits.adding)
        )
        let commit = answer.text.trimmingCharacters(in: .newlines)
        guard GitCommand.isCommit(commit) else { throw .problem(.failed) }
        return Merge(commit: commit, changes: changes)
    }

    /// A folder with nothing in it, and an index for one commit at a time.
    private struct Empty {
        var folder: String
        var index: String
        var end: End

        init(folder: String, index: String, of end: End) {
            self.folder = folder
            self.index = index
            self.end = end
            self.end.folder = folder
            self.end.place = folder
        }
    }

    /// Git would make up a name and an address from the ones of the Mac, and they would go in the commit.
    private static let author = [(name: "user.useConfigOnly", value: "true")]

    private func confirmAuthor(_ target: End, until deadline: GitCommand.Deadline) throws(Refusal) {
        for name in ["GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"] {
            guard try ask(["var", name], at: target, settings: Self.author, until: deadline).code == 0 else {
                throw .problem(.missingIdentity)
            }
        }
    }

    private func mergedTree(_ ends: Ends, _ empty: Empty, until deadline: GitCommand.Deadline) throws(Refusal) -> String {
        let target = ends.target, source = ends.source
        let version = Self.version(try demand(["version"], at: target, until: deadline).text)
        guard version >= Self.firstMergingTrees else { throw .problem(.gitTooOld) }

        // A program would run here already.
        if target.rules.hasMergeDriver, try !specialMerges(IntegrationSettings.customMerges, ends, empty, until: deadline).isEmpty {
            throw .problem(.needsPrograms)
        }
        // Git goes by the attributes of the target, as in a merge in its folder. An older one only knows the ones of a folder.
        let knowsAttributes = version >= Self.firstWithAttributes
        if !knowsAttributes, try !specialMerges(IntegrationSettings.specialMerges, ends, empty, until: deadline).isEmpty {
            throw .problem(.gitTooOld)
        }
        let answer = try run(
            (knowsAttributes ? ["--attr-source=" + target.commit] : []) + empty.end.prefix
                + ["merge-tree", "--write-tree", "-z", "--no-messages", target.commit, source.commit],
            in: empty.folder, until: deadline, limit: Self.metadataLimit, .init(settings: empty.end.settings, stop: stop)
        )
        switch answer.code {
        case 0: break
        case 1: throw .problem(.hasConflicts)
        // It does not know the option.
        case 129: throw .problem(.gitTooOld)
        default: throw Self.refusal(answer)
        }
        let tree = String(decoding: answer.data.prefix { $0 != 0 }, as: UTF8.self)
        guard GitCommand.isCommit(tree) else { throw .problem(.failed) }
        return tree
    }

    /// Of the files that either side changed, the ones that are merged in some way of their own, by the attributes of either.
    private func specialMerges(
        _ wanted: [String], _ ends: Ends, _ empty: Empty, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> Set<Data> {
        let target = ends.target, commits = [target.commit, ends.source.commit]
        let base = try demand(["merge-base", "--"] + commits, at: target, until: deadline).text.trimmingCharacters(in: .newlines)
        var touched: Set<Data> = [], found: Set<Data> = []
        for commit in commits { touched.formUnion(try changes(from: base, to: commit, target, until: deadline).map(\.path)) }
        for commit in commits { found.formUnion(try files(wanted, of: commit, empty, until: deadline)) }
        return found.intersection(touched)
    }

    private func changes(
        from old: String, to new: String, _ end: End, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> [TreeChange] {
        let answer = try demand(
            [
                "diff-tree", "-r", "-z", "--raw", "--no-renames", "--no-abbrev", "--ignore-submodules=none", "--no-ext-diff",
                "--no-textconv", old, new, "--",
            ],
            at: end, until: deadline, limit: Self.metadataLimit
        )
        guard let changes = TreeChange.parse(answer.data) else { throw .problem(.failed) }
        return changes
    }

    /// The files of a commit that these patterns choose, by its own attributes.
    private func files(
        _ patterns: [String], of tree: String, _ empty: Empty, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> Set<Data> {
        try demand(["read-tree", tree], at: empty.end, index: empty.index, until: deadline)
        let answer = try demand(
            ["ls-files", "-z", "--"] + patterns, at: empty.end, index: empty.index, until: deadline, limit: Self.listLimit
        )
        return Set(answer.data.split(separator: 0).map { Data($0) })
    }

    // MARK: Writing

    private func write(_ merge: Merge, _ ends: Ends, _ repository: WorktreeCreation.Repository) throws(Refusal) {
        let target = ends.target
        // Whether it went well, the branch itself tells, and not the command.
        let answer = target.folder == nil ? try? move(merge, target) : try advance(merge, target)
        let current: String?, hasMoved: Bool
        do throws(Refusal) {
            current = Self.commit(of: plan.targetBranch, try branches(repository, until: .init(awakeFor: limits.check)))
            hasMoved = try current.map { commit throws(Refusal) in try self.hasMoved(to: merge.commit, commit, target) } ?? false
        } catch {
            // Nobody can tell whether it moved, so going back could be the wrong way.
            throw .problem(target.folder == nil ? .unconfirmed : .targetUnfinished)
        }
        if hasMoved { return try confirmWritten(merge, target, repository) }
        if target.folder != nil { try leave(merge, target, current, answer) }
        guard let current else { throw .problem(.branchMissing) }
        guard current == target.commit else { throw .headChanged(current) }
        throw answer.map(Self.refusal) ?? .problem(.failed)
    }

    /// Without a folder there is only the branch. Git compares and changes it in one step.
    private func move(_ merge: Merge, _ target: End) throws(Refusal) -> GitCommand.Answer {
        try ask(
            [
                "update-ref", "-m", "Nexo: merge \(plan.sourceBranch) into \(plan.targetBranch)", "refs/heads/\(plan.targetBranch)",
                merge.commit, target.commit,
            ],
            at: target, keeping: plan.targetBranch, until: .init(awakeFor: limits.adding), isWriting: true
        )
    }

    /// The files of the target and then its branch, as when the person merges a commit that is ahead. Git looks at every file
    /// before the first one it writes, also at the ignored ones. `nil` when nobody knows how it ended.
    private func advance(_ merge: Merge, _ target: End) throws(Refusal) -> GitCommand.Answer? {
        guard !merge.places(in: target.place).areTaken() else { throw .problem(.wouldOverwrite) }
        // The options of the branch go before the ones here and could choose another way of merging, which would leave out
        // the files of the source and still end well. One is always chosen here, over the one of `pull.twohead`.
        let settings = [
            ("branch.\(plan.targetBranch).mergeOptions", ""), ("merge.autoStash", "false"), ("gc.auto", "0"), ("maintenance.auto", "false"),
        ].map { (name: $0.0, value: $0.1) }
        return try? ask(
            [
                "merge", "--quiet", "--ff-only", "--no-overwrite-ignore", "-s", "ort", "--no-autostash", "--no-stat", "--no-squash",
                "--commit", "--no-verify-signatures", merge.commit,
            ],
            at: target, settings: settings, until: .init(awakeFor: limits.files), isWriting: true
        )
    }

    /// Also when somebody already made another commit over it.
    private func hasMoved(
        to commit: String, _ current: String, _ target: End
    ) throws(Refusal) -> Bool {
        if current == commit { return true }
        if current == target.commit { return false }
        let answer = try ask(
            ["merge-base", "--is-ancestor", commit, current], at: target, until: .init(awakeFor: limits.check)
        )
        guard answer.isYesOrNo else { throw Self.refusal(answer) }
        return answer.code == 0
    }

    /// The branch did not move. Returns when the folder is as it was before, and otherwise tells what is there.
    private func leave(_ merge: Merge, _ target: End, _ current: String?, _ answer: GitCommand.Answer?) throws(Refusal) {
        switch answer?.obstacle {
        case .changes: throw .problem(.targetDirty)
        case .untracked: throw .problem(.wouldOverwrite)
        case nil: break
        }
        // Git writes the index after the last file, and moves the branch after that.
        let deadline = GitCommand.Deadline(awakeFor: limits.contents)
        if let index = try? ask(["diff-index", "--cached", "--quiet", target.commit, "--"], at: target, until: deadline), index.code == 0 {
            guard let changed = try? changedFiles(of: target, untracked: "all", until: deadline),
                  !merge.places(in: target.place).areTaken(), Set(merge.changes.map(\.path)).isDisjoint(with: changed)
            else { throw .problem(.targetUnfinished) }
            if !changed.isEmpty { throw .problem(.targetDirty) }
            return
        }
        try takeBack(merge, target, current)
    }

    /// The way back, only when the folder is exactly as Git leaves it.
    private func takeBack(_ merge: Merge, _ target: End, _ current: String?) throws(Refusal) {
        let deadline = GitCommand.Deadline(awakeFor: limits.contents)
        do throws(Refusal) {
            guard try isExactly(merge.commit, merge, target, until: deadline) else { throw .problem(.targetUnfinished) }
            // Somebody made a commit in the folder meanwhile, with the new files. They are already where they belong.
            if let current, try ask(["diff-tree", "--quiet", current, merge.commit, "--"], at: target, until: deadline).code == 0 {
                return
            }
            let back = try changes(from: merge.commit, to: target.commit, target, until: deadline)
            guard !IntegrationPlaces(folder: target.place, back).areTaken(), try ask(
                ["read-tree", "-m", "-u", "--no-recurse-submodules", merge.commit, target.commit], at: target,
                until: .init(awakeFor: limits.files), isWriting: true
            ).code == 0, try isExactly(target.commit, merge, target, until: .init(awakeFor: limits.contents))
            else { throw .problem(.targetUnfinished) }
        } catch {
            throw .problem(.targetUnfinished)
        }
    }

    /// Whether the folder and its index have this commit and nothing else that is not ignored.
    private func isExactly(
        _ commit: String, _ merge: Merge, _ target: End, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> Bool {
        try confirmHead(target, is: plan.targetBranch, or: .targetUnfinished, until: deadline)
        guard try ask(["diff-index", "--cached", "--quiet", commit, "--"], at: target, until: deadline).code == 0 else { return false }
        for arguments in [
            ["diff-files", "--name-only", "--ignore-submodules=dirty", "-z"], ["ls-files", "--others", "--exclude-standard", "-z"],
        ] {
            let files = try demand(arguments, at: target, until: deadline, limit: Self.metadataLimit).data
            guard files.split(separator: 0).allSatisfy({ merge.isLeft(Data($0)) }) else { return false }
        }
        return true
    }

    private func confirmWritten(
        _ merge: Merge, _ target: End, _ repository: WorktreeCreation.Repository
    ) throws(Refusal) {
        let deadline = GitCommand.Deadline(awakeFor: limits.contents)
        do throws(Refusal) {
            guard target.folder != nil else {
                // One that opened it right before would have the files of the old commit.
                let branches = try branches(repository, until: deadline)
                guard try targetFolder(branches, repository, deadline) == nil else { throw .problem(.unconfirmed) }
                return
            }
            try confirmHead(target, is: plan.targetBranch, or: .unconfirmed, until: deadline)
            // Git also goes ahead from an older commit, when the branch went back right before. This is where it was.
            let old = try demand(["rev-parse", "--verify", "--quiet", "ORIG_HEAD^{commit}"], at: target, until: deadline)
            guard old.data.elementsEqual(Data("\(target.commit)\n".utf8)) else { throw .problem(.unconfirmed) }
            guard try changedFiles(of: target, until: deadline)?.allSatisfy(merge.isLeft) == true else { throw .problem(.unconfirmed) }
        } catch {
            throw .problem(.unconfirmed)
        }
    }

    // MARK: Git

    private static let metadataLimit = 8 << 20
    private static let listLimit = 64 << 20

    private struct Version: Comparable {
        var major: Int, minor: Int

        static func < (one: Version, other: Version) -> Bool { (one.major, one.minor) < (other.major, other.minor) }
    }

    /// `merge-tree --write-tree`, and then `--attr-source`.
    private static let firstMergingTrees = Version(major: 2, minor: 38), firstWithAttributes = Version(major: 2, minor: 41)

    /// Of `git version 2.50.1 (Apple Git-155)`. Of anything else, as old as it can be.
    private static func version(_ text: String) -> Version {
        let numbers = text.split(separator: " ").dropFirst(2).first?.split(separator: ".").prefix(2).compactMap { Int($0) } ?? []
        return numbers.count == 2 ? Version(major: numbers[0], minor: numbers[1]) : Version(major: 0, minor: 0)
    }

    private static func isThere(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT && errno != ENOTDIR
    }

    private static func commit(of name: String, _ branches: [BranchRecord]) -> String? {
        branches.first { $0.isUsable && $0.isNamed(name) }?.commit
    }

    /// As in `WorktreeCreation`: an accent gets to Git the way it is written.
    private static func keeping(_ branch: String) -> [(name: String, value: String)] {
        guard !branch.utf8.allSatisfy({ $0 < 0x80 }) else { return [] }
        let isComposed = branch.utf8.elementsEqual(branch.precomposedStringWithCanonicalMapping.utf8)
        return [("core.precomposeUnicode", isComposed ? "true" : "false")]
    }

    private func branches(
        _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> [BranchRecord] {
        let found: [BranchRecord]?
        do throws(GitCommand.Failure) {
            found = try git.branchRecords(of: repository.top, until: deadline, stop: stop)
        } catch {
            throw Self.refusal(error)
        }
        guard let found else { throw .problem(.failed) }
        return found
    }

    private func run(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int, _ options: GitCommand.Options
    ) throws(Refusal) -> GitCommand.Answer {
        do throws(GitCommand.Failure) {
            return try git.run(arguments, in: folder, until: deadline, limit: limit, options)
        } catch {
            throw Self.refusal(error)
        }
    }

    private func ask(
        _ arguments: [String], at end: End, settings: [(name: String, value: String)] = [], keeping branch: String = "",
        index: String? = nil, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        isWriting: Bool = false
    ) throws(Refusal) -> GitCommand.Answer {
        try run(end.prefix + arguments, in: end.place, until: deadline, limit: limit, .init(
            settings: end.settings + settings + Self.keeping(branch), index: index, stop: stop, isWriting: isWriting
        ))
    }

    /// Of a command that has to go well.
    @discardableResult
    private func demand(
        _ arguments: [String], at end: End, settings: [(name: String, value: String)] = [], keeping branch: String = "",
        index: String? = nil, until deadline: GitCommand.Deadline, limit: Int = 64 << 10
    ) throws(Refusal) -> GitCommand.Answer {
        let answer = try ask(
            arguments, at: end, settings: settings, keeping: branch, index: index, until: deadline, limit: limit
        )
        guard answer.code == 0 else { throw Self.refusal(answer) }
        return answer
    }

    private static func refusal(_ answer: GitCommand.Answer) -> Refusal {
        switch answer.complaint {
        case .noSpace: .problem(.noSpace)
        case .busy: .problem(.gitBusy)
        case .denied: .problem(.noAccess)
        case nil: .problem(.failed)
        }
    }

    private static func refusal(_ failure: GitCommand.Failure) -> Refusal {
        switch failure {
        case .late: .problem(.timedOut)
        case .stopped: .problem(.cancelled)
        case .tooMuch: .problem(.tooLarge)
        case .notStarted, .killed: .problem(.failed)
        }
    }
}
