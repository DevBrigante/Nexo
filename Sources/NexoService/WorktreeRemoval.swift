import Foundation
import NexoProtocol

/// Takes one worktree to the Trash, with everything in it, and its record out of Git. The branch and its commits stay.
///
/// Nexo deletes nothing here, and neither does Git: by the time it takes the record away, the folder is already in the Trash.
/// The repository may come from anyone, and none of its programs runs.
///
/// Blocks its thread until it is done.
struct WorktreeRemoval: GitWorker {
    let git: GitCommand
    /// As Git has it.
    let folder: String
    let claim: WorktreeClaim
    var limits = WorktreeCreation.Limits()
    let stop: GitCommand.Stop
    /// Why the terminals do not let this folder go. `nil` when none has to do with it.
    let terminals: (_ folder: String) -> RemovalProblem?

    /// What is there. The person confirms this, and nothing else.
    struct Found: Sendable {
        var branch: String
        var commit: String
        var ignored: [String]
        /// Of the folder in its disk.
        var number: UInt64
        /// Of everything in the folder and in its record. Only means something to this service.
        var contents: Int
        /// The other worktrees in the list of Git.
        var others: Set<String>
        /// The programs of the project, turned off.
        var off: [(name: String, value: String)]

        /// Another worktree may come and go meanwhile.
        func isSame(as other: Found) -> Bool {
            branch == other.branch && commit == other.commit && ignored == other.ignored && number == other.number
                && contents == other.contents
        }
    }

    enum Look: Sendable {
        case found(Found)
        case blocked(RemovalProblem, branch: String?)
    }

    enum Ending: Equatable {
        /// `isWhole` when everything around it is as it should be.
        case trashed(isWhole: Bool)
        /// It went back, or never left.
        case changed, refused
        case stranded(StrandedFolder)
    }

    // MARK: Before anything is moved

    /// Changes nothing.
    func look() -> Look {
        var branch: String?
        do throws(RemovalProblem) {
            return .found(try look(&branch))
        } catch {
            return .blocked(error, branch: branch)
        }
    }

    private func look(_ branch: inout String?) throws(RemovalProblem) -> Found {
        guard GitCommand.isPath(folder), let repository = WorktreeCreation.Repository(project: claim.project),
              let project = GitCommand.resolved(claim.project) else { throw .git(.other) }
        guard !WorktreeCreation.hasLink(in: "", to: folder) else { throw .linked }
        switch repository.records.owner(of: folder) {
        case .main: throw .mainWorktree
        case .linked(let identity): guard identity == claim.identity else { throw .gone }
        case .other: throw .gone
        case .unreadable: throw .git(.denied)
        }
        guard let record = WorktreeRecords.record(of: folder) else { throw .gone }
        branch = Self.branch(ofRecord: record)
        guard FolderPlace.rest(of: project, in: folder) == nil else { throw .projectWorktree }
        if let problem = terminals(folder) { throw problem }
        try Self.judge(record: record)

        // What changes after this is found in the folder, on its way to the Trash.
        let deadline = GitCommand.Deadline(awakeFor: limits.contents), contents = try contents(folder, record, until: deadline)
        // The name of what goes along to the Trash.
        guard !Departure.isThere(folder + "/" + RecordCopy.name) else { throw .extraRecord }
        var info = stat(), above = stat()
        guard lstat(folder, &info) == 0, lstat(folder + "/..", &above) == 0 else { throw .gone }
        guard info.st_dev == above.st_dev else { throw .hasDisk }

        let told: Told
        do throws(WorktreeProblem) {
            told = try ask(repository, record, until: deadline)
        } catch {
            throw .git(error)
        }
        guard let reference = told.reference else { throw .detached }
        // By the bytes, as Git does. Without a commit there is no branch to stay.
        guard let kept = told.branches.first(where: { $0.isUsable && "refs/heads/\($0.name)".utf8.elementsEqual(reference.utf8) }),
              // Git finds the worktree by its folder.
              told.worktrees.count(where: { $0.lowercased() == folder.lowercased() }) == 1, told.worktrees.contains(folder)
        else { throw .git(.other) }
        branch = kept.name
        let others = Set(told.worktrees).subtracting([folder])
        // Also without its `.git`, which the person may have taken away.
        guard !others.contains(where: { FolderPlace.rest(of: $0, in: folder) != nil }) else { throw .hasRepository }
        // Any with `refs/` is only of this worktree, and would leave with it.
        try Self.judge(told.references)
        guard !told.isSparse else { throw .hiddenFiles }
        let index = try Self.judge(index: told.index)
        // Also one that was only taken out of the index. Git does not tell it with the other changes.
        guard !told.hadSubmodule else { throw .hasSubmodule }
        guard contents.repositories.allSatisfy(isCache) else { throw .hasRepository }
        guard !told.isFiltered else { throw .git(.needsPrograms) }
        let status: Data
        do throws(WorktreeProblem) {
            status = try told.askStatus()
        } catch {
            throw .git(error)
        }
        let ignored = try Self.judge(status: status)
        try judge(contents, index: index, ignored: ignored)
        return Found(
            branch: kept.name, commit: kept.commit, ignored: ignored, number: UInt64(info.st_ino), contents: contents.hash,
            others: others, off: told.off
        )
    }

