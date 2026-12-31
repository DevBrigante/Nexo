import Foundation
import NexoProtocol

/// Inspects, removes and restores local refs. All writes are made while the caller holds the repository.
struct BranchDeletion: GitWorker {
    let git: GitCommand
    let stop: GitCommand.Stop
    let history: BranchHistory

    struct Snapshot: Sendable {
        var request: BranchDeletionRequest
        var repositoryID: String
        var commit: String
        var integratedIn: String?
        var exclusive: Set<String>
        var upstream: [BranchSetting]
        /// The branch is gone, and what the settings say of it could not go with it.
        var settingsStayed = false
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
                upstream: try branchSettings(branch.name, repository, until: deadline)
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
                let branches = try localBranches(repository, until: deadline)
                let retained: [BranchRecord]
                if let containing = seen.integratedIn {
                    retained = [try exact(containing, branches)]
                } else {
                    retained = branches.filter { $0.isUsable && !$0.isNamed(request.branch) }
                }
                let witness = try hold(retained, in: repository, record: record, settings: settings, until: deadline)
                defer { witness?.giveUp() }

                let checked = try validate(seen, request: request, in: repository, until: deadline)
                if seen.integratedIn == nil {
                    let names = Set(checked.filter { $0.isUsable && !$0.isNamed(request.branch) }.map { Data($0.name.utf8) })
                    guard names == Set(retained.map { Data($0.name.utf8) }) else { throw BranchProblem.branchChanged }
                }
                // Recheck occupancy after the potentially long history walk, just before the compare-and-delete.
                try confirmUse(request, branch: exact(request.branch, checked), repository, until: deadline)
                guard mayWrite() else { throw WorktreeProblem.interrupted }
                let config = try prepareRemoval(seen, in: repository, until: deadline)
                defer { config?.discard() }
                try confirmUse(request, branch: exact(request.branch, checked), repository, until: deadline)
                let answer: GitCommand.Answer?
                do {
                    answer = try git.run(
                        prefix + ["update-ref", "--no-deref", "-d", "refs/heads/" + request.branch, seen.commit],
                        in: repository.top, until: deadline, limit: 64 << 10, .init(settings: settings, isWriting: true)
                    )
                } catch GitCommand.Failure.notStarted {
                    throw BranchProblem.git(.other)
                } catch {
                    answer = nil
                }
                if answer?.code != 0 {
                    guard let left = try? localBranches(repository, until: .init(awakeFor: .seconds(10)))
                    else { throw BranchProblem.unconfirmed }
                    // Git may fail, or be ended, after the branch is gone. That is a deletion all the same.
                    if left.contains(where: { $0.isNamed(request.branch) }) {
                        guard (try? exact(request.branch, left))?.commit == seen.commit else { throw BranchProblem.branchChanged }
                        throw answer.map { $0.branchProblem ?? .git(.other) } ?? .unconfirmed
                    }
                }
                // Without the branch, an answer with no way back would leave its commits without a name.
                var gone = seen
                gone.settingsStayed = !finishRemoval(config, seen, in: repository)
                return .deleted(gone)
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
                if WorktreeCreation.links(ofFile: common + "/refs/heads/" + name) != 0 { throw WorktreeProblem.branchExists }
                guard !GitCommand.hasWorktree(of: name, in: try worktreeList(repository, until: deadline)),
                      !GitWorktreeActivity.reserves(name, in: common) else { throw BranchProblem.branchInUse }
                guard mayWrite() else { throw WorktreeProblem.interrupted }
                let answer: GitCommand.Answer
                do {
                    answer = try git.run(
                        prefix + ["update-ref", "--no-deref", "refs/heads/" + name, seen.commit, String(repeating: "0", count: seen.commit.count)],
                        in: repository.top, until: deadline, limit: 64 << 10,
                        .init(settings: programs.off + WorktreeIntegration.keeping(name), isWriting: true)
                    )
                } catch GitCommand.Failure.notStarted {
                    throw BranchProblem.git(.other)
                } catch {
                    throw BranchProblem.unconfirmed
                }
                guard answer.code == 0 else {
                    guard let found = try? localBranches(repository, until: .init(awakeFor: .seconds(10)))
                    else { throw BranchProblem.unconfirmed }
                    guard !found.contains(where: { $0.isNamed(name) }) else { throw WorktreeProblem.branchExists }
                    // Nothing was written, and the same confirmation may be used again.
                    throw answer.branchProblem ?? .git(.other)
                }
                // The commits matter more than the settings, so the branch comes first and is told even without them.
                let restored = BranchHead(branch: name, commit: seen.commit)
                let hasSettings = restoreSettings(seen, in: repository, until: .init(awakeFor: .seconds(10)))
                return hasSettings ? .changed(restored) : .changedWithoutSettings(restored)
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
        guard branch.commit == seen.commit, try branchSettings(branch.name, repository, until: deadline) == seen.upstream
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
        guard protection.canDelete else { throw BranchProblem.noPrimary }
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

