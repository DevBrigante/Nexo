import Foundation
import NexoProtocol

/// Makes one worktree. The repository may come from anyone: none of its programs runs, and nothing is written outside the
/// folder that was asked for and the record of Git.
///
/// So it goes in steps. First Git only makes the worktree, without files. Then this looks at what is really there, and only
/// then come the files. After a failure nothing is taken away, because somebody may already have put something there.
///
/// Blocks its thread until it is done.
struct WorktreeCreation {
    /// Git keeps a worktree locked with this until it is whole, also if the service ends or the Mac does.
    static let lockReason = "Nexo: creating"
    /// Of one that is not whole. The second is what Git itself writes while it makes one.
    static let unfinishedLocks = [lockReason, "initializing"]

    struct Limits {
        /// For everything that is looked at while the person waits with the form open.
        var check = Duration.seconds(10)
        /// For looking at every file of the commit, still without writing.
        var contents = Duration.seconds(60)
        var adding = Duration.seconds(30)
        var files = Duration.seconds(600)
    }

    struct Repository {
        /// The folder of the worktree that has the project.
        let top: String
        let records: WorktreeRecords

        init?(project: String) {
            guard GitCommand.isPath(project), let project = GitCommand.resolved(project),
                  case .folder(let top) = GitCommand.repository(around: project), let records = WorktreeRecords(top: top)
            else { return nil }
            self.top = top
            self.records = records
        }
    }

    let git: GitCommand
    let plan: WorktreePlan
    var limits = Limits()
    let stop: GitCommand.Stop

    /// Everything that can be told quickly, and without changing anything.
    func check(in repository: Repository) -> WorktreeProblem? {
        do throws(WorktreeProblem) {
            _ = try look(repository)
            return nil
        } catch {
            return error
        }
    }

    /// `reserve` gets the folder as Git will have it, right before there is something in it. It answers whether nobody else
    /// has it.
    func create(in repository: Repository, reserve: (_ folder: String) -> Bool) -> WorktreeOutcome {
        var folder: String?
        do throws(WorktreeProblem) {
            let work = try look(repository)
            try lookAtFiles(work, repository)
            guard reserve(work.folder) else { throw .folderOccupied }
            // The files may have taken long, and another program, branch or worktree may have come in the meantime.
            let deadline = GitCommand.Deadline(awakeFor: limits.check)
            try confirmOff(work.programs, repository, until: deadline)
            guard try place(work.folder, for: work.isNew ? work.branch : nil, repository, until: deadline) == work.folder
            else { throw .other }
            folder = work.folder
            return .created(try write(work, repository))
        } catch {
            // As the list will show it.
            let leavesWorktree = folder.map { repository.records.isLocked($0, for: Self.unfinishedLocks) } ?? false
            return .failed(error, leavesWorktree: leavesWorktree)
        }
    }

    // MARK: Before anything is written

    /// The plan, with everything found.
    private struct Work {
        var branch: String
        var isNew: Bool
        var commit: String
        /// Without links.
        var folder: String
        var programs: GitPrograms
        /// Of every command that writes.
        var settings: [(name: String, value: String)] { programs.off + WorktreeCreation.keeping(branch) }
    }

    /// On its way to Git, an accent may be written in the other of the two ways there are, and Git for the Mac may write it
    /// back. With this, a name gets there as it is. `arrives` has the last word.
    private static func keeping(_ branch: String) -> [(name: String, value: String)] {
        guard !branch.utf8.allSatisfy({ $0 < 0x80 }) else { return [] }
        let isComposed = branch.utf8.elementsEqual(branch.precomposedStringWithCanonicalMapping.utf8)
        return [("core.precomposeUnicode", isComposed ? "true" : "false")]
    }

