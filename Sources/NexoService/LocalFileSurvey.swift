import CryptoKit
import Foundation
import NexoProtocol

/// Only metadata and digests survive a reading.
struct LocalChoice: Equatable, Sendable {
    let file: LocalFile
    let parents: [LocalIdentity]
    let reading: LocalReading
    let base: LocalBase?
    let tracked: Bool

    func matches(_ other: Self) -> Bool {
        file.path.utf8.elementsEqual(other.file.path.utf8) && parents == other.parents && reading == other.reading
            && base == other.base && tracked == other.tracked
    }
}

struct LocalSource: Equatable, Sendable {
    let folder: String, record: String, branch: String, commit: String
    let root: LocalIdentity, metadata: LocalIdentity, common: LocalIdentity
    let owner: WorktreeRecords.Owner
}

struct LocalSurvey: Sendable {
    let plan: WorktreePlan
    let source: LocalSource
    let destination: String
    let ancestor: LocalIdentity
    let index: Data
    let choices: [LocalChoice]
    let preview: LocalFilesPreview

    func select(_ requested: WorktreePlan, ids: [UUID]) throws -> [LocalChoice] {
        guard case .new(let target, .branch(let branch)) = requested.start,
              requested.project.utf8.elementsEqual(plan.project.utf8), requested.folder.utf8.elementsEqual(plan.folder.utf8),
              target.utf8.elementsEqual(preview.targetBranch.utf8), branch.utf8.elementsEqual(source.branch.utf8),
              !ids.isEmpty else { throw LocalFilesProblem.reviewRequired }
        guard ids.count <= LocalFilesPreview.selectionLimit else { throw LocalFilesProblem.selectionTooLarge }
        let wanted = Set(ids)
        guard !preview.files.contains(where: { !$0.isAvailable && wanted.contains($0.id) })
        else { throw LocalFilesProblem.fileTooLarge }
        let selected = choices.filter { wanted.contains($0.file.id) }
        guard selected.count == ids.count else { throw LocalFilesProblem.reviewRequired }
        guard selected.reduce(0, { $0 + $1.file.size }) <= LocalFilesPreview.totalLimit else {
            throw LocalFilesProblem.selectionTooLarge
        }
        return selected
    }
}

struct LocalFileSurvey: GitWorker {
    let git: GitCommand
    let stop: GitCommand.Stop
    let deadline: GitCommand.Deadline
    let repository: WorktreeCreation.Repository
    /// Only after worktree add, when a brief lock would otherwise strand a new worktree.
    var retryIndex: (@Sendable () -> Void)? = nil

    private static let operations = [
        "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "BISECT_LOG", "rebase-merge", "rebase-apply", "sequencer",
    ]

    func source(for branch: String, outside destination: String?) throws -> LocalSource {
        let answer = try demand(["worktree", "list", "--porcelain", "-z"], in: repository.top, until: deadline, limit: 1 << 20)
        let list = GitCommand.parseWorktrees(answer.data)
        let found = list.worktrees.filter { $0.branch?.utf8.elementsEqual(branch.utf8) == true }
        guard list.isWhole, list.worktrees.count <= GitCommand.worktreeLimit, found.count == 1, let tree = found.first,
              tree.creation == .done, !WorktreeCreation.hasLink(in: "", to: tree.path + "/.git"),
              let record = WorktreeRecords.record(of: tree.path), !Departure.isThere(record + "/locked")
        else { throw LocalFilesProblem.unavailable }
        if let destination {
            // An initial combining mark can form a single Character with the preceding slash.
            guard !list.worktrees.contains(where: {
                destination.utf8.starts(with: ($0.path + "/").utf8) || FolderPlace.rest(of: destination, in: $0.path) != nil
            })
            else { throw WorktreeProblem.folderInvalid }
        }
        let owner = repository.records.owner(of: tree.path)
        switch owner {
        case .main where tree.isMain, .linked where !tree.isMain: break
        default: throw LocalFilesProblem.unavailable
        }
        let source = LocalSource(
            folder: tree.path, record: record, branch: branch, commit: tree.commit,
            root: try LocalDirectory.root(tree.path).identity, metadata: try LocalDirectory.root(record).identity,
            common: try LocalDirectory.root(repository.records.common).identity, owner: owner
        )
        try verify(source)
        return source
    }

