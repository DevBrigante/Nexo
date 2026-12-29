import Foundation
import NexoProtocol

/// Read-only comparison between the committed changes of a worktree and a target branch (`merge-base(target, source)..source`).
/// Never writes to the repository, never runs hooks, filters, external diff drivers, or textconv programs.
struct WorktreeComparison {
    struct Limits: Sendable {
        var compare = Duration.seconds(15)
        var summary = Duration.seconds(3)
        var maxFiles = 200
        var maxDiffBytes = 2 << 20
        var maxFileBytes = 256 << 10
        var maxFileLines = 2000
        var maxLineLength = 4096
        var maxPathLength = 512
        var metadataLimit = 8 << 20
        var summaryLimit = 4 << 20
        var statusLimit = 1 << 20
    }

    let git: GitCommand
    var limits = Limits()
    let stop: GitCommand.Stop

    /// Full comparison for the compare modal.
    func compare(_ request: WorktreeCompareRequest) -> WorktreeCompareReport {
        let deadline = GitCommand.Deadline(awakeFor: limits.compare)
        do throws(WorktreeCompareProblem) {
            let context = try prepare(request, until: deadline)
            let sourceHasChanges = try checkSourceHasChanges(context, until: deadline)
            let header = WorktreeDiffHeader(
                sourceBranch: request.sourceBranch, targetBranch: request.targetBranch,
                sourceCommit: context.sourceCommit, targetCommit: context.targetCommit,
                mergeBase: context.mergeBase, sourceHasChanges: sourceHasChanges
            )
            if context.mergeBase == context.sourceCommit { return .identical(header) }

            let rawAnswer = try demand(
                context.prefix + [
                    "diff-tree", "-r", "-z", "--raw", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                    "--abbrev=40", context.mergeBase, context.sourceCommit, "--",
                ],
                in: context.sourcePath, until: deadline, limit: limits.metadataLimit, settings: context.off
            )
            let numstatAnswer = try demand(
                context.prefix + [
                    "diff", "--numstat", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                    "--submodule=short", context.mergeBase, context.sourceCommit, "--",
                ],
                in: context.sourcePath, until: deadline, limit: limits.metadataLimit, settings: context.off
            )

            let rawEntries = Self.parseRaw(rawAnswer.data)
            let numstatEntries = Self.parseNumstat(numstatAnswer.data)
            guard !rawEntries.isEmpty else { return .identical(header) }

            let statsByPath = Dictionary(numstatEntries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
            var totalAdded = 0, totalRemoved = 0
            for entry in numstatEntries {
                totalAdded += entry.added
                totalRemoved += entry.removed
            }
            let totalFiles = rawEntries.count
            var isTruncated = totalFiles > limits.maxFiles
            let capped = Array(rawEntries.prefix(limits.maxFiles))

            var files: [DiffFile] = []
            files.reserveCapacity(capped.count)
            for entry in capped {
                let stat = statsByPath[entry.path]
                let displayPath = Self.sanitizePath(entry.path, limit: limits.maxPathLength)
                let rawPath = entry.path.elementsEqual(displayPath.utf8) ? nil : entry.path
                let kind = Self.fileKind(oldMode: entry.oldMode, newMode: entry.newMode, isBinary: stat?.isBinary ?? false)
                var oldBytes: Int64?, newBytes: Int64?
                if kind == .binary {
                    oldBytes = try blobSize(entry.oldOid, context: context, until: deadline)
                    newBytes = try blobSize(entry.newOid, context: context, until: deadline)
                }
                files.append(DiffFile(
                    path: displayPath, rawPath: rawPath, oldPath: nil, change: entry.change, kind: kind,
                    addedLines: stat?.added ?? 0, removedLines: stat?.removed ?? 0,
                    oldBytes: oldBytes, newBytes: newBytes, hunks: [], isTruncated: false
                ))
            }

            if files.contains(where: { $0.kind != .binary }) {
                try populateHunks(
                    &files, rawEntries: capped, context: context, isTruncated: &isTruncated, until: deadline
                )
            }

            return .diff(WorktreeDiff(
                header: header, addedLines: totalAdded, removedLines: totalRemoved,
                totalFiles: totalFiles, files: files, isTruncated: isTruncated
            ))
        } catch {
            return .problem(error)
        }
    }

    /// Lightweight diff summary for the worktree panel row and canvas area label.
    func summary(_ request: WorktreeCompareRequest) -> WorktreeDiffSummaryReport {
        let deadline = GitCommand.Deadline(awakeFor: limits.summary)
        do throws(WorktreeCompareProblem) {
            let context = try prepare(request, until: deadline)
            if context.mergeBase == context.sourceCommit {
                return .summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0))
            }
            let answer = try demand(
                context.prefix + [
                    "diff", "--numstat", "-z", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                    "--submodule=short", context.mergeBase, context.sourceCommit, "--",
                ],
                in: context.sourcePath, until: deadline, limit: limits.summaryLimit, settings: context.off
            )
            let entries = Self.parseNumstat(answer.data)
            let added = entries.reduce(0) { $0 + $1.added }
            let removed = entries.reduce(0) { $0 + $1.removed }
            return .summary(WorktreeDiffSummary(files: entries.count, addedLines: added, removedLines: removed))
        } catch {
            return .unavailable
        }
    }

    // MARK: Preparation

    private struct Context {
        let sourcePath: String
        let sourceRecord: String
        let sourceCommit: String
        let targetCommit: String
        let mergeBase: String
        let off: [(name: String, value: String)]

        var prefix: [String] { ["--git-dir", sourceRecord] }
    }

    private func prepare(
        _ request: WorktreeCompareRequest, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> Context {
        guard let repository = WorktreeCreation.Repository(project: request.project) else { throw .notRepository }
        guard GitCommand.isPath(request.sourcePath), let sourcePath = GitCommand.resolved(request.sourcePath) else {
            throw .sourceMissing
        }
        switch repository.records.owner(of: sourcePath) {
        case .main, .linked: break
        case .other: throw .sourceMissing
        case .unreadable(let reason): throw reason == EACCES || reason == EPERM ? .noAccess : .sourceMissing
        }
        guard let sourceRecord = WorktreeRecords.record(of: sourcePath) else { throw .sourceMissing }
        guard Self.isUsableBranchName(request.sourceBranch), Self.isUsableBranchName(request.targetBranch) else {
            throw .branchMissing
        }
        guard request.sourceBranch != request.targetBranch else { throw .sameBranch }

        let prefix = ["--git-dir", sourceRecord]
        let rawConfig = try demand(
            prefix + GitPrograms.question, in: sourcePath, until: deadline, limit: GitPrograms.limit
        )
        guard let programs = GitPrograms(rawConfig.data) else { throw .failed }
        guard !programs.isConditional else { throw .conditionalSettings }
        guard !programs.isPartialClone else { throw .partialClone }
        try confirmOff(programs, prefix: prefix, in: sourcePath, until: deadline)

        let head = try ask(
            prefix + ["symbolic-ref", "--quiet", "HEAD"], in: sourcePath, until: deadline, settings: programs.off
        )
        if head.code == 1 { throw .detachedHead }
        guard head.code == 0 else { throw Self.complaintProblem(head.complaint) }
        let activeRef = head.text.trimmingCharacters(in: .newlines)
        guard activeRef == "refs/heads/\(request.sourceBranch)" else { throw .branchMissing }

        let sourceCommit = try resolveBranch(
            request.sourceBranch, prefix: prefix, in: sourcePath, off: programs.off, until: deadline
        )
        let targetCommit = try resolveBranch(
            request.targetBranch, prefix: prefix, in: sourcePath, off: programs.off, until: deadline
        )

        let baseAnswer = try ask(
            prefix + ["merge-base", "--", targetCommit, sourceCommit],
            in: sourcePath, until: deadline, settings: programs.off
        )
        if baseAnswer.code == 1 { throw .unrelatedHistories }
        guard baseAnswer.code == 0 else { throw Self.complaintProblem(baseAnswer.complaint) }
        let mergeBase = baseAnswer.text.trimmingCharacters(in: .newlines)
        guard GitCommand.isCommit(mergeBase) else { throw .failed }

        return Context(
            sourcePath: sourcePath, sourceRecord: sourceRecord, sourceCommit: sourceCommit,
            targetCommit: targetCommit, mergeBase: mergeBase, off: programs.off
        )
    }

    private func confirmOff(
        _ programs: GitPrograms, prefix: [String], in folder: String, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) {
        let settings = try demand(
            prefix + GitPrograms.question, in: folder, until: deadline, limit: GitPrograms.limit, settings: programs.off
        )
        guard let left = GitPrograms(settings.data) else { throw .failed }
        guard !left.isConditional else { throw .conditionalSettings }
        guard !left.isPartialClone else { throw .partialClone }
        guard left.isOff else { throw .needsPrograms }
    }

    private func resolveBranch(
        _ name: String, prefix: [String], in folder: String, off: [(name: String, value: String)],
        until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> String {
        let answer = try ask(
            prefix + ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(name)^{commit}"],
            in: folder, until: deadline, settings: off + Self.keeping(name)
        )
        guard answer.code == 0 else {
            if let complaint = answer.complaint { throw Self.complaintProblem(complaint) }
            throw .branchMissing
        }
        let commit = answer.text.trimmingCharacters(in: .newlines)
        guard GitCommand.isCommit(commit) else { throw .branchMissing }
        return commit
    }

    /// Checks for uncommitted changes or untracked files in `sourcePath` without running filters or fsmonitor.
    private func checkSourceHasChanges(
        _ context: Context, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> Bool {
        do throws(GitCommand.Failure) {
            let answer = try git.run(
                context.prefix + [
                    "--work-tree", context.sourcePath, "status", "--porcelain=v1", "-z",
                    "--untracked-files=normal", "--ignore-submodules=all",
                ],
                in: context.sourcePath, until: deadline, limit: limits.statusLimit,
                GitCommand.Options(settings: context.off, stop: stop)
            )
            guard answer.code == 0 else { return false }
            return !answer.data.isEmpty
        } catch .tooMuch {
            // More than 1 MiB of status output means there are certainly uncommitted/untracked changes.
            return true
        } catch {
            throw Self.failureProblem(error)
        }
    }

    // MARK: Diff reading

    private func populateHunks(
        _ files: inout [DiffFile], rawEntries: [RawEntry], context: Context, isTruncated: inout Bool,
        until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) {
        // Fast path: one commit-to-commit diff command when the file list was not truncated.
        if !isTruncated {
            do throws(GitCommand.Failure) {
                let answer = try git.run(
                    context.prefix + [
                        "diff", "-U3", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                        "--submodule=short", context.mergeBase, context.sourceCommit, "--",
                    ],
                    in: context.sourcePath, until: deadline, limit: limits.maxDiffBytes,
                    GitCommand.Options(settings: context.off, stop: stop)
                )
                guard answer.code == 0 else { throw .killed }
                let sections = Self.splitDiffSections(answer.data)
                if sections.count == files.count {
                    for i in files.indices where files[i].kind != .binary {
                        let parsed = Self.parseFileHunks(
                            sections[i], maxLines: limits.maxFileLines, maxBytes: limits.maxFileBytes,
                            maxLineLength: limits.maxLineLength
                        )
                        files[i].hunks = parsed.hunks
                        files[i].isTruncated = parsed.isTruncated
                        if parsed.isTruncated { isTruncated = true }
                    }
                    return
                }
            } catch .tooMuch {
                // Fall back to reading files individually within the byte budget.
            } catch {
                throw Self.failureProblem(error)
            }
        }

        // Per-file fallback: reads within the total diff budget and classifies huge single files as `.tooLarge`.
        var remaining = limits.maxDiffBytes
        for i in files.indices where files[i].kind != .binary {
            guard remaining > 0 else {
                files[i].isTruncated = true
                isTruncated = true
                continue
            }
            guard let pathString = String(validating: rawEntries[i].path, as: UTF8.self),
                  !pathString.utf8.contains(0) else {
                files[i].isTruncated = true
                isTruncated = true
                continue
            }
            let fileBudget = min(remaining, limits.maxFileBytes)
            do throws(GitCommand.Failure) {
                let answer = try git.run(
                    context.prefix + [
                        "diff", "-U3", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                        "--submodule=short", context.mergeBase, context.sourceCommit, "--", pathString,
                    ],
                    in: context.sourcePath, until: deadline, limit: fileBudget,
                    GitCommand.Options(settings: context.off, stop: stop)
                )
                guard answer.code == 0 else {
                    files[i].isTruncated = true
                    isTruncated = true
                    continue
                }
                remaining = max(0, remaining - answer.data.count)
                let parsed = Self.parseFileHunks(
                    answer.data, maxLines: limits.maxFileLines, maxBytes: limits.maxFileBytes,
                    maxLineLength: limits.maxLineLength
                )
                files[i].hunks = parsed.hunks
                files[i].isTruncated = parsed.isTruncated
                if parsed.isTruncated { isTruncated = true }
            } catch .tooMuch {
                isTruncated = true
                files[i].isTruncated = true
                if remaining >= limits.maxFileBytes {
                    files[i].kind = .tooLarge
                    files[i].oldBytes = try blobSize(rawEntries[i].oldOid, context: context, until: deadline)
                    files[i].newBytes = try blobSize(rawEntries[i].newOid, context: context, until: deadline)
                } else {
                    remaining = 0
                }
            } catch {
                throw Self.failureProblem(error)
            }
        }
    }

    private func blobSize(
        _ oid: String, context: Context, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> Int64? {
        guard GitCommand.isCommit(oid), oid.contains(where: { $0 != "0" }) else { return nil }
        let answer = try ask(
            context.prefix + ["cat-file", "-s", "--", oid],
            in: context.sourcePath, until: deadline, limit: 128, settings: context.off
        )
        guard answer.code == 0 else { return nil }
        return Int64(answer.text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: Parsers (internal for direct testing)

    struct RawEntry: Equatable {
        var oldMode: String
        var newMode: String
        var oldOid: String
        var newOid: String
        var change: DiffFile.Change
        var path: Data
    }

    struct NumstatEntry: Equatable {
        var path: Data
        var added: Int
        var removed: Int
        var isBinary: Bool
    }

    static func parseRaw(_ data: Data) -> [RawEntry] {
        guard !data.isEmpty else { return [] }
        var fields = data.split(separator: 0, omittingEmptySubsequences: false)
        if fields.last?.isEmpty == true { fields.removeLast() }
        var entries: [RawEntry] = []
        var i = 0
        while i + 1 < fields.count {
            let meta = String(decoding: fields[i], as: UTF8.self)
            let path = Data(fields[i + 1])
            i += 2
            guard meta.hasPrefix(":") else { continue }
            let parts = meta.dropFirst().split(separator: " ")
            guard parts.count >= 5 else { continue }
            let change: DiffFile.Change = switch parts[4].first {
            case "A": .added
            case "D": .deleted
            case "T": .typeChanged
            case "R": .renamed
            case "C": .copied
            default: .modified
            }
            entries.append(RawEntry(
                oldMode: String(parts[0]), newMode: String(parts[1]),
                oldOid: String(parts[2]), newOid: String(parts[3]),
                change: change, path: path
            ))
        }
        return entries
    }

    static func parseNumstat(_ data: Data) -> [NumstatEntry] {
        guard !data.isEmpty else { return [] }
        var records = data.split(separator: 0, omittingEmptySubsequences: false)
        if records.last?.isEmpty == true { records.removeLast() }
        let tab = UInt8(ascii: "\t")
        var entries: [NumstatEntry] = []
        for record in records {
            guard let firstTab = record.firstIndex(of: tab) else { continue }
            let afterFirst = record.index(after: firstTab)
            guard afterFirst < record.endIndex, let secondTab = record[afterFirst...].firstIndex(of: tab) else { continue }
            let addedText = String(decoding: record[..<firstTab], as: UTF8.self)
            let removedText = String(decoding: record[afterFirst..<secondTab], as: UTF8.self)
            let path = Data(record[record.index(after: secondTab)...])
            if addedText == "-" || removedText == "-" {
                entries.append(NumstatEntry(path: path, added: 0, removed: 0, isBinary: true))
            } else {
                entries.append(NumstatEntry(
                    path: path, added: Int(addedText) ?? 0, removed: Int(removedText) ?? 0, isBinary: false
                ))
            }
        }
        return entries
    }

    /// Splits a multi-file unified diff output into per-file sections starting at each `diff --git ` header line.
    static func splitDiffSections(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        let marker = Array("diff --git ".utf8), nl = UInt8(ascii: "\n")
        let bytes = Array(data)
        var starts: [Int] = []
        var offset = 0
        while offset < bytes.count {
            if offset + marker.count <= bytes.count, bytes[offset..<(offset + marker.count)].elementsEqual(marker) {
                starts.append(offset)
            }
            guard let nextNL = bytes[offset...].firstIndex(of: nl) else { break }
            offset = nextNL + 1
        }
        guard !starts.isEmpty else { return [] }
        return starts.indices.map { idx in
            let start = starts[idx]
            let end = idx + 1 < starts.count ? starts[idx + 1] : bytes.count
            return Data(bytes[start..<end])
        }
    }

    /// Parses unified diff hunks for a single file, enforcing line, byte, and line-length caps and stripping unsafe characters.
    static func parseFileHunks(
        _ data: Data, maxLines: Int, maxBytes: Int, maxLineLength: Int
    ) -> (hunks: [DiffHunk], isTruncated: Bool) {
        let nl = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r")
        var hunks: [DiffHunk] = []
        var currentHeader: String?
        var currentLines: [DiffLine] = []
        var totalLines = 0
        var totalBytes = 0
        var isTruncated = false

        func flush() {
            guard let header = currentHeader else { return }
            hunks.append(DiffHunk(header: header, lines: currentLines))
            currentHeader = nil
            currentLines = []
        }

        let rawLines = data.split(separator: nl, omittingEmptySubsequences: false)
        for raw in rawLines {
            let trimmed = raw.last == cr ? raw.dropLast() : raw
            let lineText = String(decoding: trimmed, as: UTF8.self)
            if lineText.hasPrefix("@@ ") {
                flush()
                let clean = sanitizeLine(lineText, maxLength: maxLineLength)
                if clean.wasCut { isTruncated = true }
                currentHeader = clean.text
                continue
            }
            guard currentHeader != nil else { continue }
            guard let first = lineText.first else { continue }
            let kind: DiffLine.Kind
            switch first {
            case "+": kind = .added
            case "-": kind = .removed
            case " ": kind = .context
            case "\\": kind = .note
            default: continue
            }
            if totalLines >= maxLines || totalBytes + trimmed.count > maxBytes {
                isTruncated = true
                break
            }
            let clean = sanitizeLine(lineText, maxLength: maxLineLength)
            if clean.wasCut { isTruncated = true }
            currentLines.append(DiffLine(kind: kind, text: clean.text))
            totalLines += 1
            totalBytes += trimmed.count
        }
        flush()
        return (hunks, isTruncated)
    }

    /// Expands tabs to 4 spaces (preserving code indentation), strips control and BiDi/format scalars, and caps line length.
    static func sanitizeLine(_ text: String, maxLength: Int) -> (text: String, wasCut: Bool) {
        let expanded = text.replacing("\t", with: "    ")
        let clean = CleanName.withoutControls(expanded)
        if clean.count > maxLength {
            return (String(clean.prefix(maxLength)) + "…", true)
        }
        return (clean, false)
    }

    static func sanitizePath(_ raw: Data, limit: Int) -> String {
        let decoded = String(decoding: raw, as: UTF8.self)
        let clean = CleanName.withoutControls(decoded)
        return clean.count > limit ? String(clean.prefix(limit)) : clean
    }

    private static func fileKind(oldMode: String, newMode: String, isBinary: Bool) -> DiffFile.Kind {
        if newMode == "120000" || (newMode == "000000" && oldMode == "120000") { return .symlink }
        if newMode == "160000" || (newMode == "000000" && oldMode == "160000") { return .submodule }
        return isBinary ? .binary : .text
    }

    private static func isUsableBranchName(_ name: String) -> Bool {
        !name.isEmpty && !name.utf8.contains(0) && name.utf8.first != UInt8(ascii: "-")
    }

    private static func keeping(_ branch: String) -> [(name: String, value: String)] {
        guard !branch.utf8.allSatisfy({ $0 < 0x80 }) else { return [] }
        let isComposed = branch.utf8.elementsEqual(branch.precomposedStringWithCanonicalMapping.utf8)
        return [("core.precomposeUnicode", isComposed ? "true" : "false")]
    }

    // MARK: Git helpers

    private func ask(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        settings: [(name: String, value: String)] = []
    ) throws(WorktreeCompareProblem) -> GitCommand.Answer {
        do throws(GitCommand.Failure) {
            return try git.run(
                arguments, in: folder, until: deadline, limit: limit,
                GitCommand.Options(settings: settings, stop: stop)
            )
        } catch {
            throw Self.failureProblem(error)
        }
    }

    private func demand(
        _ arguments: [String], in folder: String, until deadline: GitCommand.Deadline, limit: Int = 64 << 10,
        settings: [(name: String, value: String)] = []
    ) throws(WorktreeCompareProblem) -> GitCommand.Answer {
        let answer = try ask(arguments, in: folder, until: deadline, limit: limit, settings: settings)
        guard answer.code == 0 else { throw Self.complaintProblem(answer.complaint) }
        return answer
    }

    private static func complaintProblem(_ complaint: GitCommand.Complaint?) -> WorktreeCompareProblem {
        switch complaint {
        case .denied: .noAccess
        case .noSpace, .busy, nil: .failed
        }
    }

    private static func failureProblem(_ failure: GitCommand.Failure) -> WorktreeCompareProblem {
        switch failure {
        case .late: .timedOut
        case .stopped, .notStarted, .tooMuch, .killed: .failed
        }
    }
}

/// Runs read-only worktree comparisons and lightweight summaries off the terminal queue.
final class WorktreeComparer: Sendable {
    private let end = GitCommand.Stop()
    private let onCompare: @Sendable (WorktreeCompareRequest) async -> WorktreeCompareReport
    private let onSummary: @Sendable (WorktreeCompareRequest) async -> WorktreeDiffSummaryReport

    init(git: GitCommand?, limits: WorktreeComparison.Limits = WorktreeComparison.Limits()) {
        let stop = end
        let queue = DispatchQueue(label: "nexo.compare", attributes: .concurrent)
        onCompare = { request in
            guard let git else { return .problem(.failed) }
            return await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: WorktreeComparison(git: git, limits: limits, stop: stop).compare(request))
                }
            }
        }
        onSummary = { request in
            guard let git else { return .unavailable }
            return await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: WorktreeComparison(git: git, limits: limits, stop: stop).summary(request))
                }
            }
        }
    }

    init(
        compare: @escaping @Sendable (WorktreeCompareRequest) async -> WorktreeCompareReport,
        summary: @escaping @Sendable (WorktreeCompareRequest) async -> WorktreeDiffSummaryReport = { _ in .unavailable }
    ) {
        onCompare = compare
        onSummary = summary
    }

    func stop() { end.ask() }

    func compare(_ request: WorktreeCompareRequest) async -> WorktreeCompareReport {
        await onCompare(request)
    }

    func summary(_ request: WorktreeCompareRequest) async -> WorktreeDiffSummaryReport {
        await onSummary(request)
    }
}