    private func look(_ repository: Repository) throws(WorktreeProblem) -> Work {
        if case .new(let name, _) = plan.start {
            guard !name.allSatisfy(\.isWhitespace) else { throw .blankName }
            guard GitCommand.mayName(name) else { throw .invalidName }
        }
        let deadline = GitCommand.Deadline(awakeFor: limits.check)
        let found: [BranchRecord]?
        do throws(GitCommand.Failure) {
            found = try git.branchRecords(of: repository.top, until: deadline, stop: stop)
        } catch {
            throw Self.problem(error)
        }
        guard let branches = found else { throw .other }

        let branch: String, commit: String, isNew: Bool
        switch plan.start {
        case .existing(let name):
            guard let found = branches.first(where: { $0.isUsable && $0.isNamed(name) }) else { throw .branchMissing }
            guard !found.isInUse else { throw .branchInUse(folder: found.worktree) }
            guard try arrives(name, repository, deadline) else { throw .other }
            // A branch is also a file, and the disk may give the one of another: of `Feat` for `feat`, or with the accents
            // written in the other way.
            guard try ask(
                ["rev-parse", "--verify", "--quiet", "refs/heads/\(name)^{commit}"], in: repository.top, until: deadline,
                settings: Self.keeping(name)
            ).text.trimmingCharacters(in: .newlines) == found.commit else { throw .other }
            (branch, commit, isNew) = (found.name, found.commit, false)
        case .new(let name, let base):
            guard try arrives(name, repository, deadline) else { throw .invalidName }
            if let problem = Self.conflict(of: name, with: branches) { throw problem }
            (branch, commit, isNew) = (name, try start(from: base, branches, repository, deadline), true)
        }

        let listed = try demand(["worktree", "list", "--porcelain", "-z"], in: repository.top, until: deadline, limit: 1 << 20)
        let worktrees = GitCommand.parseWorktrees(listed.data).worktrees
        // One without any commit is not in the list of the branches, and Git only finds out after it wrote something.
        if isNew, GitCommand.hasWorktree(of: branch, in: listed.data) {
            let folder = worktrees.first { $0.branch?.lowercased() == branch.lowercased() }?.path
            throw .branchInUse(folder: folder.flatMap { GitCommand.hasControls($0) ? nil : $0 })
        }
        let folder = try place(plan.folder, for: isNew ? branch : nil, repository, until: deadline)
        // Git may still have a worktree in a folder that is gone.
        guard !worktrees.contains(where: { $0.path.lowercased() == folder.lowercased() }) else { throw .folderOccupied }

        let settings = try demand(GitPrograms.question, in: repository.top, until: deadline, limit: GitPrograms.limit)
        guard let programs = GitPrograms(settings.data) else { throw .other }
        guard !programs.isConditional else { throw .conditionalSettings }
        try confirmOff(programs, repository, until: deadline)
        return Work(branch: branch, isNew: isNew, commit: commit, folder: folder, programs: programs)
    }