    func verify(_ source: LocalSource) throws {
        let record = source.record
        guard !Self.operations.contains(where: { Departure.isThere(record + "/" + $0) })
        else { throw LocalFilesProblem.operationUnderway }
        let until = SuspendingClock.now + .seconds(2)
        while Departure.isThere(record + "/index.lock") {
            try LocalBudget(stop: stop, deadline: deadline).check()
            guard let retryIndex, SuspendingClock.now < until else { throw WorktreeProblem.gitBusy }
            retryIndex()
        }
        guard !["HEAD.lock", "locked"].contains(where: { Departure.isThere(record + "/" + $0) })
        else { throw WorktreeProblem.gitBusy }
        guard !WorktreeCreation.hasLink(in: record, to: "index"), !WorktreeCreation.hasLink(in: record, to: "HEAD"),
              !WorktreeCreation.hasLink(in: source.folder, to: ".git"),
              repository.records.owner(of: source.folder) == source.owner,
              WorktreeRecords.record(of: source.folder) == record,
              try LocalDirectory.root(source.folder).identity == source.root,
              try LocalDirectory.root(record).identity == source.metadata,
              try LocalDirectory.root(repository.records.common).identity == source.common
        else { throw LocalFilesProblem.reviewRequired }
        let place = ["--git-dir", record, "--work-tree", source.folder]
        let head = try demand(place + ["symbolic-ref", "--no-recurse", "HEAD"], in: source.folder, until: deadline)
        let oid = try demand(place + ["rev-parse", "--verify", "HEAD^{commit}"], in: source.folder, until: deadline)
        guard head.data.elementsEqual("refs/heads/\(source.branch)\n".utf8), oid.data.elementsEqual("\(source.commit)\n".utf8)
        else { throw LocalFilesProblem.reviewRequired }
    }

    static func existingAncestor(of destination: String) throws -> String {
        var above = destination
        while !Departure.isThere(above) {
            let bytes = above.utf8
            guard above != "/", let slash = bytes.lastIndex(of: UInt8(ascii: "/")) else { throw WorktreeProblem.folderInvalid }
            above = slash == bytes.startIndex ? "/" : String(decoding: bytes[..<slash], as: UTF8.self)
        }
        return above
    }

    func inspect(_ plan: WorktreePlan, destination: String) throws -> LocalSurvey {
        guard case .new(let target, .branch(let branch)) = plan.start else { throw LocalFilesProblem.unavailable }
        let source = try source(for: branch, outside: destination)
        let ancestor = try LocalDirectory.root(Self.existingAncestor(of: destination)).identity
        let reading = try read(source)
        let preview = LocalFilesPreview(
            ticket: UUID(), sourceFolder: source.folder, sourceBranch: branch, targetBranch: target, files: reading.files,
            hasProtected: reading.hasProtected, hasIgnored: reading.hasIgnored
        )
        return LocalSurvey(
            plan: plan, source: source, destination: destination, ancestor: ancestor, index: reading.index,
            choices: reading.choices, preview: preview
        )
    }

    func count(_ branch: String) throws -> LocalFileCount {
        let source = try source(for: branch, outside: nil)
        let reading = try read(source)
        return LocalFileCount(folder: source.folder, available: reading.files.count { $0.isAvailable })
    }

    private struct Reading {
        let index: Data
        let choices: [LocalChoice]
        let files: [LocalFile]
        let hasProtected: Bool
        let hasIgnored: Bool
    }

    private func read(_ source: LocalSource) throws -> Reading {
        let commands = try commands(for: source)
        var budget = LocalBudget(stop: stop, deadline: deadline)
        let inventory = try LocalInventory(commands, source.commit, budget)
        let root = try LocalDirectory.root(source.folder)
        guard root.identity == source.root else { throw LocalFilesProblem.reviewRequired }
        // check-ignore refuses a path beyond a symlink. Do not let Git resolve a parent that we would not open.
        let candidates = try inventory.candidates().filter { path in
            try budget.check()
            guard let name = GitCommand.parts(path).last, let parent = try root.parent(of: path) else { return false }
            return try parent.stamp(name) != nil
        }
        let ignored = try commands.ignored(candidates)
        // A clean tracked file using a filter still rules out a copy.
        let checked = inventory.index.union(candidates.map { Data($0.utf8) })
        try commands.checkFilters(checked.map { String(decoding: $0, as: UTF8.self) })
        var choices: [LocalChoice] = [], files: [LocalFile] = [], hasProtected = false, names = 0
        for path in candidates {
            try budget.check()
            let raw = Data(path.utf8)
            if ignored.contains(raw) { continue }
            let tracked = inventory.index.contains(raw)
            guard LocalFilePolicy.allows(path, tracked: tracked) else { hasProtected = true; continue }
            guard let name = GitCommand.parts(path).last, let parent = try root.parent(of: path),
                  let stamp = try parent.stamp(name) else { continue }
            let file = LocalFile(id: UUID(), path: path, size: stamp.size)
            if file.isAvailable {
                guard let result = try parent.read(name, for: .inspect, budget: &budget),
                      result.reading.stamp == stamp else { throw LocalFilesProblem.reviewRequired }
                if result.reading.sensitive { hasProtected = true; continue }
                choices.append(LocalChoice(
                    file: file, parents: parent.chain, reading: result.reading, base: inventory.tree[raw], tracked: tracked
                ))
            }
            names += raw.count
            guard files.count < LocalFilesPreview.listLimit, names <= 256 << 10 else { throw LocalFilesProblem.tooManyFiles }
            files.append(file)
        }
        try verify(source)
        guard try commands.indexDigest() == inventory.digest,
              try commands.ignored(files.map(\.path)).isEmpty else { throw LocalFilesProblem.reviewRequired }
        return Reading(
            index: inventory.digest, choices: choices, files: files, hasProtected: hasProtected,
            hasIgnored: !ignored.isEmpty || inventory.hasIgnored
        )
    }

