import CNexoPosix
import Foundation
import NexoProtocol

/// A single invocation on the maker's worker thread. The choice has already been consumed by the connection.
final class LocalFileCopy {
    let survey: LocalSurvey
    let selected: [LocalChoice]
    let writes: LocalWrites
    private(set) var phase = LocalFilesOutcome.Phase.checking
    private(set) var problem: LocalFilesProblem?
    private var destination: LocalIdentity?
    private var metadata: LocalIdentity?

    init(_ survey: LocalSurvey, _ selected: [LocalChoice], _ writes: LocalWrites) {
        self.survey = survey
        self.selected = selected
        self.writes = writes
    }

    private func attempt(_ work: () throws -> Void) throws(WorktreeProblem) {
        do { try work() }
        catch let issue as LocalFilesProblem {
            problem = issue
            throw .other
        } catch let issue as WorktreeProblem { throw issue }
        catch { throw .other }
    }

    /// Under the repository and destination reservations, before Git makes any change.
    func confirm(
        _ creation: WorktreeCreation, _ repository: WorktreeCreation.Repository, _ commit: String, _ folder: String
    ) throws(WorktreeProblem) {
        try attempt {
            guard commit == survey.source.commit, folder.utf8.elementsEqual(survey.destination.utf8)
            else { throw LocalFilesProblem.reviewRequired }
            let worker = LocalFileSurvey(
                git: creation.git, stop: creation.stop, deadline: .init(awakeFor: creation.limits.contents), repository: repository
            )
            let next = try worker.inspect(survey.plan, destination: folder)
            guard survey.source == next.source, survey.ancestor == next.ancestor, survey.index == next.index,
                  selected.allSatisfy({ choice in next.choices.contains(where: { choice.matches($0) }) })
            else { throw LocalFilesProblem.reviewRequired }
            try worker.verify(survey.source)
        }
    }

    func willWrite() throws(WorktreeProblem) {
        try attempt {
            let above = try LocalFileSurvey.existingAncestor(of: survey.destination)
            guard try LocalDirectory.root(above).identity == survey.ancestor else { throw LocalFilesProblem.reviewRequired }
            guard writes.supportsRenames(above) else { throw WorktreeProblem.folderInvalid }
        }
        phase = .creating
    }

    func remember(_ folder: String, _ record: String) throws(WorktreeProblem) {
        try attempt {
            destination = try LocalDirectory.root(folder).identity
            metadata = try LocalDirectory.root(record).identity
        }
    }

    func publish(
        _ creation: WorktreeCreation, _ repository: WorktreeCreation.Repository, _ record: String, _ identity: String
    ) throws(WorktreeProblem) {
        phase = .copying
        try attempt {
            let source = survey.source, folder = survey.destination
            let deadline = GitCommand.Deadline(awakeFor: creation.limits.files)
            var budget = LocalBudget(stop: creation.stop, deadline: deadline)
            let worker = LocalFileSurvey(
                git: creation.git, stop: creation.stop, deadline: deadline, repository: repository, retryIndex: writes.retryIndex
            )
            func verifyRegistration() throws {
                guard !WorktreeCreation.hasLink(in: folder, to: ".git"),
                      repository.records.owner(of: folder) == .linked(identity: identity),
                      WorktreeRecords.record(of: folder) == record,
                      try LocalDirectory.root(folder).identity == destination,
                      try LocalDirectory.root(record).identity == metadata,
                      LocalGit.content(of: record + "/locked") == WorktreeCreation.copyLockReason,
                      LocalGit.content(of: record + "/HEAD")?.utf8.elementsEqual("ref: refs/heads/\(survey.preview.targetBranch)".utf8) == true
                else { throw LocalFilesProblem.reviewRequired }
            }
            func verifyTarget() throws {
                try verifyRegistration()
                let head = try worker.demand(
                    ["--git-dir", record, "--work-tree", folder, "rev-parse", "--verify", "HEAD^{commit}"],
                    in: folder, until: deadline
                )
                guard head.data.elementsEqual("\(source.commit)\n".utf8) else { throw LocalFilesProblem.reviewRequired }
            }
            try verifyTarget()
            guard try worker.source(for: source.branch, outside: nil) == source else { throw LocalFilesProblem.reviewRequired }
            let commands = try worker.commands(for: source)
            let paths = selected.map { $0.file.path }
            var nextCheck = SuspendingClock.now + .seconds(2)
            func verifyBatch() throws {
                try worker.verify(source)
                try verifyTarget()
                guard try commands.indexDigest() == survey.index, try commands.ignored(paths).isEmpty
                else { throw LocalFilesProblem.reviewRequired }
                try commands.checkFilters(paths)
                nextCheck = .now + .seconds(2)
            }
            // A single large checkout file can take longer than the interval between Git checks.
            budget.onProgress = {
                if SuspendingClock.now >= nextCheck { try verifyBatch() }
            }
            let root = try LocalDirectory.root(folder)
            guard root.identity == destination else { throw LocalFilesProblem.reviewRequired }
            let target = try worker.commands(in: folder, record: record)
            try target.checkFilters(paths)
            guard try target.status().isEmpty else { throw LocalFilesProblem.reviewRequired }
            var originals: [UUID: LocalReading] = [:]
            for choice in selected where choice.replacesFile {
                let path = choice.file.path
                guard let name = GitCommand.parts(path).last, let parent = try root.parent(of: path),
                      let original = try parent.read(name, for: .checkout, budget: &budget)
                else { throw LocalFilesProblem.reviewRequired }
                originals[choice.file.id] = original.reading
            }
            // Bracket the readings so edits during a long scan cannot become the accepted checkout.
            try verifyBatch()
            guard try target.status().isEmpty else { throw LocalFilesProblem.reviewRequired }
            var published: [(String, LocalStamp, [LocalIdentity])] = []
            for choice in selected {
                let path = choice.file.path
                try budget.check()
                guard let name = GitCommand.parts(path).last, LocalFilePolicy.allows(path, tracked: choice.tracked),
                      let input = try LocalDirectory.root(source.folder).parent(of: path), input.chain == choice.parents,
                      let file = try input.read(name, for: .copy, budget: &budget),
                      file.reading == choice.reading, !file.reading.sensitive else { throw LocalFilesProblem.reviewRequired }
                try verifyRegistration()
                guard let checked = try LocalDirectory.root(source.folder).parent(of: path), checked.chain == input.chain,
                      try checked.stamp(name) == choice.reading.stamp else { throw LocalFilesProblem.reviewRequired }
                try budget.check()
                guard let parent = try root.parent(of: path, create: true) else { throw WorktreeProblem.folderInvalid }
                let temporary = ".nexo-copy-" + UUID().uuidString
                let saved = try writes.save(file.bytes, in: parent, as: temporary, executable: file.reading.stamp.executable, budget)
                guard let written = try parent.read(temporary, for: .checkout, budget: &budget),
                      written.reading.stamp == saved, written.reading.digest == choice.reading.digest
                else { throw LocalFilesProblem.reviewRequired }
                if published.isEmpty { try verifyBatch() }
                guard let current = try LocalDirectory.root(source.folder).parent(of: path), current.chain == input.chain,
                      try current.stamp(name) == choice.reading.stamp,
                      try LocalDirectory.root(folder).parent(of: path)?.chain == parent.chain,
                      try parent.stamp(temporary) == saved else { throw LocalFilesProblem.reviewRequired }
                try verifyRegistration()
                try budget.check()
                try parent.publish(
                    temporary, saved, as: name, over: originals[choice.file.id], budget: &budget, afterSwap: writes.afterSwap
                )
                guard let stamp = try parent.stamp(name), stamp.identity == saved.identity else { throw WorktreeProblem.other }
                published.append((path, stamp, parent.chain))
            }
            try verifyBatch()
            for (path, stamp, chain) in published {
                try budget.check()
                guard let name = GitCommand.parts(path).last, let parent = try root.parent(of: path), parent.chain == chain,
                      try parent.stamp(name) == stamp else { throw LocalFilesProblem.reviewRequired }
            }
        }
        phase = .unlocking
    }
}