    /// Whether Git takes the name for a branch, and as it is, byte by byte.
    private func arrives(
        _ name: String, _ repository: Repository, _ deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> Bool {
        let answer = try ask(
            ["check-ref-format", "--branch", name], in: repository.top, until: deadline, settings: Self.keeping(name)
        )
        return answer.code == 0 && answer.data.elementsEqual(Data("\(name)\n".utf8))
    }

    /// Nothing that may start a program runs before this. Git reads its settings again with all of them turned off, so that
    /// one that stays on, for any reason, is found here and not when it runs.
    private func confirmOff(
        _ programs: GitPrograms, _ repository: Repository, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) {
        let settings = try demand(
            GitPrograms.question, in: repository.top, until: deadline, limit: GitPrograms.limit, settings: programs.off
        )
        guard let left = GitPrograms(settings.data) else { throw .other }
        guard left.isOff else { throw .needsPrograms }
        guard !left.isConditional else { throw .conditionalSettings }
    }

    private func start(
        from base: WorktreePlan.Base, _ branches: [BranchRecord], _ repository: Repository, _ deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> String {
        switch base {
        case .branch(let name):
            guard let found = branches.first(where: { $0.isUsable && $0.isNamed(name) }) else { throw .branchMissing }
            return found.commit
        case .commit(let commit):
            guard GitCommand.isCommit(commit), try ask(
                ["rev-parse", "--verify", "--quiet", commit + "^{commit}"], in: repository.top, until: deadline
            ).code == 0 else { throw .branchMissing }
            return commit
        }
    }

    /// A branch is also a file, and the disk of a Mac does not tell `Feat` from `feat`.
    static func conflict(of name: String, with branches: [BranchRecord]) -> WorktreeProblem? {
        let name = name.lowercased(), parts = GitCommand.parts(name)
        if branches.contains(where: { $0.name.lowercased() == name }) { return .branchExists }
        let found = branches.first {
            let other = GitCommand.parts($0.name.lowercased())
            return other.starts(with: parts) || parts.starts(with: other)
        }
        // By what it is made of: a single character may be of any size.
        return found.map { found in
            var name = String.UnicodeScalarView()
            name.append(contentsOf: CleanName.withoutControls(found.name).unicodeScalars.prefix(255))
            return .nameConflict(branch: String(name))
        }
    }

    /// Where the worktree goes, after a look at every place that Git writes to. `branch` is a new one.
    private func place(
        _ folder: String, for branch: String?, _ repository: Repository, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) -> String {
        let common = repository.records.common, folder = try Self.destination(folder, outside: common)
        try confirmPlaces(repository, until: deadline)
        guard !Self.hasLink(in: common, to: "worktrees"), !Self.hasLink(in: common, to: "reftable") else { throw .other }
        if let branch {
            let reference = "refs/heads/" + branch, log = "logs/" + reference
            guard !Self.hasLink(in: common, to: reference), !Self.hasLink(in: common, to: log) else { throw .other }
            // One that leads to a branch that does not exist is in no list, and Git would make that other one. The question
            // to Git is for a repository that keeps its branches in some other way than files.
            guard Self.links(ofFile: common + "/" + reference) == 0, try ask(
                ["symbolic-ref", "--quiet", reference], in: repository.top, until: deadline, settings: Self.keeping(branch)
            ).code == 1 else { throw .branchExists }
            // What Git writes there would also go to every other name of the same file.
            guard Self.links(ofFile: common + "/" + log) <= 1 else { throw .other }
            try confirmFree(branch, repository, until: deadline)
        }
        return folder
    }

    /// The list of the worktrees does not have the branch of a repository that says it has no files. Without a commit, no list
    /// has it, and Git would also write in what it keeps of `HEAD`.
    private func confirmFree(
        _ branch: String, _ repository: Repository, until deadline: GitCommand.Deadline
    ) throws(WorktreeProblem) {
        let records = repository.records
        for (record, folder) in [(records.own, repository.top), (records.common, nil)] as [(String, String?)] {
            let head = try ask(["--git-dir", record, "symbolic-ref", "--quiet", "HEAD"], in: repository.top, until: deadline)
            // One is of a commit, without a branch.
            guard [0, 1].contains(head.code) else { throw .other }
            if head.text.trimmingCharacters(in: .newlines).lowercased() == "refs/heads/\(branch)".lowercased() {
                throw .branchInUse(folder: folder.flatMap { GitCommand.hasControls($0) ? nil : $0 })
            }
        }
    }

    /// That Git writes to the repository that is looked at here. A `.git` that Git does not take for one makes it go on to the
    /// folders above.
    private func confirmPlaces(_ repository: Repository, until deadline: GitCommand.Deadline) throws(WorktreeProblem) {
        let records = repository.records
        for (question, expected) in [("--absolute-git-dir", records.own), ("--git-common-dir", records.common)] {
            let answer = try demand(["rev-parse", question], in: repository.top, until: deadline)
            guard answer.data.last == UInt8(ascii: "\n"),
                  let told = String(validating: answer.data.dropLast(), as: UTF8.self), !told.isEmpty,
                  // From the folder where Git was asked.
                  Self.isSame(told.hasPrefix("/") ? told : repository.top + "/" + told, expected) else { throw .other }
        }
    }

    /// By what the folders are on the disk: the same one may be written in more than one way.
    private static func isSame(_ folder: String, _ other: String) -> Bool {
        var info = stat(), target = stat()
        return stat(folder, &info) == 0 && stat(other, &target) == 0
            && info.st_dev == target.st_dev && info.st_ino == target.st_ino
    }

    /// Whether something on the way from `folder` to `path` leads somewhere else. Git would write there.
    private static func hasLink(in folder: String, to path: String) -> Bool {
        var file = folder, info = stat()
        for part in GitCommand.parts(path) {
            file += "/" + part
            // What is not there Git makes itself. What cannot be told is as good as a link.
            guard lstat(file, &info) == 0 else { return errno != ENOENT && errno != ENOTDIR }
            if info.st_mode & S_IFMT == S_IFLNK { return true }
        }
        return false
    }

    /// How many names the file has: zero when there is none. An empty folder may be left from another branch, and Git takes it
    /// away. Anything that is not a plain file, or that cannot be told, has too many.
    private static func links(ofFile path: String) -> Int {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? 0 : .max }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return 0
        case S_IFREG: return Int(info.st_nlink)
        default: return .max
        }
    }