    func commands(for source: LocalSource) throws -> LocalQueries {
        try commands(in: source.folder, record: source.record)
    }

    func commands(in folder: String, record: String) throws -> LocalQueries {
        let place = ["--git-dir", record, "--work-tree", folder]
        let project = try programs(in: repository.top, until: deadline)
        let local = try programs(in: folder, of: place, until: deadline)
        guard !project.isPartialClone, !local.isPartialClone else { throw WorktreeProblem.filesMissing }
        let queries = LocalQueries(worker: self, folder: folder, place: place, settings: project.off + local.off)
        try queries.checkSettings()
        return queries
    }
}

/// All names supplied to Git start with ./ so a leading colon is literal even with check-ignore.
struct LocalQueries {
    let worker: LocalFileSurvey
    let folder: String
    let place: [String]
    let settings: [(name: String, value: String)]

    func list(_ arguments: [String], paths: [String]? = nil, allowNo: Bool = false) throws -> Data {
        let input = paths.map { names in
            var data = Data()
            for name in names {
                data.append(contentsOf: "./".utf8)
                data.append(contentsOf: name.utf8)
                data.append(0)
            }
            return data
        }
        let options = GitCommand.Options(
            settings: settings + [("core.untrackedCache", "false"), ("core.ignoreStat", "false")],
            stop: worker.stop, input: input, rejectWarnings: true
        )
        let answer: GitCommand.Answer
        do throws(GitCommand.Failure) {
            answer = try worker.git.run(place + arguments, in: folder,
                                        until: worker.deadline, limit: 8 << 20, options)
        } catch {
            if error == .tooMuch { throw LocalFilesProblem.tooManyFiles }
            throw WorktreeProblem(error)
        }
        guard answer.code == 0 || (allowNo && answer.code == 1 && answer.data.isEmpty),
              !allowNo || answer.code == 1 || !answer.data.isEmpty,
              answer.data.isEmpty || answer.data.last == 0 else { throw WorktreeProblem.other }
        return answer.data
    }

    func checkSettings() throws {
        let settings = try list(GitPrograms.question)
        guard let programs = GitPrograms(settings), programs.isOff, !programs.isConditional else { throw WorktreeProblem.needsPrograms }
        guard !programs.isPartialClone else { throw WorktreeProblem.filesMissing }
        for field in settings.split(separator: 0) {
            let line = field.split(separator: 10, maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(decoding: line[0], as: UTF8.self).lowercased()
            if key == "core.worktree" { throw LocalFilesProblem.unsafeIndex }
            if ["core.sparsecheckout", "core.splitindex"].contains(key),
               line.count != 2 || !["false", "0", "off", "no"].contains(String(decoding: line[1], as: UTF8.self).lowercased()) {
                throw LocalFilesProblem.unsafeIndex
            }
        }
    }

    func status() throws -> Data {
        try list(["status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all", "--ignore-submodules=all"])
    }

    func index() throws -> Data { try list(["ls-files", "-v", "--stage", "--sparse", "-z", "--"]) }
    func indexDigest() throws -> Data { Data(SHA256.hash(data: try index())) }

    func ignored(_ paths: [String]) throws -> Set<Data> {
        guard !paths.isEmpty else { return [] }
        let data = try list(["check-ignore", "--no-index", "-z", "--stdin"], paths: paths, allowNo: true)
        let known = Set(paths.map { Data($0.utf8) })
        var result = Set<Data>()
        for path in data.split(separator: 0) {
            let raw = Data(path.dropFirst(2))
            guard path.starts(with: "./".utf8), known.contains(raw) else { throw WorktreeProblem.other }
            result.insert(raw)
        }
        return result
    }

    func checkFilters(_ paths: [String]) throws {
        guard !paths.isEmpty else { return }
        for flags in [[], ["--cached"]] {
            let result = try list(["check-attr", "-z", "--stdin"] + flags + ["filter"], paths: paths)
            let fields = result.split(separator: 0, omittingEmptySubsequences: false)
            guard fields.count == 3 * paths.count + 1 else { throw WorktreeProblem.other }
            for (i, path) in paths.enumerated() {
                guard fields[3 * i].elementsEqual(("./" + path).utf8), fields[3 * i + 1].elementsEqual("filter".utf8)
                else { throw WorktreeProblem.other }
                let value = fields[3 * i + 2]
                guard value.elementsEqual("unspecified".utf8) || value.elementsEqual("unset".utf8)
                else { throw WorktreeProblem.needsPrograms }
            }
        }
    }
}
