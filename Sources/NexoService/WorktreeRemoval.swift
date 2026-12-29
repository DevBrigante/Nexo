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
        /// Of the folder.
        var mark: FileMark
        /// Of everything in the folder and in its record. Only means something to this service.
        var contents: Int
        /// The other worktrees in the list of Git.
        var others: Set<String>
        /// The programs of the project, turned off.
        var off: [(name: String, value: String)]

        /// Another worktree may come and go meanwhile.
        func isSame(as other: Found) -> Bool {
            branch == other.branch && commit == other.commit && ignored == other.ignored && mark == other.mark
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
        // Git follows one in the place of `.git` too, and it would go to the Trash alone.
        guard !WorktreeCreation.hasLink(in: "", to: folder), !WorktreeCreation.hasLink(in: folder, to: ".git") else { throw .linked }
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
        let deadline = GitCommand.Deadline(awakeFor: limits.contents)
        guard let own = OpenFolder(record), let whole = OpenFolder(folder) else { throw .git(.denied) }
        try judge(own, until: deadline)
        guard whole.kind(of: ".git") == S_IFREG else { throw .linked }

        // What changes after this is found in the folder, on its way to the Trash.
        let contents = try contents(folder, record, until: deadline)
        // The name of what goes along to the Trash.
        guard !Departure.isThere(folder + "/" + RecordCopy.name) else { throw .extraRecord }
        var info = stat(), above = stat()
        guard lstat(folder, &info) == 0, lstat(folder + "/..", &above) == 0, let mark = FileMark(folder) else { throw .gone }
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
        let (ignored, finder) = try Self.judge(status: status)
        try judge(contents, known: index + ignored + finder)
        return Found(
            branch: kept.name, commit: kept.commit, ignored: ignored, mark: mark, contents: contents.hash,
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
    private func judge(_ record: OpenFolder, until deadline: GitCommand.Deadline) throws(RemovalProblem) {
        guard let names = try names(of: record, recordPatience(until: deadline)) else { throw .git(.denied) }
        guard !names.contains("locked") else { throw .locked }
        try Self.judge(names.filter { !RecordCopy.isOfMonitor($0, in: record) })
        // These two stay behind, empty.
        for (name, problem) in [("modules", RemovalProblem.hasSubmodule), ("NOTES_MERGE_WORKTREE", .operationUnderway)] {
            guard names.contains(name) else { continue }
            guard let folder = OpenFolder(name, in: record), try self.names(of: folder, recordPatience(until: deadline)) == []
            else { throw problem }
        }
    }

    private func recordPatience(until deadline: GitCommand.Deadline) -> Patience {
        Patience(until: deadline, stop, entries: RecordCopy.entryLimit, orElse: .extraRecord)
    }

    private func names(of folder: OpenFolder, _ patience: Patience) throws(RemovalProblem) -> [String]? {
        try folder.names { () throws(RemovalProblem) in try patience.countEntry() }
    }

    /// Of files, or of references that newer repositories keep without a file for each.
    private static func judge(_ names: [String]) throws(RemovalProblem) {
        guard operations.isDisjoint(with: names) else { throw .operationUnderway }
        guard !names.contains(where: { $0.hasSuffix(".lock") }) else { throw .git(.gitBusy) }
        guard names.allSatisfy({ usual.contains($0) || $0.hasPrefix("sharedindex.") }) else { throw .extraRecord }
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
        let patience = Patience(until: deadline, stop, entries: limits.entries, orElse: .tooManyFiles)
        try lookInto(folder, patience, &hasher) { path, info in
            if info.st_mode & S_IFMT != S_IFDIR, path != ".git" { found.files.append(path) }
        } eachFolder: { path, names in
            func has(_ name: String) -> Bool { names.contains { $0.utf8.count == name.utf8.count && $0.lowercased() == name } }
            // One without a folder of files has these. The disk of a Mac does not tell the capital letters.
            guard !path.isEmpty, has(".git") || ["head", "objects", "refs"].allSatisfy(has) else { return }
            let parts = GitCommand.parts(path)
            found.repositories.insert((parts.last?.lowercased() == ".git" ? parts.dropLast() : parts[...]).joined(separator: "/"))
        }
        var left = off_t(RecordCopy.sizeLimit), hasReference = false, isTogether = false
        try lookInto(
            record, recordPatience(until: deadline), &hasher, outside: RecordCopy.isOfMonitor
        ) { path, info throws(RemovalProblem) in
            let kind = info.st_mode & S_IFMT
            // Anything else could not be copied, and leads somewhere or waits for somebody.
            guard [S_IFDIR, S_IFREG].contains(kind) else { throw .extraRecord }
            if kind == S_IFREG {
                // A file may say any size without having it.
                guard 0...left ~= info.st_size else { throw .extraRecord }
                left -= info.st_size
            }
            if path == "reftable" { isTogether = true }
            if kind != S_IFDIR, GitCommand.parts(path).first == "refs" { hasReference = true }
        }
        // Git says nothing about a reference that leads nowhere, and it is only of this worktree. One that keeps them together
        // leaves a file here for the programs that do not know it.
        guard !hasReference || isTogether else { throw .extraRecord }
        found.hash = hasher.finalize()
        return found
    }

    /// The paths start after `root`, without a bar. What is `outside` goes with nothing.
    private func lookInto(
        _ root: String, _ patience: Patience, _ hasher: inout Hasher, outside: (_ name: String, OpenFolder) -> Bool = { _, _ in false },
        each: (_ path: String, stat) throws(RemovalProblem) -> Void, eachFolder: (_ path: String, _ names: [String]) -> Void = { _, _ in }
    ) throws(RemovalProblem) {
        guard let disk = OpenFolder(root)?.info?.st_dev else { throw .gone }
        var left = [""]
        while let inside = left.popLast() {
            try patience.check()
            guard let folder = OpenFolder(inside.isEmpty ? root : root + "/" + inside),
                  let names = try names(of: folder, patience) else { throw .git(.denied) }
            eachFolder(inside, names)
            for name in names.sorted() where !inside.isEmpty || !outside(name, folder) {
                try patience.step()
                let path = inside.isEmpty ? name : inside + "/" + name
                // Taken away right now, by somebody who still works there.
                guard let info = folder.info(of: name) else { throw .git(.other) }
                guard info.st_dev == disk else { throw .hasDisk }
                hasher.combine(path)
                hasher.combine(info.st_mode)
                hasher.combine(info.st_size)
                hasher.combine(info.st_ino)
                // Git gives this one a new date whenever it reads it, and its name already comes from what is in it.
                if !name.hasPrefix("sharedindex.") {
                    hasher.combine(info.st_mtimespec.tv_sec)
                    hasher.combine(info.st_mtimespec.tv_nsec)
                }
                try each(path, info)
                if info.st_mode & S_IFMT == S_IFDIR { left.append(path) }
            }
        }
    }

    /// Git may not see a file that is there, or take two for the same one. The person sees every file of the folder in the
    /// list, or it is in the commit, but for what the Finder leaves there. Swift compares the names as the disk of a Mac does,
    /// whatever way an accent is written.
    private func judge(_ contents: Contents, known names: [String]) throws(RemovalProblem) {
        func written(_ name: String) -> String { tellsCase ? name : name.lowercased() }
        let known = Set(names.map(written))
        // By the bytes: a mark after a bar makes one character with it.
        func isInIgnoredFolder(_ path: String) -> Bool {
            path.utf8.indices.contains {
                path.utf8[$0] == UInt8(ascii: "/") && known.contains(written(String(Substring(path.utf8[...$0]))))
            }
        }
        var seen: Set<String> = []
        for file in contents.files where !isInIgnoredFolder(file) {
            guard known.contains(written(file)), seen.insert(file.lowercased()).inserted else { throw .hiddenFiles }
        }
    }

    /// The clones that SwiftPM and Xcode make again by themselves, only where they make them. One that somebody made a worktree
    /// of is not only that, and neither is one that is not as they make it.
    private func isCache(_ repository: String) -> Bool {
        var parts = GitCommand.parts(repository)[...], place = folder + "/" + repository, info = stat()
        if parts.count == 5, parts.first == "DerivedData" {
            parts = parts.dropFirst(2)
            guard parts.first == "SourcePackages" else { return false }
        }
        guard parts.count == 3, [".build", "SourcePackages"].contains(parts.first!) else { return false }
        func isMissing(_ path: String) -> Bool { lstat(path, &info) != 0 && errno == ENOENT }
        switch parts.dropFirst().first! {
        case "checkouts":
            place += "/.git"
            guard lstat(place, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return false }
        case "repositories":
            guard isMissing(place + "/.git"), let settings = LocalGit.content(of: place + "/config") else { return false }
            let lines = settings.split(whereSeparator: \.isNewline).map { $0.filter { !$0.isWhitespace }.lowercased() }
            guard lines.contains("bare=true"), !lines.contains(where: { $0.hasPrefix("worktree=") }) else { return false }
        default: return false
        }
        if isMissing(place + "/worktrees") { return true }
        return OpenFolder(place + "/worktrees")?.isEmpty == true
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

    /// Two letters, a space and the name. Answers the ignored ones and the ones of the Finder, when there is nothing else.
    private static func judge(status: Data) throws(RemovalProblem) -> (ignored: [String], finder: [String]) {
        var ignored: [String] = [], finder: [String] = [], files = 0, untracked = 0
        for file in status.split(separator: 0) {
            switch String(decoding: file.prefix(3), as: UTF8.self) {
            case "!! ":
                guard let name = String(validating: file.dropFirst(3), as: UTF8.self) else { throw .git(.other) }
                ignored.append(name)
            case "?? " where GitCommand.isOfFinder(file):
                guard let name = String(validating: file.dropFirst(3), as: UTF8.self) else { throw .git(.other) }
                finder.append(name)
            case "?? ": untracked += 1
            default: files += 1
            }
        }
        guard files + untracked == 0 else { throw .changes(files: files, untracked: untracked) }
        guard ignored.count <= RemovalPreview.ignoredLimit,
              ignored.reduce(0, { $0 + $1.utf8.count }) <= RemovalPreview.ignoredSize else { throw .tooManyIgnored }
        return (ignored, finder)
    }

    // MARK: Moving

    /// With `found` seen right before this, and the repository and the folder reserved. The folder is at every moment whole in
    /// one of three places: its own, beside it, or the Trash. It is in the journal before it leaves the first one, and until it
    /// is sure that it is in the last one, or back.
    func remove(_ found: Found, as id: UUID, _ journal: RemovalJournal, _ moves: FolderMoves) -> Ending {
        guard !stop.isAsked, let repository = WorktreeCreation.Repository(project: claim.project),
              let record = WorktreeRecords.record(of: folder) else { return .changed }
        let departure = Departure(id: id, folder: folder, record: record, moves: moves)
        // Before there is anything on the disk to take away.
        guard journal.write(departure), departure.prepare(found.mark), journal.write(departure) else {
            departure.tidy()
            journal.remove(id)
            return .refused
        }
        func comeBack(_ ending: Ending) -> Ending {
            guard departure.comeBack() else { return .stranded(departure.stranded(at: departure.whereabouts)) }
            journal.remove(id)
            return ending
        }
        guard departure.leave() else {
            // macOS said no, and it went.
            if departure.isWaiting { return comeBack(.changed) }
            departure.tidy()
            journal.remove(id)
            return .refused
        }
        // What Git gets for this worktree between the copy and the end is lost, and nothing else: its folder is not there
        // anymore, and only a command that is told of the record by name would write in it.
        guard isStill(found, in: departure.place, record) else { return comeBack(.changed) }
        // It may be told to stop from here on, and then it goes back.
        let patience = Patience(until: .init(awakeFor: limits.contents), stop, entries: .max, orElse: .extraRecord)
        guard departure.pack(patience) else { return comeBack(.refused) }
        // Nobody can look for it in the Trash, and the next service has to know that it may be there.
        departure.isGoingToTrash = true
        guard journal.write(departure), departure.isInRoom else { return comeBack(.refused) }
        guard let trashed = (try? moves.trash(departure.place)) ?? nil, !departure.isWaiting, departure.isAt(trashed) else {
            // Without it, nobody knows where it is, and Git keeps the worktree.
            return departure.isWaiting ? comeBack(.refused) : .stranded(departure.stranded(at: nil))
        }
        departure.tidyRoom()
        journal.remove(id)
        return .trashed(isWhole: (try? forget(found, repository)) != nil)
    }

    private func isStill(_ found: Found, in place: String, _ record: String) -> Bool {
        guard FileMark(place) == found.mark, terminals(place) == nil else { return false }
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