    /// Of a worktree that is in the middle of something.
    private static let operations: Set = [
        "MERGE_HEAD", "MERGE_AUTOSTASH", "CHERRY_PICK_HEAD", "REVERT_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply", "sequencer",
        "NOTES_MERGE_REF", "NOTES_MERGE_PARTIAL",
    ]
    /// What Git leaves there with nothing underway. The last ones stay after a rebase or a conflict that is over.
    private static let usual: Set = [
        "HEAD", "index", "gitdir", "commondir", "logs", "refs", "reftable", "config.worktree", "info", "modules", "ORIG_HEAD",
        "FETCH_HEAD", "COMMIT_EDITMSG", "MERGE_MSG", "SQUASH_MSG", "TAG_EDITMSG", "NOTES_EDITMSG", "EDIT_DESCRIPTION", "MERGE_RR",
        "REBASE_HEAD", "AUTO_MERGE", "NOTES_MERGE_WORKTREE",
    ]

    /// Whatever is not known to be of no use may be the work of somebody, as what another program keeps there.
    private static func judge(record: String) throws(RemovalProblem) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: record) else { throw .git(.denied) }
        guard !names.contains("locked") else { throw .locked }
        try judge(names)
        // These two stay behind, empty.
        for (name, problem) in [("modules", RemovalProblem.hasSubmodule), ("NOTES_MERGE_WORKTREE", .operationUnderway)] {
            guard !names.contains(name) || (try? FileManager.default.contentsOfDirectory(atPath: record + "/" + name)) == []
            else { throw problem }
        }
    }

    /// Of files, or of references that newer repositories keep without a file for each.
    private static func judge(_ names: [String]) throws(RemovalProblem) {
        guard operations.isDisjoint(with: names) else { throw .operationUnderway }
        guard !names.contains(where: { $0.hasSuffix(".lock") }) else { throw .git(.gitBusy) }
        guard names.allSatisfy({ usual.contains($0) || $0.hasPrefix("sharedindex.") || RecordCopy.isOfMonitor($0) })
        else { throw .extraRecord }
    }

    /// Only for the window to name it before Git is asked.
    private static func branch(ofRecord record: String) -> String? {
        let prefix = "ref: "
        // Then the file says nothing.
        guard !Departure.isThere(record + "/reftable"), let head = LocalGit.content(of: record + "/HEAD"), head.hasPrefix(prefix)
        else { return nil }
        return LocalGit.branchName(ofReference: String(head.dropFirst(prefix.count)))
    }

    private struct Contents {
        var hash = 0
        /// Everything in the folder that is not a folder.
        var files: [String] = []
        var repositories: Set<String> = []
    }

    /// Everything on the disk below the folder and its record, by name, kind, size, date and number. What is in the files is
    /// not read, and no link is followed. The folder may be somewhere else by now.
    private func contents(
        _ folder: String, _ record: String, until deadline: GitCommand.Deadline
    ) throws(RemovalProblem) -> Contents {
        var hasher = Hasher(), found = Contents()
        for root in [folder, record] {
            var info = stat(), left = [""]
            guard lstat(root, &info) == 0 else { throw .gone }
            let disk = info.st_dev
            while let inside = left.popLast() {
                if stop.isAsked { throw .git(.interrupted) }
                guard deadline.remaining() > 0 else { throw .git(.tooSlow) }
                guard let names = try? FileManager.default.contentsOfDirectory(atPath: root + inside) else { throw .git(.denied) }
                // One without a folder of files has these.
                if root == folder, !inside.isEmpty,
                   Set(["HEAD", "objects", "refs"]).isSubset(of: names) || names.contains(where: Self.isGit) {
                    found.repositories.insert(inside.hasSuffix("/.git") ? String(inside.dropLast(5)) : inside)
                }
                for name in names.sorted() where root == folder || !inside.isEmpty || !RecordCopy.isOfMonitor(name) {
                    let path = inside + "/" + name
                    // Taken away right now, by somebody who still works there.
                    guard lstat(root + path, &info) == 0 else { throw .git(.other) }
                    guard info.st_dev == disk else { throw .hasDisk }
                    hasher.combine(path)
                    hasher.combine(info.st_mode)
                    hasher.combine(info.st_size)
                    hasher.combine(info.st_ino)
                    // Git gives this one a new date whenever it reads it, and its name already comes from what is in it.
                    if root == folder || !path.hasPrefix("/sharedindex.") {
                        hasher.combine(info.st_mtimespec.tv_sec)
                        hasher.combine(info.st_mtimespec.tv_nsec)
                    }
                    if info.st_mode & S_IFMT == S_IFDIR {
                        left.append(path)
                    } else if root == folder, path != "/.git" {
                        found.files.append(String(path.dropFirst()))
                    }
                }
            }
        }
        found.hash = hasher.finalize()
        return found
    }

    private static func isGit(_ name: String) -> Bool { name.lowercased() == ".git" }

    /// Git may not see a file that is there, or take two for the same one. The person sees every file of the folder in the
    /// list, or it is in the commit. Swift compares the names as the disk of a Mac does, whatever way an accent is written.
    private func judge(_ contents: Contents, index: [String], ignored: [String]) throws(RemovalProblem) {
        func written(_ name: String) -> String { tellsCase ? name : name.lowercased() }
        let known = Set((index + ignored).map(written))
        func isInIgnoredFolder(_ path: String) -> Bool {
            path.indices.contains { path[$0] == "/" && known.contains(written(String(path[...$0]))) }
        }
        var seen: Set<String> = []
        for file in contents.files where !isInIgnoredFolder(file) {
            guard known.contains(written(file)), seen.insert(file.lowercased()).inserted else { throw .hiddenFiles }
        }
    }

    /// The clones that SwiftPM and Xcode make again by themselves. One that somebody made a worktree of is not only that.
    private func isCache(_ repository: String) -> Bool {
        let parts = GitCommand.parts(repository).suffix(3)
        guard parts.count == 3, [".build", "SourcePackages"].contains(parts.first!),
              ["checkouts", "repositories"].contains(parts.dropFirst().first!)
        else { return false }
        var place = folder + repository, info = stat()
        if lstat(place + "/.git", &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { return false }
            place += "/.git"
        }
        guard Departure.isThere(place + "/worktrees") else { return true }
        return (try? FileManager.default.contentsOfDirectory(atPath: place + "/worktrees")) == []
    }

    /// Whether the disk takes `a` and `A` for two files.
    private var tellsCase: Bool { pathconf(folder, _PC_CASE_SENSITIVE) != 0 }

    // MARK: What Git tells

    private struct Told {
        /// `nil` without a branch.
        var reference: String?
        var branches: [BranchRecord]
        var worktrees: [String]
        var index: Data
        /// The commit has one that the index does not have.
        var hadSubmodule: Bool
        var isFiltered: Bool
        var isSparse: Bool
        /// The ones that no other worktree has.
        var references: [String]
        /// Every change. Git reads the files for it, and in a submodule it would do as the settings of that one say. So only when
        /// there is none, no other repository and no filter.
        var askStatus: () throws(WorktreeProblem) -> Data
        /// Of the project and of the worktree.
        var off: [(name: String, value: String)]
    }

    private static let listLimit = 64 << 20

    private func ask(
        _ repository: WorktreeCreation.Repository, _ record: String, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> Told {
        // The worktree may have settings of its own, and the project too.
        let place = ["--git-dir", record, "--work-tree", folder]
        let programs = try programs(in: folder, of: place, until: deadline)
        let off = try self.programs(in: repository.top, until: deadline).off + programs.off
        guard !programs.isPartialClone else { throw .filesMissing }
        // Nothing of what the repository says about the disk, and nothing that Git keeps of the last time. With any of these,
        // a file that was changed may pass for one that was not.
        let strict = [
            ("core.untrackedCache", "false"), ("core.trustctime", "true"), ("core.checkStat", "default"), ("core.fileMode", "true"),
            ("core.symlinks", "true"), ("core.ignoreStat", "false"), ("core.ignoreCase", tellsCase ? "false" : "true"),
        ]
        func list(_ arguments: [String]) throws(WorktreeProblem) -> Data {
            try demand(
                place + arguments, in: folder, until: deadline, limit: Self.listLimit, settings: programs.off + strict
            ).data
        }
        // Only a repository that keeps the references together has no file for these, and only a newer Git reads one.
        let together = Departure.isThere(record + "/reftable") ? ["--include-root-refs", "[A-Z]*"] : []
        let head = try ask(place + ["symbolic-ref", "--quiet", "HEAD"], in: folder, until: deadline)
        guard head.isYesOrNo else { throw .other }
        let filtered = programs.filteredFiles
        return Told(
            reference: head.code == 0 ? head.text.trimmingCharacters(in: .newlines) : nil,
            branches: try branches(repository, until: deadline), worktrees: try worktrees(repository, until: deadline),
            index: try list(["ls-files", "-v", "--stage", "-z"]),
            hadSubmodule: try list([
                "diff-index", "--cached", "--raw", "-z", "--no-renames", "--ignore-submodules=dirty", "HEAD", "--",
            ]).split(separator: 0).contains { $0.starts(with: Data(":160000 ".utf8)) },
            isFiltered: filtered.isEmpty ? false : try !list(["ls-files", "-z", "--"] + filtered).isEmpty,
            isSparse: programs.isSparse,
            references: String(decoding: try list(
                ["for-each-ref", "--format=%(refname)", "refs/bisect", "refs/worktree", "refs/rewritten"] + together
            ), as: UTF8.self).split(separator: "\n").map(String.init),
            askStatus: { () throws(WorktreeProblem) in
                try list([
                    "status", "--porcelain", "-z", "--untracked-files=all", "--ignored=matching", "--ignore-submodules=all",
                    "--no-renames",
                ])
            },
            off: off
        )
    }

    private func branches(
        _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> [BranchRecord] {
        let found: [BranchRecord]?
        do throws(GitCommand.Failure) {
            found = try git.branchRecords(of: repository.top, until: deadline, stop: stop)
        } catch {
            throw WorktreeProblem(error)
        }
        guard let found else { throw .other }
        return found
    }

    /// The folder of every one, also of those that are gone.
    private func worktrees(
        _ repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> [String] {
        let prefix = Data("worktree ".utf8)
        return try demand(["worktree", "list", "--porcelain", "-z"], in: repository.top, until: deadline, limit: 1 << 20)
            .data.split(separator: 0).filter { $0.starts(with: prefix) }
            .map { String(decoding: $0.dropFirst(prefix.count), as: UTF8.self) }
    }

    /// For each file, a letter, its kind, a tab and its name, which is the answer. In lower case, Git was told to take it as
    /// unchanged. An `S` was left out of the folder.
    private static func judge(index: Data) throws(RemovalProblem) -> [String] {
        var names: [String] = []
        for file in index.split(separator: 0) {
            guard let letter = file.first, letter != UInt8(ascii: "S"), !(UInt8(ascii: "a")...UInt8(ascii: "z")).contains(letter)
            else { throw .hiddenFiles }
            if file.dropFirst(2).starts(with: Data("160000 ".utf8)) { throw .hasSubmodule }
            guard let tab = file.firstIndex(of: UInt8(ascii: "\t")), let name = String(validating: file[(tab + 1)...], as: UTF8.self)
            else { throw .git(.other) }
            names.append(name)
        }
        return names
    }

    /// Two letters, a space and the name. Answers the ignored ones, when there is nothing else.
    private static func judge(status: Data) throws(RemovalProblem) -> [String] {
        var ignored: [String] = [], files = 0, untracked = 0
        for file in status.split(separator: 0) {
            switch String(decoding: file.prefix(3), as: UTF8.self) {
            case "!! ":
                guard let name = String(validating: file.dropFirst(3), as: UTF8.self) else { throw .git(.other) }
                ignored.append(name)
            case "?? ": untracked += 1
            default: files += 1
            }
        }
        guard files + untracked == 0 else { throw .changes(files: files, untracked: untracked) }
        guard ignored.count <= RemovalPreview.ignoredLimit else { throw .tooManyIgnored }
        return ignored
    }

    // MARK: Moving

    /// With `found` seen right before this, and the repository and the folder reserved. The folder is at every moment whole in
    /// one of three places, and the journal knows how to take it back from the second one: its own, beside it, or the Trash.
    func remove(_ found: Found, as id: UUID, _ journal: RemovalJournal, _ moves: FolderMoves) -> Ending {
        guard !stop.isAsked, let repository = WorktreeCreation.Repository(project: claim.project),
              let record = WorktreeRecords.record(of: folder) else { return .changed }
        let departure = Departure(id: id, folder: folder, moves: moves)
        guard journal.write(departure, found.number, .leaving) else { return .refused }
        func comeBack(_ ending: Ending) -> Ending {
            guard departure.comeBack() else {
                _ = journal.write(departure, found.number, .told)
                return .stranded(StrandedFolder(folder: folder, place: departure.place))
            }
            journal.remove(id)
            return ending
        }
        guard departure.leave(found.number) else {
            // macOS said no, and it went.
            if departure.isWaiting { return comeBack(.changed) }
            departure.tidy()
            journal.remove(id)
            return .refused
        }
        // What Git gets for this worktree between the copy and the end is lost, and nothing else: its folder is not there
        // anymore, and only a command that is told of the record by name would write in it.
        guard isStill(found, in: departure.place, record) else { return comeBack(.changed) }
        guard departure.pack(record), journal.write(departure, found.number, .trashing) else { return comeBack(.refused) }
        let trashed = (try? moves.trash(departure.place)) ?? nil
        guard trashed != nil, !departure.isWaiting else {
            if departure.isWaiting { return comeBack(.refused) }
            // Git keeps the worktree, and the next service goes on telling that nobody knows where it is.
            _ = journal.write(departure, found.number, .leaving)
            return .stranded(StrandedFolder(folder: folder, place: nil))
        }
        departure.tidy()
        // From here on the next service has nothing to take back.
        journal.remove(id)
        return .trashed(isWhole: (try? forget(found, repository)) != nil)
    }

    private func isStill(_ found: Found, in place: String, _ record: String) -> Bool {
        var info = stat()
        guard lstat(place, &info) == 0, UInt64(info.st_ino) == found.number, terminals(place) == nil else { return false }
        return (try? contents(place, record, until: .init(awakeFor: limits.contents)).hash) == found.contents
    }

    /// Git takes only the record of this worktree away, because the folder is gone. It would delete a folder that came back
    /// right now, so it also gets a setting that stops it there: it asks for the changes of that folder first, and with this
    /// it cannot.
    private func forget(_ found: Found, _ repository: WorktreeCreation.Repository) throws(WorktreeProblem) {
        let deadline = GitCommand.Deadline(awakeFor: limits.adding)
        try demand(
            ["worktree", "remove", "--", folder], in: repository.top, until: deadline,
            settings: found.off + [("status.showUntrackedFiles", "nexo")], isWriting: true
        )
        let left = try worktrees(repository, until: deadline)
        guard !left.contains(folder), found.others.isSubset(of: left),
              try branches(repository, until: deadline).contains(where: { $0.isNamed(found.branch) && $0.commit == found.commit })
        else { throw .other }
    }
}
