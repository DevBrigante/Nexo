import Foundation
import NexoProtocol
import Synchronization

/// A merge with places in conflict, already made three times: as it is, and with each of the sides chosen everywhere.
struct ConflictedMerge {
    typealias Entry = MergeConflicts.Entry

    struct File {
        var path: Data
        var kind: ConflictFile.Kind
        /// As it is in the tree with the marks of Git.
        var marked: Entry
        /// What each choice gives. `nil` when it takes the file away.
        var target: Entry?
        var source: Entry?

        /// What has to be read to look at it.
        var blobs: [String] { kind.isDeletion ? [marked.blob] : [marked, target, source].compactMap { $0?.blob } }
        var shown: ConflictFile {
            let name = WorktreeComparison.sanitizePath(path, limit: WorktreeComparison.Limits().maxPathLength)
            return ConflictFile(path: name, rawPath: path.elementsEqual(name.utf8) ? nil : path, kind: kind)
        }
    }

    /// With the marks of Git in it.
    var tree: String
    var files: [File]
}

extension ConflictFile.Kind {
    var isDeletion: Bool { self == .deletedInSource || self == .deletedInTarget }
}

/// What the person chooses in a merge that is not clean. Git makes everything that is written: a choice only takes the file of
/// one of its trees. The merge of the same two commits is always the same, so nothing is kept between one request and another.
extension WorktreeIntegration {
    /// How a merge is made, whatever the person or the repository has. It is made three times, and is always the same one.
    static let merging = [
        ("merge.conflictStyle", "merge"), ("merge.renames", "true"), ("merge.directoryRenames", "conflict"), ("merge.renameLimit", "7000"),
        ("merge.verbosity", "2"), ("diff.algorithm", "histogram"),
    ].map { (name: $0.0, value: $0.1) }

    /// One file, to look at it. Nothing is asked about the folders: what is not in a commit has no part in this.
    func read(_ path: Data, in repository: WorktreeCreation.Repository) -> ConflictReport {
        do throws(Refusal) {
            let ends = try find(repository, until: .init(awakeFor: limits.check))
            try confirmPrograms(ends)
            guard !ends.isAhead else { throw .problem(.failed) }
            let deadline = GitCommand.Deadline(awakeFor: limits.contents)
            try confirmObjects(ends, until: deadline)
            let text = try inScratch(ends.target) { empty throws(Refusal) -> ConflictText in
                guard case .conflicts(let merge) = try mergedTree(ends, empty, until: deadline),
                      let file = merge.files.first(where: { $0.path == path }) else { throw .problem(.failed) }
                guard let text = try look(at: [file], ends, empty, until: deadline, { $0 }).first else { throw .problem(.failed) }
                return text
            }
            return .text(text)
        } catch {
            return switch error {
            case .problem(let problem): .problem(problem)
            case .headChanged(let commit): .headChanged(branch: plan.targetBranch, currentCommit: commit)
            case .sourceChanged(let commit): .sourceChanged(branch: plan.sourceBranch, currentCommit: commit)
            case .conflicts: .problem(.failed)
            }
        }
    }

    /// Git makes the merge again with each side. Whatever is not a choice between two texts is refused here, and nothing but
    /// the files in conflict may depend on the side. `merge` is the command of the first one, without the commits.
    func conflicts(
        _ answer: GitCommand.Answer, _ ends: Ends, _ empty: Empty, again merge: [String], knowsSides: Bool,
        until deadline: GitCommand.Deadline
    ) throws(Refusal) -> ConflictedMerge {
        guard let found = MergeConflicts(answer.data), 1...ConflictLimits.files ~= found.files.count,
              found.files.allSatisfy({ $0.path.count <= ConflictLimits.pathBytes }) else { throw .problem(.unsupportedConflict) }
        guard knowsSides else { throw .problem(.gitTooOld) }
        // Both versions of every file, as Git has them before the merge. What is read later is made only of them: the file with
        // the marks, and what each side gives. One that a side took away counts nothing there, and the base never counts.
        let versions = found.files.flatMap { $0.stages.dropFirst().compactMap { $0?.blob } }
        let sizes = try sizes(of: versions, empty, until: deadline), known = versions.compactMap { sizes[$0] }
        guard known.count == versions.count else { throw .problem(.failed) }
        // Git tells what each one says of itself, which may be any number.
        var left = limits.conflictBytes
        for size in known {
            guard 0...left ~= size else { throw .problem(.unsupportedConflict) }
            left -= size
        }

        let sides = Mutex<[Result<GitCommand.Answer, GitCommand.Failure>?]>([nil, nil])
        let git = git, commits = [ends.target.commit, ends.source.commit]
        let settings = empty.end.settings + Self.merging, folder = empty.folder, stop = stop
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            let answer = Result { () throws(GitCommand.Failure) in
                try git.run(
                    merge + ["-X", ["ours", "theirs"][i]] + commits, in: folder, until: deadline, limit: Self.metadataLimit,
                    .init(settings: settings, stop: stop)
                )
            }
            sides.withLock { $0[i] = answer }
        }
        var changes: [[TreeChange]] = []
        for side in sides.withLock({ $0 }) {
            let answer: GitCommand.Answer
            switch side {
            case .success(let found): answer = found
            case .failure(let failure): throw Self.refusal(failure)
            case nil: throw .problem(.failed)
            }
            // It does not know the option.
            if answer.code == 129 { throw .problem(.gitTooOld) }
            guard answer.isYesOrNo else { throw Self.refusal(answer) }
            guard let left = MergeConflicts(answer.data), left.areDeletions(of: found) else { throw .problem(.unsupportedConflict) }
            changes.append(try self.changes(from: found.tree, to: left.tree, ends.target, until: deadline))
        }