    /// The folder without links, that is empty or does not exist, and where the person may write. `common` is where Git keeps
    /// the repository.
    static func destination(_ path: String, outside common: String) throws(WorktreeProblem) -> String {
        var parts = GitCommand.parts(path)
        guard GitCommand.isPath(path), !parts.isEmpty, !parts.contains(where: { [".", ".."].contains($0) }),
              !GitCommand.hasControls(path)
        else { throw .folderInvalid }

        func join(_ parts: [String]) -> String { "/" + parts.joined(separator: "/") }
        /// Of the file itself, and not of what a link leads to.
        func kind(_ path: String) throws(WorktreeProblem) -> mode_t? {
            var info = stat()
            if lstat(path, &info) == 0 { return info.st_mode & S_IFMT }
            switch errno {
            case ENOENT: return nil
            case EACCES, EPERM: throw .folderDenied
            default: throw .folderInvalid
            }
        }
        switch try kind(join(parts)) {
        case nil: break
        case S_IFLNK: throw .folderInvalid
        case S_IFDIR:
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: join(parts)) else { throw .folderDenied }
            guard names.isEmpty else { throw .folderOccupied }
        default: throw .folderOccupied
        }

        // What Git still has to make goes below the nearest folder there is.
        var below: [String] = []
        while try kind(join(parts)) == nil { below.insert(parts.removeLast(), at: 0) }
        var info = stat()
        guard let above = GitCommand.resolved(join(parts)), stat(above, &info) == 0, info.st_mode & S_IFMT == S_IFDIR
        else { throw .folderInvalid }
        guard access(above, W_OK | X_OK) == 0 else { throw .folderDenied }
        let folder = join(GitCommand.parts(above) + below)
        // Of any repository.
        guard GitCommand.isPath(folder), !GitCommand.parts(folder.lowercased()).contains(".git"),
              !isInside(above, common) else { throw .folderInvalid }
        return folder
    }

    /// By what the folders are on the disk: the same one may be written in more than one way.
    private static func isInside(_ folder: String, _ other: String) -> Bool {
        var target = stat(), info = stat(), url = URL(filePath: folder, directoryHint: .isDirectory)
        // What cannot be told is as good as inside.
        guard stat(other, &target) == 0 else { return true }
        while true {
            guard stat(url.path(percentEncoded: false), &info) == 0 else { return true }
            if info.st_dev == target.st_dev, info.st_ino == target.st_ino { return true }
            guard url.pathComponents.count > 1 else { return false }
            url.deleteLastPathComponent()
        }
    }

    /// Whether every file of the commit is here, and is the same without the programs. Takes longer in a large repository.
    private func lookAtFiles(_ work: Work, _ repository: Repository) throws(WorktreeProblem) {
        let deadline = GitCommand.Deadline(awakeFor: limits.contents), off = work.programs.off
        // Fails at the first one it does not have.
        guard try ask(
            ["rev-list", "--objects", "--quiet", "--no-walk", work.commit, "--"], in: repository.top, until: deadline
        ).code == 0 else { throw .filesMissing }

        let changed = work.programs.changedFiles
        guard !changed.isEmpty else { return }
        // Git tells the filter of a file by an index and a folder. Those of the person do not have this commit. The settings
        // stay the ones of the project: each worktree may have its own, and only the programs of these were found.
        let scratch = FileManager.default.temporaryDirectory.appending(path: "nexo-\(UUID().uuidString)")
        guard (try? FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )) != nil else { throw .other }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let empty = scratch.appending(path: "files").path(percentEncoded: false)
        guard mkdir(empty, 0o700) == 0 else { throw .other }

        let index = scratch.appending(path: "index").path(percentEncoded: false)
        let place = ["--git-dir", repository.records.own, "--work-tree", empty]
        try demand(place + ["read-tree", work.commit], in: empty, until: deadline, settings: off, index: index)
        let found = try demand(
            place + ["ls-files", "-z", "--"] + changed, in: empty, until: deadline, limit: 64 << 20, settings: off, index: index
        )
        guard found.data.isEmpty else { throw .needsPrograms }
    }

    // MARK: Writing

    private func write(_ work: Work, _ repository: Repository) throws(WorktreeProblem) -> Worktree {
        let settings = work.settings, top = repository.top, folder = work.folder
        var arguments = ["worktree", "add", "--no-checkout", "--lock", "--reason", Self.lockReason]
        // The name comes from the person: it never stands where Git looks for an option.
        arguments += work.isNew
            ? ["--no-track", "-b", work.branch, "--", folder, work.commit] : ["--", folder, work.branch]
        try demand(arguments, in: top, until: .init(awakeFor: limits.adding), settings: settings, isWriting: true)

        guard let made = Self.made(in: folder, repository), made.lock == Self.lockReason else { throw .other }
        try confirm(work, made)
        // That took a moment.
        guard let now = Self.made(in: folder, repository), now == made else { throw .other }
        // A file that somebody already put there is theirs, and more so with an index: Git would take it for one of its own.
        guard Self.isBlank(folder, made) else { throw .other }
        // With both folders written here, no setting takes the files anywhere else. And over a file that comes from here on
        // Git writes nothing: `reset` and `checkout -f` would.
        try demand(
            ["--git-dir", made.record, "--work-tree", folder, "read-tree", "-m", "-u", "--no-recurse-submodules", work.commit],
            in: folder, until: .init(awakeFor: limits.files), settings: settings, isWriting: true
        )

        guard let whole = Self.made(in: folder, repository), whole.identity == made.identity else { throw .other }
        // That may have taken long, and somebody may already work in it.
        try confirmHead(work, made, until: .init(awakeFor: limits.adding))
        // Another lock is of somebody else, and stays.
        if whole.lock == Self.lockReason {
            try demand(
                ["worktree", "unlock", "--", folder], in: top, until: .init(awakeFor: limits.adding), settings: settings,
                isWriting: true
            )
        }
        return Worktree(path: folder, branch: work.branch, commit: work.commit, identity: made.identity)
    }

    private struct Made: Equatable {
        var record: String
        var identity: String
        var lock: String?
    }

    /// The worktree of this repository that is really in the folder. A link may have come to the place of it, or of a folder
    /// above it.
    private static func made(in folder: String, _ repository: Repository) -> Made? {
        guard GitCommand.resolved(folder) == folder, case .linked(let identity) = repository.records.owner(of: folder),
              let record = WorktreeRecords.record(of: folder) else { return nil }
        return Made(record: record, identity: identity, lock: LocalGit.content(of: record + "/locked"))
    }

    /// Nothing but what Git writes without the files.
    private static func isBlank(_ folder: String, _ made: Made) -> Bool {
        var info = stat()
        return (try? FileManager.default.contentsOfDirectory(atPath: folder)) == [".git"]
            && lstat(made.record + "/index", &info) != 0 && errno == ENOENT
    }

    /// That it is in the branch and in the commit that were asked.
    private func confirmHead(_ work: Work, _ made: Made, until deadline: GitCommand.Deadline) throws(WorktreeProblem) {
        func line(_ arguments: [String]) throws(WorktreeProblem) -> Data {
            try demand(["--git-dir", made.record, "--work-tree", work.folder] + arguments, in: work.folder, until: deadline).data
        }
        // By the bytes: Swift takes as equal two names that Git tells apart.
        guard try line(["symbolic-ref", "HEAD"]).elementsEqual(Data("refs/heads/\(work.branch)\n".utf8)),
              try line(["rev-parse", "--verify", "HEAD^{commit}"]).elementsEqual(Data("\(work.commit)\n".utf8))
        else { throw .other }
    }

    /// That it is what was asked, and that no program is left there.
    private func confirm(_ work: Work, _ made: Made) throws(WorktreeProblem) {
        let deadline = GitCommand.Deadline(awakeFor: limits.adding)
        try confirmHead(work, made, until: deadline)
        // The settings of the person may bring another one to this folder, and the ones before may not have turned off.
        let settings = try demand(
            ["--git-dir", made.record, "--work-tree", work.folder] + GitPrograms.question, in: work.folder, until: deadline,
            limit: GitPrograms.limit, settings: work.programs.off
        )
        guard let programs = GitPrograms(settings.data), programs.isOff, !programs.isConditional else { throw .other }
    }

    // MARK: Git

    private func ask(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        settings: [(name: String, value: String)] = [], index: String? = nil, isWriting: Bool = false
    ) throws(WorktreeProblem) -> GitCommand.Answer {
        do throws(GitCommand.Failure) {
            return try git.run(
                arguments, in: folder, until: deadline, limit: limit,
                GitCommand.Options(settings: settings, index: index, stop: stop, isWriting: isWriting)
            )
        } catch {
            throw Self.problem(error)
        }
    }

    /// Of a command that has to go well.
    @discardableResult
    private func demand(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        settings: [(name: String, value: String)] = [], index: String? = nil, isWriting: Bool = false
    ) throws(WorktreeProblem) -> GitCommand.Answer {
        let answer = try ask(
            arguments, in: folder, until: deadline, limit: limit, settings: settings, index: index, isWriting: isWriting
        )
        guard answer.code == 0 else {
            switch answer.complaint {
            case .noSpace: throw .noSpace
            case .busy: throw .gitBusy
            case .denied: throw .denied
            case nil: throw .other
            }
        }
        return answer
    }

    private static func problem(_ failure: GitCommand.Failure) -> WorktreeProblem {
        switch failure {
        case .late: .tooSlow
        case .stopped: .interrupted
        case .notStarted, .tooMuch, .killed: .other
        }
    }
}
