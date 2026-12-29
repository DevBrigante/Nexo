import CryptoKit
import Foundation
import NexoProtocol

/// Takes the branch of a worktree into another one, when there is no conflict or the person chose a side for each one. The
/// repository may come from anyone: none of
/// its programs runs.
///
/// The merge is made only among the objects of Git, without a folder. Then Git holds the branch of the target and the worktree
/// that has it, and only with both held everything is looked at again: until then nothing that the person can see changes, and
/// what is refused stays as it was. Then come the files of the target, if a worktree has it, and only then the branch. What
/// stops halfway stays where it is, and nothing is taken back. The source never changes.
///
/// Blocks its thread until it is done.
struct WorktreeIntegration {
    struct Limits: Sendable {
        /// For each of the looks at the branches and the worktrees.
        var check = Duration.seconds(15)
        /// For looking at every file, and for the merge.
        var contents = Duration.seconds(60)
        var adding = Duration.seconds(30)
        /// While the target is held. As in `WorktreeCreation`: ending it halfway is worse than waiting.
        var files = Duration.seconds(600)
        /// `ConflictLimits.totalBytes`.
        var conflictBytes = ConflictLimits.totalBytes
    }

    enum Refusal: Error {
        case problem(IntegrationProblem)
        case headChanged(String), sourceChanged(String)
        /// Nothing else is in the way.
        case conflicts([ConflictFile])
    }

    let git: GitCommand
    let plan: WorktreeIntegrationPlan
    /// `nil` when the person was not told of any conflict yet.
    var choices: [ConflictChoice]?
    var limits = Limits()
    /// Only counts until `mayWrite`.
    var stop: GitCommand.Stop
    /// The folders of the terminals where a program runs now.
    let busyFolders: () -> [String]
    /// Asked once, right before the first change. From a yes on, nothing stops this.
    let mayWrite: () -> Bool
    private let lone = LoneRecord()

    func integrate(in repository: WorktreeCreation.Repository) -> IntegrationOutcome {
        do throws(Refusal) {
            let ends = try look(repository, until: .init(awakeFor: limits.check))
            let merge = try merge(ends)
            try write(merge, ends, repository)
            return .merged(MergeResult(
                sourceBranch: plan.sourceBranch, targetBranch: plan.targetBranch, commit: merge.commit,
                wasFastForward: merge.commit == ends.source.commit
            ))
        } catch {
            return switch error {
            case .problem(let problem): .problem(problem)
            case .headChanged(let commit): .headChanged(branch: plan.targetBranch, currentCommit: commit)
            case .sourceChanged(let commit): .sourceChanged(branch: plan.sourceBranch, currentCommit: commit)
            case .conflicts(let files): .conflicts(files)
            }
        }
    }

    // MARK: Before anything is written

    /// A branch, and from where Git is asked about it.
    struct End {
        var commit: String
        /// Of its worktree, without links. `nil` when none has it.
        var folder: String?
        /// Where Git keeps what is of that worktree alone. When none has the branch, the whole repository, or `LoneRecord`.
        var record: String
        var identity: String?
        /// Where Git runs.
        var place: String
        var programs: GitPrograms
        var rules: IntegrationSettings
        /// Which file says the branch of the worktree.
        var head: FileVersion?
        /// Whether a file can be run is a thing of the disk itself, whatever the repository says of it.
        var keepsModes: Bool

        /// Before every command: with both folders written here, no setting takes the files anywhere else.
        var prefix: [String] { ["--git-dir", record] + (folder.map { ["--work-tree", $0] } ?? []) }
        var settings: [(name: String, value: String)] {
            programs.off + WorktreeIntegration.settings + (keepsModes ? [(name: "core.fileMode", value: "true")] : [])
        }
    }

    /// So that `status` tells of every change, whatever the repository says, and a merge runs no filter to compare lines.
    private static let settings = [
        ("core.untrackedCache", "false"), ("core.checkStat", "default"), ("core.trustctime", "true"), ("core.ignoreStat", "false"),
        ("merge.renormalize", "false"), ("i18n.commitEncoding", "UTF-8"), ("diff.autoRefreshIndex", "true"),
        // A file that tells the history in the place of the commits, and may tell another one.
        ("core.commitGraph", "false"),
        // In milliseconds, for a lock of another Git.
        ("core.filesRefLockTimeout", "1000"), ("core.packedRefsTimeout", "1000"),
    ].map { (name: $0.0, value: $0.1) }