        var files: [ConflictedMerge.File] = []
        let paths = found.files.filter { !$0.isDeletion }.map(\.path)
        guard changes.allSatisfy({ $0.map(\.path) == paths && $0.allSatisfy { $0.oldMode == $0.newMode } }) else {
            throw .problem(.unsupportedConflict)
        }
        var chosen = zip(changes[0], changes[1]).makeIterator()
        for file in found.files {
            if file.isDeletion {
                guard let left = file.stages[1] ?? file.stages[2] else { throw .problem(.failed) }
                files.append(.init(path: file.path, kind: file.kind, marked: left, target: file.stages[1], source: file.stages[2]))
            } else {
                guard let (target, source) = chosen.next(), target.oldObject == source.oldObject else { throw .problem(.failed) }
                let entries = [target.oldObject, target.newObject, source.newObject].map { MergeConflicts.Entry(mode: target.oldMode, blob: $0) }
                guard entries[0].isFile else { throw .problem(.unsupportedConflict) }
                files.append(.init(path: file.path, kind: file.kind, marked: entries[0], target: entries[1], source: entries[2]))
            }
        }
        return ConflictedMerge(tree: found.tree, files: files)
    }

    /// The tree of the merge with these choices, that have to be exactly of the files in conflict.
    func tree(
        of merge: ConflictedMerge, choosing choices: [ConflictChoice], _ empty: Empty, until deadline: GitCommand.Deadline
    ) throws(Refusal) -> String {
        var sides: [Data: ConflictChoice.Side] = [:]
        for choice in choices {
            guard sides.updateValue(choice.side, forKey: choice.path) == nil else { throw .problem(.failed) }
        }
        guard sides.count == merge.files.count else { throw .problem(.failed) }
        var lines = Data(), wanted: [TreeChange] = []
        for file in merge.files {
            guard let side = sides[file.path] else { throw .problem(.failed) }
            let entry = side == .target ? file.target : file.source, nothing = String(repeating: "0", count: file.marked.blob.count)
            lines += Data("\(entry?.mode ?? "0") \(entry?.blob ?? nothing)\t".utf8) + file.path + [0]
            guard entry != file.marked else { continue }
            wanted.append(TreeChange(
                oldMode: file.marked.mode, newMode: entry?.mode ?? TreeChange.nothing, path: file.path,
                oldObject: file.marked.blob, newObject: entry?.blob ?? nothing
            ))
        }
        try demand(["read-tree", merge.tree], at: empty.end, index: empty.index, until: deadline)
        try demand(["update-index", "-z", "--index-info"], at: empty.end, index: empty.index, input: try empty.note(lines), until: deadline)
        let answer = try demand(["write-tree"], at: empty.end, index: empty.index, until: deadline)
        let tree = answer.text.trimmingCharacters(in: .newlines)
        // Only what was chosen, and all of it.
        guard GitCommand.isCommit(tree), try changes(from: merge.tree, to: tree, empty.end, until: deadline) == wanted else {
            throw .problem(.failed)
        }
        return tree
    }

    /// What is in each of the files, for the person to choose. One that cannot be shown refuses them all.
    ///
    /// Several at a time, and never all of them in memory.
    @discardableResult
    func look<Value: Sendable>(
        at files: [ConflictedMerge.File], _ ends: Ends, _ empty: Empty, until deadline: GitCommand.Deadline,
        _ keep: @escaping @Sendable (ConflictText) -> Value
    ) throws(Refusal) -> [Value] {
        let sizes = try sizes(of: files.flatMap(\.blobs), empty, until: deadline)
        var groups: [(files: [ConflictedMerge.File], bytes: Int)] = []
        for file in files {
            let known = file.blobs.compactMap { sizes[$0] }
            guard known.count == file.blobs.count else { throw .problem(.failed) }
            // With both versions and the marks in one of them. What is a text is known only after it is read.
            guard known.allSatisfy({ 0...(4 * ConflictLimits.versionBytes) ~= $0 }) else { throw .problem(.unsupportedConflict) }
            let bytes = known.reduce(0, +)
            if let last = groups.last, last.bytes + bytes <= Self.groupBytes {
                groups[groups.count - 1].files.append(file)
                groups[groups.count - 1].bytes += bytes
            } else {
                groups.append(([file], bytes))
            }
        }
        let found = Mutex<[Result<[Value], Refusal>?]>(groups.map { _ in nil })
        let (git, names, stop) = (git, (ends.target.commit, ends.source.commit), stop)
        let inputs = try groups.map { group throws(Refusal) in try empty.note(Self.list(group.files.flatMap(\.blobs))) }
        let (prefix, settings, folder, work) = (empty.end.prefix, empty.end.settings, empty.folder, groups)
        DispatchQueue.concurrentPerform(iterations: work.count) { i in
            let result = Result { () throws(Refusal) in
                // After one that failed, or late, the others have nothing to do.
                if found.withLock({ $0.contains { if case .failure? = $0 { true } else { false } } }) { throw .problem(.failed) }
                let answer: GitCommand.Answer
                do throws(GitCommand.Failure) {
                    answer = try git.run(
                        prefix + ["cat-file", "--batch"], in: folder, until: deadline, limit: work[i].bytes + work[i].files.count * 1024,
                        .init(settings: settings, inputFile: inputs[i], stop: stop)
                    )
                } catch {
                    throw Self.refusal(error)
                }
                guard answer.code == 0 else { throw Self.refusal(answer) }
                return try Self.texts(work[i].files, answer.data, names, keep)
            }
            found.withLock { $0[i] = result }
        }
        var values: [Value] = []
        for result in found.withLock({ $0 }) {
            guard let result else { throw .problem(.failed) }
            values += try result.get()
        }
        return values
    }

    /// Of what is read at once.
    private static let groupBytes = 8 << 20

    private static func list(_ blobs: [String]) -> Data { Data(blobs.map { $0 + "\n" }.joined().utf8) }

    private func sizes(of blobs: [String], _ empty: Empty, until deadline: GitCommand.Deadline) throws(Refusal) -> [String: Int] {
        let answer = try demand(
            ["cat-file", "--batch-check"], at: empty.end, input: try empty.note(Self.list(blobs)), until: deadline, limit: 1 << 20
        )
        var sizes: [String: Int] = [:]
        for line in answer.text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 3, parts[1] == "blob", let size = Int(parts[2]) else { throw .problem(.failed) }
            sizes[String(parts[0])] = size
        }
        return sizes
    }

    /// `<object> blob <size>`, a line break, that many bytes, and another line break, for each one that was asked.
    private static func texts<Value>(
        _ files: [ConflictedMerge.File], _ answer: Data, _ commits: (target: String, source: String), _ keep: (ConflictText) -> Value
    ) throws(Refusal) -> [Value] {
        var rest = answer[...]
        func next(_ blob: String) throws(Refusal) -> Data {
            guard let end = rest.firstIndex(of: UInt8(ascii: "\n")) else { throw .problem(.failed) }
            let parts = String(decoding: rest[..<end], as: UTF8.self).split(separator: " ")
            guard parts.count == 3, parts[0] == blob, parts[1] == "blob", let size = Int(parts[2]), size >= 0,
                  rest.endIndex - end - 1 > size else { throw .problem(.failed) }
            defer { rest = rest[(end + size + 2)...] }
            return rest[(end + 1)..<(end + 1 + size)]
        }
        var values: [Value] = []
        for file in files {
            var contents: [Data] = []
            for blob in file.blobs { contents.append(try next(blob)) }
            let text = file.kind.isDeletion ? ConflictRegions.text(ofDeletion: file.kind, left: contents[0]) : ConflictRegions(
                marked: contents[0], target: contents[1], source: contents[2], targetCommit: commits.target, sourceCommit: commits.source
            )?.text
            guard let text else { throw .problem(.unsupportedConflict) }
            values.append(keep(text))
        }
        return values
    }
}