/// All writes are to a new file, never to a file found by name.
struct LocalWrites: Sendable {
    var supportsRenames: @Sendable (String) -> Bool = { nexo_supports_copy_renames($0) == 1 }
    var write: @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) }
    var finish: @Sendable (Int32) -> Int32 = { close($0) }
    var retryIndex: @Sendable () -> Void = { usleep(20_000) }
    var afterSwap: @Sendable (String) -> Void = { _ in }

    func save(
        _ bytes: Data, in parent: LocalDirectory, as name: String, executable: Bool, _ budget: LocalBudget
    ) throws -> LocalStamp {
        try budget.check()
        let mode: mode_t = executable ? 0o700 : 0o600
        let fd = openat(parent.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, mode)
        guard fd >= 0 else { throw LocalDirectory.failure }
        var closed = false
        defer { if !closed { close(fd) } }
        guard fchmod(fd, mode) == 0 else { throw LocalDirectory.failure }
        try bytes.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                try budget.check()
                try budget.onProgress?()
                let count = write(fd, buffer.baseAddress! + offset, min(64 << 10, buffer.count - offset))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw LocalDirectory.failure }
                offset += count
            }
        }
        var info = stat()
        guard fsync(fd) == 0, fstat(fd, &info) == 0 else { throw LocalDirectory.failure }
        closed = true
        guard finish(fd) == 0 else { throw LocalDirectory.failure }
        guard let stamp = LocalStamp(info), stamp.size == bytes.count, stamp.mode & 0o7777 == mode
        else { throw WorktreeProblem.other }
        return stamp
    }
}

extension LocalDirectory {
    /// Keep the outgoing entry until its identity and bytes match the clean checkout.
    func publish(
        _ temporary: String, _ saved: LocalStamp, as name: String, over base: LocalReading?, budget: inout LocalBudget,
        afterSwap: (String) -> Void
    ) throws {
        guard let base else {
            guard renameatx_np(fd, temporary, fd, name, UInt32(RENAME_EXCL)) == 0 else { throw Self.failure }
            return
        }
        guard try stamp(name) == base.stamp else { throw LocalFilesProblem.reviewRequired }
        guard renameatx_np(fd, temporary, fd, name, UInt32(RENAME_SWAP)) == 0 else { throw Self.failure }
        do {
            guard let installed = try stamp(name), installed.matchesAfterRename(saved)
            else { throw LocalFilesProblem.reviewRequired }
            afterSwap(temporary)
            guard let outgoing = try read(temporary, for: .checkout, budget: &budget),
                  outgoing.reading.stamp.matchesAfterRename(base.stamp), outgoing.reading.digest == base.digest,
                  try stamp(name) == installed, try stamp(temporary) == outgoing.reading.stamp
            else { throw LocalFilesProblem.reviewRequired }
            try budget.check()
            guard unlinkat(fd, temporary, 0) == 0 else { throw Self.failure }
        } catch {
            // Restore a late edit, but never displace a third file installed after the swap.
            if (try? stamp(name))?.matchesAfterRename(saved) == true,
               (try? stamp(temporary))?.identity == base.stamp.identity {
                _ = renameatx_np(fd, temporary, fd, name, UInt32(RENAME_SWAP))
            }
            throw error
        }
    }
}