    struct Ends {
        var source: End
        var target: End
        /// The target has nothing that the source does not.
        var isAhead: Bool

        func isSame(as other: Ends) -> Bool {
            source.record == other.source.record && source.identity == other.source.identity
                && target.record == other.target.record && target.identity == other.target.identity
                && target.folder == other.target.folder && target.rules == other.target.rules && isAhead == other.isAhead
                && target.head == other.target.head && target.keepsModes == other.target.keepsModes
        }
    }

    /// Everything that can be told quickly, and without changing anything.
    private func look(
        _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> Ends {
        let ends = try find(repository, until: deadline)
        guard !ends.target.rules.verifiesSignatures else { throw .problem(.signatureRequired) }
        // Only a commit made here would need one.
        guard ends.isAhead || !ends.target.rules.signsCommits else { throw .problem(.signatureRequired) }
        try confirmPrograms(ends)
        guard try showsEverything(ends.source, until: deadline), try changedFiles(of: ends.source, until: deadline) == []
        else { throw .problem(.sourceDirty) }
        try confirmTarget(ends.target, repository, until: deadline)
        return ends
    }

    /// The two branches, where the person saw them.
    func find(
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
        try confirmPlaces(repository.records.common)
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
        return Ends(source: source, target: target, isAhead: ancestor == targetCommit)
    }

    /// Before any merge, also of the objects alone.
    func confirmPrograms(_ ends: Ends) throws(Refusal) {
        let rules = ends.target.rules
        guard !ends.source.rules.hasMovingAttributes, !rules.hasMovingAttributes else { throw .problem(.needsPrograms) }
        guard ends.isAhead || !rules.hasDefaultDriver && !rules.hasReplacedDriver else { throw .problem(.needsPrograms) }
    }

    /// The settings of the folder, already sure that their programs can be turned off.
    private func end(
        _ commit: String, _ folder: String?, _ repository: WorktreeCreation.Repository, missing: IntegrationProblem,
        until deadline: GitCommand.Deadline
    ) throws(Refusal) -> End {
        // Without a worktree, the one of the project has nothing to say about it.
        var record = repository.records.common, identity: String?
        if let folder {
            switch repository.records.owner(of: folder) {
            case .main: break
            case .linked(let found): identity = found
            case .other: throw .problem(missing)
            case .unreadable(let reason): throw .problem([EACCES, EPERM].contains(reason) ? .noAccess : missing)
            }
            guard let found = WorktreeRecords.record(of: folder) else { throw .problem(missing) }
            record = found
        } else if Self.isThere(record + "/config.worktree") {
            guard let found = lone.path(in: record, at: commit) else { throw .problem(.failed) }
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
        // There are many ways of writing a yes, and only Git knows them all.
        let promises = try run(
            prefix + ["config", "--includes", "--type=bool", "-z", "--get-regexp", "^remote\\..*\\.promisor$"], in: place,
            until: deadline, limit: GitPrograms.limit, .init(stop: stop)
        )
        let isNo = promises.data.split(separator: 0).allSatisfy { $0.suffix(6).elementsEqual("\nfalse".utf8) }
        guard promises.code == 1 || promises.code == 0 && isNo else { throw .problem(.partialClone) }
        let found = try read([])
        // One that stays on, for any reason, is found here and not when it runs.
        guard try read(found.programs.off).programs.isOff else { throw .problem(.needsPrograms) }
        return End(
            commit: commit, folder: folder, record: record, identity: identity, place: place, programs: found.programs,
            rules: IntegrationSettings(found.data, target: plan.targetBranch), head: folder.flatMap { _ in FileVersion(record + "/HEAD") },
            keepsModes: Self.keepsModes(place)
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
        // The disk of a Mac does not tell `Feat` from `feat`, unless both are there. The start goes by its bytes: an accent
        // right after the bar is one letter with it.
        let start = Data("branch refs/heads/".utf8)
        let open = answer.data.split(separator: 0).filter { field in
            guard field.starts(with: start) else { return false }
            let name = String(decoding: field.dropFirst(start.count), as: UTF8.self)
            guard name.lowercased() == target.lowercased() else { return false }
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
        else { throw .problem(deadline.remaining() > 0 ? .targetMissing : .timedOut) }
        guard worktree.folder == .ready else { throw .problem(worktree.folder == .denied ? .noAccess : .targetMissing) }
        guard worktree.creation == .done else { throw .problem(.targetBusy) }
        guard let folder = GitCommand.resolved(worktree.path) else { throw .problem(.targetMissing) }
        return folder
    }

    /// That Git only writes in the target and in its repository, and that nothing there would be lost or confused.
    private func confirmTarget(
        _ target: End, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(Refusal) {
        guard !isUnderway(in: repository.records.common) else { throw .problem(.targetBusy) }
        guard let folder = target.folder else { return }
        // There one lock is for all the branches, and Git would not get to write where the folder was.
        guard target.rules.keepsBranchesInFiles else { throw .problem(.unsupportedStorage) }
        guard access(folder, W_OK | X_OK) == 0 else { throw .problem(.noAccess) }
        for name in ["HEAD", "ORIG_HEAD", "index", "logs/HEAD", "logs/ORIG_HEAD"] {
            guard Self.isOwn(name, in: target.record) else { throw .problem(.failed) }
        }
        // Git writes there where the folder was, and one that is another name for a branch would take that branch along.
        guard try ask(["symbolic-ref", "--quiet", "ORIG_HEAD"], at: target, until: deadline).code == 1 else { throw .problem(.failed) }
        let steps = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply", "sequencer"]
        guard !steps.contains(where: { Self.isThere(target.record + "/" + $0) }) else { throw .problem(.targetBusy) }
        try confirmHead(target, is: plan.targetBranch, or: .targetBusy, until: deadline)

        guard !target.rules.isSparse, try showsEverything(target, until: deadline) else { throw .problem(.targetPartial) }
        guard try changedFiles(of: target, until: deadline) == [] else { throw .problem(.targetDirty) }
        guard !busyFolders().contains(where: { isInside($0, folder, repository) }) else { throw .problem(.targetTerminalRunning) }
    }

    /// That everything Git writes in its own folder stays in it, also the new objects and what it adds to a file. A file with
    /// more than one name would change in the other places too.
    private func confirmPlaces(_ common: String) throws(Refusal) {
        let digits = Array("0123456789abcdef"), objects = digits.flatMap { one in digits.map { "objects/\(one)\($0)" } }
        let folders = ["objects/pack", "objects/info", "reftable"] + objects
        let files = ["HEAD", "ORIG_HEAD", "index", "packed-refs", "logs/HEAD", "logs/refs/heads/" + plan.targetBranch]
        guard !folders.contains(where: { WorktreeCreation.hasLink(in: common, to: $0) }), files.allSatisfy({ Self.isOwn($0, in: common) }),
              !WorktreeCreation.hasLink(in: common, to: "refs/heads/" + plan.targetBranch) else { throw .problem(.failed) }
    }

    /// Whether the file is not there, or is one with a single name and no link on the way.
    private static func isOwn(_ path: String, in folder: String) -> Bool {
        guard !WorktreeCreation.hasLink(in: folder, to: path) else { return false }
        // An empty folder may be left from another branch, and Git takes it away.
        return WorktreeCreation.links(ofFile: folder + "/" + path) <= 1
    }

    /// Whether Git looks at every file. A small letter is of one that it was told to take as unchanged, and an `S` of one that
    /// it does not look at.
    private func showsEverything(_ end: End, until deadline: GitCommand.Deadline) throws(Refusal) -> Bool {
        let files = try demand(["ls-files", "-v", "-z"], at: end, until: deadline, limit: Self.metadataLimit).data
        let capitals = UInt8(ascii: "A")...UInt8(ascii: "Z")
        return files.split(separator: 0).allSatisfy { capitals.contains($0[$0.startIndex]) && $0[$0.startIndex] != UInt8(ascii: "S") }
    }

    /// The disks of a Mac keep whether a file can be run. On another one, only the repository knows whether to look.
    private static func keepsModes(_ folder: String) -> Bool {
        var info = statfs()
        guard statfs(folder, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_fstypename) { ["apfs", "hfs"].contains(String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)) }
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
        /// As Git itself says it, in what it keeps of where the branch was.
        var note: String

        /// What Git may tell of after everything went well. The folder of a submodule stays as it was, as in any merge:
        /// getting the other commit is up to the person.
        var left: Set<Data> { Set(changes.filter { $0.newMode == TreeChange.submodule }.map(\.path)) }
    }

    private func merge(_ ends: Ends) throws(Refusal) -> Merge {
        let deadline = GitCommand.Deadline(awakeFor: limits.contents)
        try confirmObjects(ends, until: deadline)
        return try inScratch(ends.target) { empty throws(Refusal) in try merge(ends, empty, until: deadline) }
    }

    /// Fails at the first file that is not here. Found while they are written, it would be too late.
    func confirmObjects(_ ends: Ends, until deadline: GitCommand.Deadline) throws(Refusal) {
        guard try ask(
            ["rev-list", "--objects", "--quiet", "--no-walk", ends.target.commit, ends.source.commit, "--"], at: ends.target, until: deadline
        ).code == 0 else { throw .problem(.filesMissing) }
    }

    /// Git tells the attributes of a file by an index and a folder. Those of the person do not have these commits.
    func inScratch<Value>(_ target: End, _ work: (Empty) throws(Refusal) -> Value) throws(Refusal) -> Value {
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
        return try work(empty)
    }

    private func merge(_ ends: Ends, _ empty: Empty, until deadline: GitCommand.Deadline) throws(Refusal) -> Merge {
        let target = ends.target, source = ends.source
        var tree = source.commit, conflicts: [ConflictFile] = []
        if !ends.isAhead { try confirmAuthor(target, until: deadline) }
        switch ends.isAhead ? Merged.tree(tree) : try mergedTree(ends, empty, until: deadline) {
        case .tree(let found):
            guard choices?.isEmpty != false else { throw .problem(.failed) }
            tree = found
        case .conflicts(let merge):
            conflicts = merge.files.map(\.shown)
            // Every one of them now, and not only when the person gets to it.
            try look(at: merge.files, ends, empty, until: deadline) { _ in }
            // The source in all of them writes, adds and takes away everything that any other choice would.
            let choices = choices ?? merge.files.map { ConflictChoice(path: $0.path, side: .source) }
            tree = try self.tree(of: merge, choosing: choices, empty, until: deadline)
        }
        let changes = try changes(from: target.commit, to: tree, target, until: deadline)
        let touched = Set(changes.map(\.path))
        for one in Set([target.commit, source.commit, tree]) {
            guard try files(IntegrationSettings.filtered, of: one, empty, until: deadline).isDisjoint(with: touched)
            else { throw .problem(.needsPrograms) }
        }
        if let folder = target.folder { try confirmFree(folder, changes, until: deadline) }
        if choices == nil, !conflicts.isEmpty {
            // Found only at the end, the person would have chosen for nothing.
            guard target.folder == nil || !Self.isThere(target.record + "/SQUASH_MSG") else { throw .problem(.targetBusy) }
            throw .conflicts(conflicts)
        }
        guard !ends.isAhead else { return Merge(commit: source.commit, changes: changes, note: "Fast-forward") }

        let answer = try demand(
            [
                "commit-tree", tree, "-p", target.commit, "-p", source.commit, "-m",
                "Merge branch '\(plan.sourceBranch)' into \(plan.targetBranch)",
            ],
            at: target, settings: Self.author, until: .init(awakeFor: limits.adding)
        )
        let commit = answer.text.trimmingCharacters(in: .newlines)
        guard GitCommand.isCommit(commit) else { throw .problem(.failed) }
        return Merge(commit: commit, changes: changes, note: "Merge made by the 'ort' strategy.")
    }

    private func confirmFree(_ folder: String, _ changes: [TreeChange], until deadline: GitCommand.Deadline) throws(Refusal) {
        let places = IntegrationPlaces(folder: folder, changes, until: deadline, stop)
        let areTaken: Bool, areOpen: Bool
        do throws(GitCommand.Failure) {
            areTaken = try places.areTaken()
            areOpen = try places.areOpen()
        } catch {
            throw Self.refusal(error)
        }
        guard !areTaken else { throw .problem(.wouldOverwrite) }
        guard areOpen else { throw .problem(.noAccess) }
    }

    /// A folder with nothing in it, and an index for one commit at a time.
    struct Empty {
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

        /// A file for Git to read, next to the index.
        func note(_ content: Data) throws(Refusal) -> String {
            let path = index + "-" + UUID().uuidString
            guard FileManager.default.createFile(atPath: path, contents: content, attributes: [.posixPermissions: 0o600])
            else { throw .problem(.noSpace) }
            return path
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

    enum Merged {
        case tree(String)
        case conflicts(ConflictedMerge)
    }

    func mergedTree(_ ends: Ends, _ empty: Empty, until deadline: GitCommand.Deadline) throws(Refusal) -> Merged {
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
        // It only talks when there is a conflict.
        let merge = (knowsAttributes ? ["--attr-source=" + target.commit] : []) + empty.end.prefix + ["merge-tree", "--write-tree", "-z"]
        let answer = try run(
            merge + [target.commit, source.commit], in: empty.folder, until: deadline, limit: Self.metadataLimit,
            .init(settings: empty.end.settings + Self.merging, stop: stop)
        )
        switch answer.code {
        case 0: break
        case 1:
            return .conflicts(try conflicts(
                answer, ends, empty, again: merge, knowsSides: version >= Self.firstWithSides, until: deadline
            ))
        // It does not know the option.
        case 129: throw .problem(.gitTooOld)
        default: throw Self.refusal(answer)
        }
        let tree = String(decoding: answer.data.prefix { $0 != 0 }, as: UTF8.self)
        guard GitCommand.isCommit(tree) else { throw .problem(.failed) }
        return .tree(tree)
    }

    /// Of the files that either side changed, the ones that are merged in some way of their own, by the attributes of either.
    private func specialMerges(
        _ wanted: [String], _ ends: Ends, _ empty: Empty, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> Set<Data> {
        let target = ends.target, commits = [target.commit, ends.source.commit]
        // Branches that were merged both ways have more than one.
        let bases = try demand(["merge-base", "--all", "--"] + commits, at: target, until: deadline).text.split(separator: "\n")
        var touched: Set<Data> = [], found: Set<Data> = []
        for base in bases {
            for commit in commits { touched.formUnion(try changes(from: String(base), to: commit, target, until: deadline).map(\.path)) }
        }
        for commit in commits { found.formUnion(try files(wanted, of: commit, empty, until: deadline)) }
        return found.intersection(touched)
    }

    func changes(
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
            ["ls-files", "-z", "--"] + patterns, at: empty.end, index: empty.index, until: deadline, limit: Self.metadataLimit
        )
        return Set(answer.data.split(separator: 0).map { Data($0) })
    }

    // MARK: Writing

    /// Git gets the branch and the worktree of the target ready first, and holds them until the end. With both held, everything
    /// is looked at again. Whatever ends this gives the branch up where it is.
    private func write(_ merge: Merge, _ seen: Ends, _ repository: WorktreeCreation.Repository) throws(Refusal) {
        let deadline = GitCommand.Deadline(awakeFor: limits.files)
        // Its settings may have changed while the objects were looked at.
        let ready = try end(seen.target.commit, seen.target.folder, repository, missing: .targetMissing, until: deadline.within(limits.check))
        let change = try hold(merge, ready, repository, until: deadline.within(limits.adding))
        defer { change.giveUp() }

        let ends = try look(repository, until: deadline.within(limits.check)), target = ends.target
        // With the same file saying the branch of the worktree all along, it is the one that Git holds.
        guard ends.isSame(as: seen) else { throw .problem(.failed) }
        if let folder = target.folder {
            guard target.head != nil, Self.isThere(target.record + "/HEAD.lock"), !Self.isThere(target.record + "/index.lock")
            else { throw .problem(.gitBusy) }
            // Of another merge, that waits for its commit.
            guard !Self.isThere(target.record + "/SQUASH_MSG") else { throw .problem(.targetBusy) }
            try confirmFree(folder, merge.changes, until: deadline.within(limits.contents))
        } else {
            // Git does not hold the worktrees that have another branch, and one of them may go to this one until the end.
            let short = deadline.within(limits.check)
            guard try targetFolder(try branches(repository, until: short), repository, short) == nil else { throw .problem(.failed) }
        }
        guard mayWrite() else { throw .problem(.cancelled) }
        // From here on it is one that nobody can ask: halfway is worse than late.
        var writer = self
        writer.stop = GitCommand.Stop()
        if target.folder != nil { try writer.fill(merge, target, until: deadline) }
        try writer.make(change, merge, target, repository, until: deadline.within(limits.adding))
        if target.folder != nil { clearMessage(merge, target) }
        let last = GitCommand.Deadline(awakeFor: limits.contents)
        guard IntegrationDisk.ask(until: last, { [writer] in
            (try? writer.confirmWritten(merge, target, repository, until: last)) != nil
        }) == true else { throw .problem(.unconfirmed) }
    }

    /// Nothing changed when it does not get there.
    private func hold(
        _ merge: Merge, _ target: End, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> GitCommand.BranchChange {
        let held: GitCommand.Held
        do throws(GitCommand.Failure) {
            held = try git.hold(
                plan.targetBranch, from: target.commit, to: merge.commit, note: "merge \(plan.sourceBranch): \(merge.note)", target.prefix,
                in: target.place, until: deadline, .init(settings: target.settings + Self.keeping(plan.targetBranch), stop: stop)
            )
        } catch {
            throw Self.refusal(error)
        }
        switch held {
        case .ready(let change): return change
        case .refused(let answer):
            let current = Self.commit(of: plan.targetBranch, try branches(repository, until: .init(awakeFor: limits.check)))
            guard let current else { throw .problem(.branchMissing) }
            guard current == target.commit else { throw .headChanged(current) }
            throw answer.complaint == nil ? .problem(.gitBusy) : Self.refusal(answer)
        }
    }

    /// The files of the target and its index, and nothing of its branch. Git looks at every file before the first one it
    /// writes, also at the ignored ones.
    private func fill(_ merge: Merge, _ target: End, until deadline: GitCommand.Deadline) throws(Refusal) {
        // The options of the branch go before the ones here and could choose another way of merging, which would leave out
        // the files of the source and still end well. One is always chosen here, over the one of `pull.twohead`.
        let settings = [
            ("branch.\(plan.targetBranch).mergeOptions", ""), ("merge.autoStash", "false"), ("gc.auto", "0"), ("maintenance.auto", "false"),
        ].map { (name: $0.0, value: $0.1) }
        let answer: GitCommand.Answer?, refusal: Refusal
        do throws(Refusal) {
            let found = try ask(
                [
                    "merge", "--quiet", "--squash", "--ff-only", "--no-overwrite-ignore", "-s", "ort", "--no-autostash", "--no-stat",
                    "--no-verify-signatures", merge.commit,
                ],
                at: target, settings: settings, until: deadline, isWriting: true
            )
            (answer, refusal) = (found, Self.refusal(found))
        } catch {
            (answer, refusal) = (nil, error)
        }
        if answer?.code == 0 {
            guard (try? isExactly(merge, target, until: deadline)) == true else { throw .problem(.targetUnfinished) }
            return
        }
        switch answer?.obstacle {
        case .changes: throw .problem(.targetDirty)
        case .untracked: throw .problem(.wouldOverwrite)
        case nil: break
        }
        // It may have ended before the first file, and only the folder tells. One that did not end by itself leaves its lock.
        let short = GitCommand.Deadline(awakeFor: limits.check)
        guard IntegrationDisk.ask(until: short, {
            (answer != nil || !Self.isThere(target.record + "/index.lock")) && (try? isUntouched(merge, target, until: short)) == true
        }) == true else { throw .problem(.targetUnfinished) }
        throw refusal
    }

    /// Whether the folder and its index are as they were.
    private func isUntouched(_ merge: Merge, _ target: End, until deadline: GitCommand.Deadline) throws(Refusal) -> Bool {
        guard !Self.isThere(target.record + "/SQUASH_MSG") else { return false }
        guard try changedFiles(of: target, untracked: "all", until: deadline) == [] else { return false }
        // A new file that is ignored is in no list.
        try confirmFree(target.place, merge.changes, until: deadline)
        return true
    }

    /// Whether the index has the new commit, and the files are the ones of the index. A new file of the person is in nobody's
    /// way.
    private func isExactly(_ merge: Merge, _ target: End, until deadline: GitCommand.Deadline) throws(Refusal) -> Bool {
        try confirmHead(target, is: plan.targetBranch, or: .targetUnfinished, until: deadline)
        guard try ask(["diff-index", "--cached", "--quiet", merge.commit, "--"], at: target, until: deadline).code == 0 else { return false }
        return try written(merge, target, until: deadline) != nil
    }

    /// The files that Git would take for changed right after it wrote them itself, as one with the line breaks of Windows that
    /// its attributes do not want there. `nil` when any other file is not as in the index, or one of these is not as Git wrote
    /// it.
    private func written(_ merge: Merge, _ target: End, until deadline: GitCommand.Deadline) throws(Refusal) -> Set<Data>? {
        // Unlike `diff-files`, it looks inside a file that was only touched.
        let answer = try demand(
            [
                "diff", "--raw", "-z", "--no-abbrev", "--no-ext-diff", "--no-textconv", "--no-renames", "--ignore-submodules=dirty",
                "-O/dev/null", "--",
            ],
            at: target, until: deadline, limit: Self.metadataLimit
        )
        guard let found = TreeChange.parse(answer.data) else { throw .problem(.failed) }
        let changed = found.filter { !merge.left.contains($0.path) }
        guard !changed.isEmpty else { return [] }
        // A tree may have the same name twice.
        let known = Dictionary(merge.changes.map { ($0.path, $0) }) { $1 }
        guard changed.allSatisfy({ file in
            // The index has the one of the merge, and only what is in the file is another thing.
            file.isFile && file.oldMode == file.newMode && known[file.path]?.newMode == file.oldMode
                && known[file.path]?.newObject == file.oldObject
        }), try areAsWritten(changed, target, until: deadline) else { return nil }
        return Set(changed.map(\.path))
    }

    /// Whether each file has what Git puts in a folder for it. Nothing of them stays in memory: both sides are read a little at
    /// a time, as if all the files were one.
    private func areAsWritten(_ files: [TreeChange], _ target: End, until deadline: GitCommand.Deadline) throws(Refusal) -> Bool {
        guard let folder = target.folder else { return false }
        let name = UUID().uuidString, line = UInt8(ascii: "\n"), end = UInt8(ascii: "\r"), spaces = Data(" \t".utf8)
        // Git gets one file in each line, and would take these for the end of it.
        guard !files.contains(where: { $0.path.contains(line) || $0.path.last == end }) else { return false }
        let onDisk = IntegrationDisk.ask(until: deadline) { () -> (hash: SHA256.Digest, size: Int)? in
            var hasher = SHA256(), size = 0
            for file in files {
                let start = Data("\(name) \(file.oldObject)\n".utf8)
                hasher.update(data: start)
                guard let length = IntegrationDisk.read(file.path, in: folder, until: deadline, { hasher.update(bufferPointer: $0) })
                else { return nil }
                hasher.update(data: Data([line]))
                let (total, isTooLarge) = size.addingReportingOverflow(start.count + 1)
                let (sum, isLarger) = total.addingReportingOverflow(length)
                guard !isTooLarge, !isLarger else { return nil }
                size = sum
            }
            return (hasher.finalize(), size)
        } ?? nil
        guard let onDisk else { return false }
        var hasher = SHA256()
        // It would lose a space at the start of a name.
        let input = files.reduce(into: Data()) { all, file in
            all += Data("\(file.oldObject) \(spaces.contains(file.path[0]) ? "./" : "")".utf8) + file.path + [line]
        }
        let answer: GitCommand.Answer
        do throws(GitCommand.Failure) {
            answer = try git.run(
                target.prefix + ["cat-file", "--batch=\(name) %(objectname)", "--filters"], in: target.place, until: deadline,
                limit: onDisk.size, .init(settings: target.settings, stop: stop, input: input, consumeOutput: { hasher.update(data: $0) })
            )
        } catch .tooMuch {
            return false
        } catch {
            throw Self.refusal(error)
        }
        return answer.code == 0 && hasher.finalize() == onDisk.hash
    }

    /// Git leaves a message for the commit that the person would still make, and there is none to make. Only the one of this
    /// merge: Git starts it always in the same way, in its own words.
    private func clearMessage(_ merge: Merge, _ target: End) {
        let path = target.record + "/SQUASH_MSG", start = Data("Squashed commit of the following:\n\ncommit \(merge.commit)\n".utf8)
        IntegrationDisk.ask(until: .init(awakeFor: limits.check)) {
            guard let mark = FileVersion(path), let file = FileHandle(forReadingAtPath: path) else { return }
            defer { try? file.close() }
            guard (try? file.read(upToCount: start.count)) == start, FileVersion(path) == mark else { return }
            unlink(path)
        }
    }

    /// The branch, that Git already holds. In any doubt, the branch itself tells whether it moved.
    private func make(
        _ change: GitCommand.BranchChange, _ merge: Merge, _ target: End, _ repository: WorktreeCreation.Repository,
        until deadline: GitCommand.Deadline
    ) throws(Refusal) {
        let refusal: Refusal
        do throws(GitCommand.Failure) {
            guard let answer = try change.make(until: deadline) else { return }
            refusal = Self.refusal(answer)
        } catch {
            refusal = Self.refusal(error)
        }
        let current: String?, hasMoved: Bool
        do throws(Refusal) {
            current = Self.commit(of: plan.targetBranch, try branches(repository, until: .init(awakeFor: limits.check)))
            hasMoved = try current.map { commit throws(Refusal) in try self.hasMoved(to: merge.commit, commit, target) } ?? false
        } catch {
            throw .problem(.unconfirmed)
        }
        if hasMoved { return }
        // Somebody else moved it as soon as Git let it go.
        guard target.folder == nil else { throw .problem(current == target.commit ? .targetUnfinished : .unconfirmed) }
        guard let current else { throw .problem(.branchMissing) }
        throw current == target.commit ? refusal : .headChanged(current)
    }

    /// Also when somebody already made another commit over it.
    private func hasMoved(to commit: String, _ current: String, _ target: End) throws(Refusal) -> Bool {
        if current == commit { return true }
        if current == target.commit { return false }
        let answer = try ask(["merge-base", "--is-ancestor", commit, current], at: target, until: .init(awakeFor: limits.check))
        guard answer.isYesOrNo else { throw Self.refusal(answer) }
        return answer.code == 0
    }

    /// The change is made. What cannot be read now only cannot be confirmed.
    private func confirmWritten(
        _ merge: Merge, _ target: End, _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(Refusal) {
        do throws(Refusal) {
            let branches = try branches(repository, until: deadline)
            guard let current = Self.commit(of: plan.targetBranch, branches), try hasMoved(to: merge.commit, current, target)
            else { throw .problem(.unconfirmed) }
            // Another worktree that went to the branch right before would have the files of the old commit.
            guard try targetFolder(branches, repository, deadline) == target.folder else { throw .problem(.unconfirmed) }
            guard target.folder != nil else { return }
            try confirmHead(target, is: plan.targetBranch, or: .unconfirmed, until: deadline)
            guard let found = try changedFiles(of: target, untracked: "no", until: deadline) else { throw .problem(.unconfirmed) }
            let changed = Set(found).subtracting(merge.left)
            guard !changed.isEmpty else { return }
            guard try written(merge, target, until: deadline)?.isSuperset(of: changed) == true else { throw .problem(.unconfirmed) }
        } catch {
            throw .problem(.unconfirmed)
        }
    }

    // MARK: Git

    static let metadataLimit = 8 << 20

    private struct Version: Comparable {
        var major: Int, minor: Int

        static func < (one: Version, other: Version) -> Bool { (one.major, one.minor) < (other.major, other.minor) }
    }

    /// `merge-tree --write-tree`, then `--attr-source`, and then `merge-tree -X`.
    private static let firstMergingTrees = Version(major: 2, minor: 38), firstWithAttributes = Version(major: 2, minor: 41)
    private static let firstWithSides = Version(major: 2, minor: 43)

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
        index: String? = nil, input: String? = nil, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        isWriting: Bool = false
    ) throws(Refusal) -> GitCommand.Answer {
        try run(end.prefix + arguments, in: end.place, until: deadline, limit: limit, .init(
            settings: end.settings + settings + Self.keeping(branch), index: index, inputFile: input, stop: stop, isWriting: isWriting
        ))
    }

    /// Of a command that has to go well.
    @discardableResult
    func demand(
        _ arguments: [String], at end: End, settings: [(name: String, value: String)] = [], keeping branch: String = "",
        index: String? = nil, input: String? = nil, until deadline: GitCommand.Deadline, limit: Int = 64 << 10
    ) throws(Refusal) -> GitCommand.Answer {
        let answer = try ask(
            arguments, at: end, settings: settings, keeping: branch, index: index, input: input, until: deadline, limit: limit
        )
        guard answer.code == 0 else { throw Self.refusal(answer) }
        return answer
    }

    static func refusal(_ answer: GitCommand.Answer) -> Refusal {
        switch answer.complaint {
        case .noSpace: .problem(.noSpace)
        case .busy: .problem(.gitBusy)
        case .denied: .problem(.noAccess)
        case nil: .problem(.failed)
        }
    }

    static func refusal(_ failure: GitCommand.Failure) -> Refusal {
        switch failure {
        case .late: .problem(.timedOut)
        case .stopped: .problem(.cancelled)
        case .tooMuch: .problem(.tooLarge)
        case .notStarted, .killed: .problem(.failed)
        }
    }
}