    private func hold(
        _ branches: [BranchRecord], in repository: WorktreeCreation.Repository, record: String,
        settings: [(name: String, value: String)], until deadline: GitCommand.Deadline
    ) throws -> GitCommand.BranchChange? {
        guard !branches.isEmpty else { return nil }
        for branch in branches { try confirmRefPaths(branch.name, repository.records.common) }
        let heads = branches.map { BranchHead(branch: $0.name, commit: $0.commit) }
        let held = try git.holdChecking(heads, record: record, in: repository.top, until: deadline, .init(settings: settings, stop: stop))
        switch held {
        case .ready(let lock): return lock
        case .refused(let answer):
            throw answer.branchProblem ?? .branchChanged
        }
    }

    /// Holds the local settings until the ref is gone. `nil` when there is nothing to take out, or when Git cannot take only
    /// these: the ref goes alone then.
    private func prepareRemoval(
        _ seen: Snapshot, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws -> BranchConfigEdit? {
        guard !seen.upstream.isEmpty else { return nil }
        let edit = try BranchConfigEdit(in: repository.records.common)
        let current = try branchSettings(seen.request.branch, repository, until: deadline)
        guard !current.isEmpty else { return nil }
        guard current == seen.upstream else { throw BranchProblem.upstreamChanged }
        guard let left = try withoutSettings(seen, edit.read(), in: repository, until: deadline) else { return nil }
        try edit.stage(left)
        return edit
    }

    /// Takes the settings out, now that the ref is gone. Something that does not wait for the lock of Git, as an editor, may
    /// have written them meanwhile, and then the change is made again over what it wrote.
    private func finishRemoval(
        _ held: BranchConfigEdit?, _ seen: Snapshot, in repository: WorktreeCreation.Repository
    ) -> Bool {
        guard !seen.upstream.isEmpty else { return true }
        let deadline = GitCommand.Deadline(awakeFor: .seconds(10))
        var edit = held
        for _ in 0..<3 {
            guard let ready = edit else { break }
            if (try? ready.commit()) != nil { return true }
            ready.discard()
            edit = try? prepareRemoval(seen, in: repository, until: deadline)
        }
        edit?.discard()
        return (try? branchSettings(seen.request.branch, repository, until: deadline))?.isEmpty == true
    }

    /// Writes the settings of a branch that is already back, and tells whether it has them. Waits a little for whoever has the
    /// lock of Git, and never writes without it. What somebody else wrote of the branch stays.
    private func restoreSettings(
        _ seen: Snapshot, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) -> Bool {
        let patience = deadline.within(.seconds(2))
        while true {
            do {
                let left = try branchSettings(seen.request.branch, repository, until: deadline)
                guard left.isEmpty, !seen.upstream.isEmpty else { return left == seen.upstream }
                let edit = try BranchConfigEdit(in: repository.records.common)
                defer { edit.discard() }
                // Again, with the lock: another Git may have just written them.
                if try branchSettings(seen.request.branch, repository, until: deadline).isEmpty {
                    try edit.stage(edit.read() + BranchConfigEdit.section(seen.request.branch, settings: seen.upstream))
                    try edit.commit()
                    return true
                }
            } catch BranchProblem.git(.gitBusy), BranchProblem.upstreamChanged, BranchProblem.unconfirmed {
                // Somebody else has the lock, or wrote the file without it.
            } catch {
                return false
            }
            guard patience.remaining() > 0 else { return false }
            usleep(50_000)
        }
    }

    /// Git takes them out of a private copy. `nil` when it does not, or when anything else would go along.
    private func withoutSettings(
        _ seen: Snapshot, _ original: Data, in repository: WorktreeCreation.Repository, until deadline: GitCommand.Deadline
    ) throws -> Data? {
        let name = seen.request.branch
        let scratch = FileManager.default.temporaryDirectory.appending(path: "nexo-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        for folder in ["objects", "refs"] {
            try FileManager.default.createDirectory(at: scratch.appending(path: folder), withIntermediateDirectories: false)
        }
        try Data((seen.commit + "\n").utf8).write(to: scratch.appending(path: "HEAD"))
        let config = scratch.appending(path: "config")
        func ask(_ change: [String]) throws(WorktreeProblem) -> GitCommand.Answer {
            try self.ask(
                ["--git-dir", scratch.path(percentEncoded: false), "config", "--no-includes", "--local"] + change,
                in: repository.top, until: deadline, limit: GitPrograms.limit, settings: WorktreeIntegration.keeping(name)
            )
        }
        try original.write(to: config)
        let before = try ask(["--null", "--list"])
        guard before.code == 0 else { return nil }
        let others = try BranchSetting.split(before.data, branch: name).others
        // As a section, Git may take the one of `a]b` along with the one of `a`, and does not find one with `]` in the name or
        // written with a capital. One setting at a time, it goes by the exact name.
        let ways = [
            [["--remove-section", "branch." + name]],
            Set(seen.upstream.map(\.key)).map { ["--unset-all", "branch." + name + "." + $0] },
        ]
        for way in ways {
            try original.write(to: config)
            guard try way.allSatisfy({ try ask($0).code == 0 }) else { continue }
            let after = try ask(["--null", "--list"])
            guard after.code == 0 else { continue }
            let left = try BranchSetting.split(after.data, branch: name)
            if left.own.isEmpty, left.others == others { return try Data(contentsOf: config) }
        }
        return nil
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

/// Stages one local config replacement under Git's usual lock. A failed ref update leaves the original file in place.
private final class BranchConfigEdit {
    private let path: String
    private let lock: String
    private let original: FileVersion
    private let mark: FileMark
    private let handle: FileHandle

    init(in common: String) throws(BranchProblem) {
        let path = common + "/config", lock = path + ".lock"
        guard WorktreeIntegration.isOwn("config", in: common), let original = FileVersion(path) else { throw .unsafePath }
        let descriptor = open(lock, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Self.problem(errno) }
        guard let mark = FileMark(lock) else {
            close(descriptor)
            throw .unsafePath
        }
        self.path = path
        self.lock = lock
        self.original = original
        self.mark = mark
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    deinit { discard() }

    func discard() {
        if FileMark(lock) == mark { unlink(lock) }
    }

    func read() throws -> Data {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard descriptor >= 0 else { throw Self.problem(errno) }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              FileVersion(path) == original else { throw BranchProblem.upstreamChanged }
        guard info.st_size <= GitPrograms.limit else { throw BranchProblem.tooLarge }
        let bytes = try source.read(upToCount: GitPrograms.limit + 1) ?? Data()
        guard bytes.count <= GitPrograms.limit else { throw BranchProblem.tooLarge }
        guard fchmod(handle.fileDescriptor, info.st_mode & 0o777) == 0 else { throw Self.problem(errno) }
        return bytes
    }

    func stage(_ data: Data) throws {
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    func commit() throws(BranchProblem) {
        guard FileVersion(path) == original, FileMark(lock) == mark, Darwin.rename(lock, path) == 0 else { throw .unconfirmed }
    }

    /// Retains order, repeated keys, explicit empty values and keys with no value.
    static func section(_ name: String, settings: [BranchSetting]) -> Data {
        var data = Data("\n[branch ".utf8)
        quote(Data(name.utf8), into: &data)
        data.append(contentsOf: [93, 10])
        for setting in settings {
            data.append(9)
            data.append(contentsOf: setting.key.utf8)
            if let value = setting.value {
                data.append(contentsOf: " = ".utf8)
                quote(value, into: &data)
            }
            data.append(10)
        }
        return data
    }

    private static func quote(_ bytes: Data, into output: inout Data) {
        output.append(34)
        for byte in bytes {
            switch byte {
            case 34, 92: output.append(contentsOf: [92, byte])
            case 8: output.append(contentsOf: "\\b".utf8)
            case 9: output.append(contentsOf: "\\t".utf8)
            case 10: output.append(contentsOf: "\\n".utf8)
            default: output.append(byte)
            }
        }
        output.append(34)
    }

    private static func problem(_ reason: Int32) -> BranchProblem {
        switch reason {
        case EEXIST: .git(.gitBusy)
        case ENOSPC, EDQUOT: .git(.noSpace)
        case EACCES, EPERM, EROFS: .git(.denied)
        default: .git(.other)
        }
    }
}
