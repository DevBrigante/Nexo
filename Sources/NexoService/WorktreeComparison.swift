import Foundation
import NexoProtocol
import Synchronization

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
        var maxTotalLines = 20_000
        var maxEncodedBytes = 6 << 20
        var maxLineLength = 4096
        var maxPathLength = 512
        var metadataLimit = 8 << 20
        var summaryLimit = 4 << 20
        var statusLimit = 1 << 20
        var maxCompareQueue = 4
        var maxSummaryQueue = 4
    }

    let git: GitCommand
    var limits = Limits()
    let stop: GitCommand.Stop

    /// Full comparison for the compare modal. Retries once if a branch commit changed mid-read.
    func compare(_ request: WorktreeCompareRequest, until deadline: GitCommand.Deadline) -> WorktreeCompareReport {
        do throws(WorktreeCompareProblem) {
            var first: Identity?
            for attempt in 0..<2 {
                let (context, report) = try compareOnce(request, sameAs: first, until: deadline)
                first = context.identity
                if try matchesSnapshot(context, request: request, until: deadline) {
                    return report
                }
                if attempt == 1 { return .problem(.failed) }
            }
            return .problem(.failed)
        } catch {
            return .problem(error)
        }
    }

    private func compareOnce(
        _ request: WorktreeCompareRequest, sameAs first: Identity?, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> (Context, WorktreeCompareReport) {
        let context = try prepare(request, sameAs: first, until: deadline)
        let sourceStatus = try checkSourceStatus(context, until: deadline)
        let header = WorktreeDiffHeader(
            sourceBranch: request.sourceBranch, targetBranch: request.targetBranch,
            sourceCommit: context.sourceCommit, targetCommit: context.targetCommit,
            mergeBase: context.mergeBase, sourceStatus: sourceStatus
        )
        if context.mergeBase == context.sourceCommit { return (context, .identical(header)) }

        let rawAnswer = try demand(
            context.prefix + [
                "diff-tree", "-r", "-z", "-O/dev/null", "--raw", "--no-renames", "--no-ext-diff", "--no-textconv",
                "--no-color", "--no-abbrev", "--ignore-submodules=none", context.mergeBase, context.sourceCommit, "--",
            ],
            in: context.sourcePath, until: deadline, limit: limits.metadataLimit, settings: context.off
        )
        let numstatAnswer = try demand(
            context.prefix + [
                "diff", "--numstat", "-z", "-O/dev/null", "--no-renames", "--no-ext-diff", "--no-textconv",
                "--no-color", "--submodule=short", "--ignore-submodules=none",
                context.mergeBase, context.sourceCommit, "--",
            ],
            in: context.sourcePath, until: deadline, limit: limits.metadataLimit, settings: context.off
        )

        let rawEntries = Self.parseRaw(rawAnswer.data)
        let numstatEntries = Self.parseNumstat(numstatAnswer.data)
        guard !rawEntries.isEmpty else { return (context, .identical(header)) }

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

        var diff = WorktreeDiff(
            header: header, addedLines: totalAdded, removedLines: totalRemoved,
            totalFiles: totalFiles, files: files, isTruncated: isTruncated
        )
        Self.trimToEncodedLimit(&diff, limit: limits.maxEncodedBytes)
        return (context, .diff(diff))
    }

    /// Lightweight diff summary for the worktree panel row and canvas area label.
    /// When `sourceBranch == targetBranch`, checks only whether the single worktree is clean within the summary deadline.
    func summary(_ request: WorktreeCompareRequest, until deadline: GitCommand.Deadline) -> WorktreeDiffSummaryReport {
        do throws(WorktreeCompareProblem) {
            var first: Identity?
            if request.sourceBranch == request.targetBranch {
                for attempt in 0..<2 {
                    let (context, isClean) = try singleCleanStatusOnce(request, sameAs: first, until: deadline)
                    first = context.identity
                    if try matchesSnapshot(context, request: request, until: deadline) {
                        return isClean ? .summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0)) : .unavailable
                    }
                    if attempt == 1 { return .unavailable }
                }
                return .unavailable
            }
            for attempt in 0..<2 {
                let (context, report) = try summaryOnce(request, sameAs: first, until: deadline)
                first = context.identity
                if try matchesSnapshot(context, request: request, until: deadline) {
                    return report
                }
                if attempt == 1 { return .unavailable }
            }
            return .unavailable
        } catch {
            return .unavailable
        }
    }

    private func singleCleanStatusOnce(
        _ request: WorktreeCompareRequest, sameAs first: Identity?, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> (Context, Bool) {
        let context = try prepareSingle(request, sameAs: first, until: deadline)
        let status = try checkSourceStatus(context, until: deadline)
        return (context, status == .clean)
    }

    private func summaryOnce(
        _ request: WorktreeCompareRequest, sameAs first: Identity?, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> (Context, WorktreeDiffSummaryReport) {
        let context = try prepare(request, sameAs: first, until: deadline)
        if context.mergeBase == context.sourceCommit {
            return (context, .summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0)))
        }
        let answer = try demand(
            context.prefix + [
                "diff", "--numstat", "-z", "-O/dev/null", "--no-renames", "--no-ext-diff", "--no-textconv",
                "--no-color", "--submodule=short", "--ignore-submodules=none",
                context.mergeBase, context.sourceCommit, "--",
            ],
            in: context.sourcePath, until: deadline, limit: limits.summaryLimit, settings: context.off
        )
        let entries = Self.parseNumstat(answer.data)
        let added = entries.reduce(0) { $0 + $1.added }
        let removed = entries.reduce(0) { $0 + $1.removed }
        return (context, .summary(WorktreeDiffSummary(files: entries.count, addedLines: added, removedLines: removed)))
    }

    // MARK: Preparation

    /// Which worktree is read, whatever its branch points to.
    private struct Identity: Equatable {
        let sourcePath: String
        let commonRecord: String
        let owner: WorktreeRecords.Owner
        let sourceRecord: String
        var hasWorktree: Bool { owner != .other }
    }

    private struct Context {
        let identity: Identity
        let sourceCommit: String
        let targetCommit: String
        let mergeBase: String
        let off: [(name: String, value: String)]

        var sourcePath: String { identity.sourcePath }
        var prefix: [String] { ["--git-dir", identity.sourceRecord] }
    }

    /// The second try has to read the worktree of the first one, and not another that took its place.
    private func identify(
        _ request: WorktreeCompareRequest, sameAs first: Identity?
    ) throws(WorktreeCompareProblem) -> Identity {
        guard let first else { return try identify(request) }
        guard let identity = try? identify(request), identity == first else { throw .failed }
        return identity
    }

    private func identify(_ request: WorktreeCompareRequest) throws(WorktreeCompareProblem) -> Identity {
        guard let repository = WorktreeCreation.Repository(project: request.project) else { throw .notRepository }
        if request.sourceIsUnattached {
            return Identity(
                sourcePath: repository.top, commonRecord: repository.records.common, owner: .other,
                sourceRecord: repository.records.common
            )
        }
        guard GitCommand.isPath(request.sourcePath), let sourcePath = GitCommand.resolved(request.sourcePath) else {
            throw .sourceMissing
        }
        let owner = repository.records.owner(of: sourcePath)
        switch owner {
        case .main, .linked: break
        case .other: throw .sourceMissing
        case .unreadable(let reason): throw reason == EACCES || reason == EPERM ? .noAccess : .sourceMissing
        }
        guard let sourceRecord = WorktreeRecords.record(of: sourcePath) else { throw .sourceMissing }
        return Identity(
            sourcePath: sourcePath, commonRecord: repository.records.common, owner: owner, sourceRecord: sourceRecord
        )
    }

    /// A file that tells the history in the place of the commits may tell another one.
    private static let history = [(name: "core.commitGraph", value: "false")]

    private func prepare(
        _ request: WorktreeCompareRequest, sameAs first: Identity?, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> Context {
        let identity = try identify(request, sameAs: first)
        let sourcePath = identity.sourcePath
        guard Self.isUsableBranchName(request.sourceBranch), Self.isUsableBranchName(request.targetBranch) else {
            throw .branchMissing
        }
        guard request.sourceBranch != request.targetBranch else { throw .sameBranch }

        let prefix = ["--git-dir", identity.sourceRecord]
        let rawConfig = try demand(
            prefix + GitPrograms.question, in: sourcePath, until: deadline, limit: GitPrograms.limit
        )
        guard let programs = GitPrograms(rawConfig.data) else { throw .failed }
        guard !programs.isConditional else { throw .conditionalSettings }
        guard !programs.isPartialClone else { throw .partialClone }
        try confirmOff(programs, prefix: prefix, in: sourcePath, until: deadline)
        let off = programs.off + Self.history

        if identity.hasWorktree {
            let head = try ask(
                prefix + ["symbolic-ref", "--quiet", "HEAD"], in: sourcePath, until: deadline, settings: off
            )
            if head.code == 1 { throw .detachedHead }
            guard head.code == 0 else { throw Self.complaintProblem(head.complaint) }
            guard head.data.elementsEqual(Data("refs/heads/\(request.sourceBranch)\n".utf8)) else { throw .branchMissing }
        } else {
            try confirmUnattached(request.sourceBranch, identity, until: deadline)
        }

        let sourceCommit = try resolveBranch(
            request.sourceBranch, prefix: prefix, in: sourcePath, off: off, until: deadline
        )
        let targetCommit = try resolveBranch(
            request.targetBranch, prefix: prefix, in: sourcePath, off: off, until: deadline
        )

        let baseAnswer = try ask(
            prefix + ["merge-base", "--", targetCommit, sourceCommit],
            in: sourcePath, until: deadline, settings: off
        )
        if baseAnswer.code == 1 { throw .unrelatedHistories }
        guard baseAnswer.code == 0 else { throw Self.complaintProblem(baseAnswer.complaint) }
        let mergeBase = baseAnswer.text.trimmingCharacters(in: .newlines)
        guard GitCommand.isCommit(mergeBase) else { throw .failed }

        return Context(
            identity: identity, sourceCommit: sourceCommit, targetCommit: targetCommit, mergeBase: mergeBase, off: off
        )
    }

    private func confirmUnattached(
        _ branch: String, _ identity: Identity, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) {
        let list = try demand(
            ["worktree", "list", "--porcelain", "-z"], in: identity.sourcePath, until: deadline, limit: limits.metadataLimit
        )
        guard list.data.suffix(2).elementsEqual([0, 0]), !GitCommand.hasWorktree(of: branch, in: list.data),
              !GitWorktreeActivity.reserves(branch, in: identity.commonRecord) else { throw .sourceMissing }
    }

    /// Preparation for the single-worktree clean check (`sourceBranch == targetBranch`).
    private func prepareSingle(
        _ request: WorktreeCompareRequest, sameAs first: Identity?, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> Context {
        let identity = try identify(request, sameAs: first)
        let sourcePath = identity.sourcePath
        guard identity.hasWorktree, Self.isUsableBranchName(request.sourceBranch) else { throw .branchMissing }

        let prefix = ["--git-dir", identity.sourceRecord]
        let rawConfig = try demand(
            prefix + GitPrograms.question, in: sourcePath, until: deadline, limit: GitPrograms.limit
        )
        guard let programs = GitPrograms(rawConfig.data) else { throw .failed }
        guard !programs.isConditional else { throw .conditionalSettings }
        guard !programs.isPartialClone else { throw .partialClone }
        try confirmOff(programs, prefix: prefix, in: sourcePath, until: deadline)
        let off = programs.off + Self.history

        let head = try ask(
            prefix + ["symbolic-ref", "--quiet", "HEAD"], in: sourcePath, until: deadline, settings: off
        )
        if head.code == 1 { throw .detachedHead }
        guard head.code == 0 else { throw Self.complaintProblem(head.complaint) }
        guard head.data.elementsEqual(Data("refs/heads/\(request.sourceBranch)\n".utf8)) else { throw .branchMissing }

        let commit = try resolveBranch(
            request.sourceBranch, prefix: prefix, in: sourcePath, off: off, until: deadline
        )
        return Context(
            identity: identity, sourceCommit: commit, targetCommit: commit, mergeBase: commit, off: off
        )
    }

    /// Only a moved commit can be retried. Never switch to a replacement worktree during the same request.
    private func matchesSnapshot(
        _ context: Context, request: WorktreeCompareRequest, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> Bool {
        _ = try identify(request, sameAs: context.identity)
        if context.identity.hasWorktree {
            let head = try ask(
                context.prefix + ["symbolic-ref", "--quiet", "HEAD"],
                in: context.sourcePath, until: deadline, settings: context.off
            )
            guard head.code == 0, head.data.elementsEqual(Data("refs/heads/\(request.sourceBranch)\n".utf8)) else {
                throw .failed
            }
        } else {
            try confirmUnattached(request.sourceBranch, context.identity, until: deadline)
        }
        let source = try resolveBranch(
            request.sourceBranch, prefix: context.prefix, in: context.sourcePath, off: context.off, until: deadline
        )
        if request.sourceBranch == request.targetBranch { return source == context.sourceCommit }
        let target = try resolveBranch(
            request.targetBranch, prefix: context.prefix, in: context.sourcePath, off: context.off, until: deadline
        )
        return source == context.sourceCommit && target == context.targetCommit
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

    /// Validates `name` as a strict branch name (rejecting revision syntax such as `example~1`) and resolves `refs/heads/<name>`
    /// by exact byte equality via `for-each-ref`.
    private func resolveBranch(
        _ name: String, prefix: [String], in folder: String, off: [(name: String, value: String)],
        until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> String {
        let settings = off + Self.keeping(name)
        let formatCheck = try ask(
            prefix + ["check-ref-format", "--branch", name], in: folder, until: deadline, settings: settings
        )
        guard formatCheck.code == 0, formatCheck.data.elementsEqual(Data("\(name)\n".utf8)) else {
            if let complaint = formatCheck.complaint { throw Self.complaintProblem(complaint) }
            throw .branchMissing
        }
        let fullRef = "refs/heads/\(name)"
        let answer = try ask(
            prefix + [
                "for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)%00%(objecttype)%00", fullRef,
            ],
            in: folder, until: deadline, limit: limits.metadataLimit, settings: settings
        )
        guard answer.code == 0 else {
            if let complaint = answer.complaint { throw Self.complaintProblem(complaint) }
            throw .branchMissing
        }
        guard let commit = Self.parseExactBranchCommit(answer.data, expectedRef: Data(fullRef.utf8)) else {
            throw .branchMissing
        }
        return commit
    }

    static func parseExactBranchCommit(_ data: Data, expectedRef: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let fields = data.split(separator: 0, omittingEmptySubsequences: false)
        guard fields.count % 4 == 1 else { return nil }
        let commitType = Data("commit".utf8)
        for i in stride(from: 0, to: fields.count - 1, by: 4) {
            let ref = fields[i].first == UInt8(ascii: "\n") ? fields[i].dropFirst() : fields[i]
            guard ref.elementsEqual(expectedRef) else { continue }
            guard fields[i + 2].isEmpty, fields[i + 3].elementsEqual(commitType) else { return nil }
            let commit = String(decoding: fields[i + 1], as: UTF8.self)
            return GitCommand.isCommit(commit) ? commit : nil
        }
        return nil
    }

    /// Checks for uncommitted changes or untracked files in `sourcePath` without running filters or fsmonitor.
    /// Never turns a failed status check into `.clean`.
    private func checkSourceStatus(
        _ context: Context, until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) -> WorktreeDiffHeader.SourceStatus {
        guard context.identity.hasWorktree else { return .clean }
        do throws(GitCommand.Failure) {
            let answer = try git.run(
                context.prefix + [
                    "--work-tree", context.sourcePath, "status", "--porcelain=v1", "-z", "--no-renames",
                    "--untracked-files=all", "--ignore-submodules=dirty",
                ],
                in: context.sourcePath, until: deadline, limit: limits.statusLimit,
                GitCommand.Options(settings: context.off, stop: stop)
            )
            guard answer.code == 0 else { return .unknown }
            return GitCommand.changes(inStatus: answer.data).isEmpty ? .clean : .dirty
        } catch {
            switch error {
            case .tooMuch:
                // More than 1 MiB of status output means there are certainly uncommitted/untracked changes.
                return .dirty
            case .late:
                throw .timedOut
            case .stopped:
                throw .failed
            case .notStarted, .killed:
                return .unknown
            }
        }
    }

    // MARK: Diff reading

    private func populateHunks(
        _ files: inout [DiffFile], rawEntries: [RawEntry], context: Context, isTruncated: inout Bool,
        until deadline: GitCommand.Deadline
    ) throws(WorktreeCompareProblem) {
        var remainingLines = limits.maxTotalLines
        var remainingIndices: [Int] = []

        // Fast path: one commit-to-commit diff command when the file list was not truncated.
        // Sections are matched strictly by parsed header path, never by position.
        var usedBulk = false
        if !isTruncated {
            do throws(GitCommand.Failure) {
                let answer = try git.run(
                    context.prefix + [
                        "diff", "-U3", "-O/dev/null", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color",
                        "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short", "--ignore-submodules=none",
                        context.mergeBase, context.sourceCommit, "--",
                    ],
                    in: context.sourcePath, until: deadline, limit: limits.maxDiffBytes,
                    GitCommand.Options(settings: context.off, stop: stop)
                )
                guard answer.code == 0 else { throw .killed }
                usedBulk = true
                var sectionsByPath: [Data: [Data]] = [:]
                for section in Self.splitDiffSections(answer.data) {
                    guard let path = Self.parseDiffHeaderPath(section) else { continue }
                    sectionsByPath[path, default: []].append(section)
                }
                for i in files.indices where files[i].kind != .binary {
                    guard let matched = sectionsByPath[rawEntries[i].path] else {
                        remainingIndices.append(i)
                        continue
                    }
                    guard remainingLines > 0 else {
                        files[i].isTruncated = true
                        isTruncated = true
                        continue
                    }
                    let parsed = Self.parseSectionHunks(
                        matched, maxLines: min(limits.maxFileLines, remainingLines),
                        maxBytes: limits.maxFileBytes, maxLineLength: limits.maxLineLength
                    )
                    files[i].hunks = parsed.hunks
                    files[i].isTruncated = parsed.isTruncated
                    remainingLines = max(0, remainingLines - parsed.lineCount)
                    if parsed.isTruncated { isTruncated = true }
                }
            } catch .tooMuch {
                // Fall back to reading files individually within the byte budget.
            } catch {
                throw Self.failureProblem(error)
            }
        }

        if !usedBulk {
            remainingIndices = files.indices.filter { files[$0].kind != .binary }
        }
        guard !remainingIndices.isEmpty else { return }

        // Per-file fallback: reads within the total diff and line budgets, using literal pathspecs and header verification.
        var remaining = limits.maxDiffBytes
        for i in remainingIndices {
            guard remaining > 0, remainingLines > 0 else {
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
                        "--literal-pathspecs", "diff", "-U3", "-O/dev/null", "--no-renames", "--no-ext-diff",
                        "--no-textconv", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short",
                        "--ignore-submodules=none", context.mergeBase, context.sourceCommit, "--", pathString,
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
                let matched = Self.splitDiffSections(answer.data).filter {
                    Self.parseDiffHeaderPath($0) == rawEntries[i].path
                }
                guard !matched.isEmpty else {
                    files[i].isTruncated = true
                    isTruncated = true
                    continue
                }
                let parsed = Self.parseSectionHunks(
                    matched, maxLines: min(limits.maxFileLines, remainingLines),
                    maxBytes: limits.maxFileBytes, maxLineLength: limits.maxLineLength
                )
                files[i].hunks = parsed.hunks
                files[i].isTruncated = parsed.isTruncated
                remainingLines = max(0, remainingLines - parsed.lineCount)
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

    /// Drops whole files from the end when the JSON-encoded response frame exceeds `limit`, preserving real totals.
    static func trimToEncodedLimit(_ diff: inout WorktreeDiff, limit: Int) {
        func encodedSize(_ candidate: WorktreeDiff) -> Int? {
            try? Message.encode(Result<WorktreeCompareReport, NexoError>.success(.diff(candidate)), n: 999_999_999).body.count
        }
        guard let initial = encodedSize(diff), initial > limit else { return }
        diff.isTruncated = true
        var low = 0, high = diff.files.count
        let allFiles = diff.files
        while low < high {
            let mid = (low + high + 1) / 2
            var probe = diff
            probe.files = Array(allFiles.prefix(mid))
            if let size = encodedSize(probe), size <= limit {
                low = mid
            } else {
                high = mid - 1
            }
        }
        diff.files = Array(allFiles.prefix(low))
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

    /// Parses the raw path from a `diff --git a/<path> b/<path>` section header (with `--no-renames` and `a/`/`b/` prefixes),
    /// decoding Git C-style quoting and rejecting mismatched or malformed headers.
    static func parseDiffHeaderPath(_ section: Data) -> Data? {
        let nl = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r")
        let lineEnd = section.firstIndex(of: nl) ?? section.endIndex
        var line = section[..<lineEnd]
        if line.last == cr { line = line.dropLast() }
        let headerPrefix = Array("diff --git ".utf8)
        guard line.count > headerPrefix.count, line.starts(with: headerPrefix) else { return nil }
        let rest = line.dropFirst(headerPrefix.count)
        let aPrefix: [UInt8] = [UInt8(ascii: "a"), UInt8(ascii: "/")]
        let bPrefix: [UInt8] = [UInt8(ascii: "b"), UInt8(ascii: "/")]

        let lhs: Data, rhs: Data
        if rest.first == UInt8(ascii: "\"") {
            guard let first = parseGitQuotedToken(rest),
                  first.remainder.first == UInt8(ascii: " "),
                  let second = parseGitQuotedToken(first.remainder.dropFirst()),
                  second.remainder.isEmpty else { return nil }
            lhs = first.bytes
            rhs = second.bytes
        } else {
            // Unquoted with identical paths: `a/<P> b/<P>` has exact length `2 * len(P) + 5`.
            let count = rest.count
            guard count > 5, (count - 5).isMultiple(of: 2) else { return nil }
            let pathLen = (count - 5) / 2
            let start = rest.startIndex
            let midSpace = rest.index(start, offsetBy: 2 + pathLen)
            let rhsStart = rest.index(after: midSpace)
            guard rest[midSpace] == UInt8(ascii: " ") else { return nil }
            lhs = Data(rest[start..<midSpace])
            rhs = Data(rest[rhsStart..<rest.endIndex])
        }

        guard lhs.starts(with: aPrefix), rhs.starts(with: bPrefix) else { return nil }
        let leftPath = Data(lhs.dropFirst(2)), rightPath = Data(rhs.dropFirst(2))
        guard !leftPath.isEmpty, leftPath == rightPath else { return nil }
        return leftPath
    }

    private static func parseGitQuotedToken(_ slice: Data.SubSequence) -> (bytes: Data, remainder: Data.SubSequence)? {
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
        guard slice.first == quote else { return nil }
        var out = Data()
        var i = slice.index(after: slice.startIndex)
        while i < slice.endIndex {
            let b = slice[i]
            if b == quote {
                return (out, slice[slice.index(after: i)...])
            }
            if b == backslash {
                let next = slice.index(after: i)
                guard next < slice.endIndex else { return nil }
                let esc = slice[next]
                switch esc {
                case UInt8(ascii: "a"): out.append(0x07); i = slice.index(after: next)
                case UInt8(ascii: "b"): out.append(0x08); i = slice.index(after: next)
                case UInt8(ascii: "f"): out.append(0x0C); i = slice.index(after: next)
                case UInt8(ascii: "n"): out.append(0x0A); i = slice.index(after: next)
                case UInt8(ascii: "r"): out.append(0x0D); i = slice.index(after: next)
                case UInt8(ascii: "t"): out.append(0x09); i = slice.index(after: next)
                case UInt8(ascii: "v"): out.append(0x0B); i = slice.index(after: next)
                case backslash: out.append(backslash); i = slice.index(after: next)
                case quote: out.append(quote); i = slice.index(after: next)
                case UInt8(ascii: "0")...UInt8(ascii: "7"):
                    let d2 = slice.index(after: next)
                    guard d2 < slice.endIndex else { return nil }
                    let d3 = slice.index(after: d2)
                    guard d3 < slice.endIndex else { return nil }
                    let o1 = slice[next], o2 = slice[d2], o3 = slice[d3]
                    let range = UInt8(ascii: "0")...UInt8(ascii: "7")
                    guard range.contains(o1), range.contains(o2), range.contains(o3) else { return nil }
                    let val = Int(o1 - UInt8(ascii: "0")) * 64 + Int(o2 - UInt8(ascii: "0")) * 8 + Int(o3 - UInt8(ascii: "0"))
                    guard val <= 255 else { return nil }
                    out.append(UInt8(val))
                    i = slice.index(after: d3)
                default:
                    return nil
                }
            } else {
                out.append(b)
                i = slice.index(after: i)
            }
        }
        return nil
    }

    /// Parses unified diff hunks across one or more sections belonging to the same file.
    static func parseSectionHunks(
        _ sections: [Data], maxLines: Int, maxBytes: Int, maxLineLength: Int
    ) -> (hunks: [DiffHunk], lineCount: Int, isTruncated: Bool) {
        var combined = Data()
        for section in sections {
            if !combined.isEmpty, combined.last != UInt8(ascii: "\n") {
                combined.append(UInt8(ascii: "\n"))
            }
            combined.append(section)
        }
        let parsed = parseFileHunks(combined, maxLines: maxLines, maxBytes: maxBytes, maxLineLength: maxLineLength)
        let lineCount = parsed.hunks.reduce(0) { $0 + $1.lines.count }
        return (parsed.hunks, lineCount, parsed.isTruncated)
    }

    /// Parses unified diff hunks for a single file, enforcing line, byte, and line-length caps and stripping unsafe characters.
    static func parseFileHunks(
        _ data: Data, maxLines: Int, maxBytes: Int, maxLineLength: Int
    ) -> (hunks: [DiffHunk], isTruncated: Bool) {
        let nl = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r")
        let diffHeader = Array("diff --git ".utf8), hunkHeader = Array("@@ ".utf8)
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
            if trimmed.starts(with: diffHeader) {
                flush()
                continue
            }
            if trimmed.starts(with: hunkHeader) {
                flush()
                let clean = sanitizeLine(String(decoding: trimmed, as: UTF8.self), maxLength: maxLineLength)
                if clean.wasCut { isTruncated = true }
                currentHeader = clean.text
                continue
            }
            guard currentHeader != nil, let firstByte = trimmed.first else { continue }
            let kind: DiffLine.Kind
            switch firstByte {
            case UInt8(ascii: "+"): kind = .added
            case UInt8(ascii: "-"): kind = .removed
            case UInt8(ascii: " "): kind = .context
            case UInt8(ascii: "\\"): kind = .note
            default: continue
            }
            if totalLines >= maxLines || totalBytes + trimmed.count > maxBytes {
                isTruncated = true
                break
            }
            let clean = sanitizeLine(String(decoding: trimmed, as: UTF8.self), maxLength: maxLineLength)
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
        !name.isEmpty && !name.utf8.contains(0) && name.utf8.first != UInt8(ascii: "-") && !["HEAD", "@"].contains(name)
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
/// Enforces at most one active full comparison and one active summary across the service, with short queues
/// and per-connection replacement and disconnect cancellation.
final class WorktreeComparer: Sendable {
    final class Lane<Output: Sendable>: Sendable {
        private struct Job: Sendable {
            let connection: ObjectIdentifier?
            let stop: GitCommand.Stop
            let project: String
            let deadline: GitCommand.Deadline
            let work: @Sendable (GitCommand.Stop, GitCommand.Deadline) -> Output
            let finish: @Sendable (Output) -> Void
        }

        private struct State {
            var isStopped = false
            var running: Job?
            var queued: [Job] = []
        }

        private let queue: DispatchQueue
        private let maxQueued: Int
        private let timeout: Duration
        private let timedOutValue: Output
        private let cancelledValue: Output
        // A timed-out disk call still owns its thread until the disk answers.
        private let readers = Mutex<[String: Int]>([:])
        private let maxReadersPerProject = 2
        private let maxReaders = 8
        /// How long a cancelled read has to end by itself before the lane goes on without it.
        private let cancelGrace = 0.5
        private let state = Mutex(State())

        init(label: String, maxQueued: Int, timeout: Duration, timedOutValue: Output, cancelledValue: Output) {
            self.timeout = timeout
            self.timedOutValue = timedOutValue
            queue = DispatchQueue(label: label)
            self.maxQueued = max(0, maxQueued)
            self.cancelledValue = cancelledValue
        }

        var isWorking: Bool { state.withLock { $0.running != nil } }
        var queuedCount: Int { state.withLock { $0.queued.count } }

        private enum SubmitAction {
            case runNow(Job, cancelled: [Job])
            case queued(cancelled: [Job])
            case reject(cancelled: [Job])
        }

        func submit(
            connection: ObjectIdentifier?, project: String,
            work: @escaping @Sendable (GitCommand.Stop, GitCommand.Deadline) -> Output,
            finish: @escaping @Sendable (Output) -> Void
        ) {
            let job = Job(
                connection: connection, stop: GitCommand.Stop(), project: project,
                deadline: GitCommand.Deadline(awakeFor: timeout), work: work, finish: finish
            )
            let action: SubmitAction = state.withLock { state in
                if state.isStopped { return .reject(cancelled: []) }
                var cancelled: [Job] = []
                var replacedRunning = false
                if let connection {
                    if state.running?.connection == connection {
                        cancelRunning(in: state)
                        replacedRunning = true
                    }
                    var kept: [Job] = []
                    for pending in state.queued {
                        if pending.connection == connection {
                            pending.stop.ask()
                            cancelled.append(pending)
                        } else {
                            kept.append(pending)
                        }
                    }
                    state.queued = kept
                }
                if state.running == nil {
                    state.running = job
                    return .runNow(job, cancelled: cancelled)
                }
                guard state.queued.count < maxQueued || replacedRunning else {
                    return .reject(cancelled: cancelled)
                }
                state.queued.append(job)
                return .queued(cancelled: cancelled)
            }
            switch action {
            case .runNow(let first, let cancelled):
                for dropped in cancelled { dropped.finish(cancelledValue) }
                queue.async { [self] in start(first) }
            case .queued(let cancelled):
                for dropped in cancelled { dropped.finish(cancelledValue) }
            case .reject(let cancelled):
                for dropped in cancelled { dropped.finish(cancelledValue) }
                finish(cancelledValue)
            }
        }

        func cancel(connection: ObjectIdentifier) {
            let cancelled: [Job] = state.withLock { state in
                if state.running?.connection == connection { cancelRunning(in: state) }
                var removed: [Job] = []
                var kept: [Job] = []
                for pending in state.queued {
                    if pending.connection == connection {
                        pending.stop.ask()
                        removed.append(pending)
                    } else {
                        kept.append(pending)
                    }
                }
                state.queued = kept
                return removed
            }
            for dropped in cancelled { dropped.finish(cancelledValue) }
        }

        func stop() {
            let cancelled: [Job] = state.withLock { state in
                state.isStopped = true
                cancelRunning(in: state)
                let removed = state.queued
                state.queued = []
                for pending in removed { pending.stop.ask() }
                return removed
            }
            for dropped in cancelled { dropped.finish(cancelledValue) }
        }

        /// Git ends soon after it is asked to. A thread stuck in the disk may never return, and it stays among the readers.
        private func cancelRunning(in state: State) {
            guard let stop = state.running?.stop else { return }
            stop.ask()
            queue.asyncAfter(deadline: .now() + cancelGrace) { [weak self, weak stop] in
                guard let self, let stop else { return }
                finish(stop, cancelledValue)
            }
        }

        /// Only the serial queue advances the lane. Disk access, including realpath and stat, stays on a worker.
        private func start(_ job: Job) {
            let stop = job.stop, deadline = job.deadline, project = job.project
            guard !stop.isAsked else { return finish(stop, cancelledValue) }
            guard deadline.remaining() > 0, takeReader(for: project) else { return finish(stop, timedOutValue) }

            queue.asyncAfter(deadline: .now() + deadline.remaining()) { [weak self, weak stop] in
                guard let self, let stop else { return }
                finish(stop, timedOutValue)
            }
            DispatchQueue.global().async { [self, work = job.work] in
                let output = stop.isAsked ? cancelledValue : work(stop, deadline)
                returnReader(of: project)
                queue.async { [self] in finish(stop, output) }
            }
        }

        /// With one job at a time, whatever is still reading here belongs to a disk that did not answer in time.
        private func takeReader(for project: String) -> Bool {
            readers.withLock { readers in
                let count = readers[project, default: 0]
                guard count < maxReadersPerProject, readers.values.reduce(0, +) < maxReaders else { return false }
                readers[project] = count + 1
                return true
            }
        }

        private func returnReader(of project: String) {
            readers.withLock { readers in
                let left = readers[project, default: 1] - 1
                readers[project] = left > 0 ? left : nil
            }
        }

        /// The worker and its timers may all answer, even after another job started.
        private func finish(_ stop: GitCommand.Stop, _ output: Output) {
            // The lane moves on before the answer goes out, so whoever hears it can ask again at once.
            let ended: (job: Job, next: Job?)? = state.withLock { state in
                guard let job = state.running, job.stop === stop else { return nil }
                // stop() and cancel(connection:) remove pending jobs under the same lock.
                state.running = state.queued.isEmpty ? nil : state.queued.removeFirst()
                return (job, state.running)
            }
            guard let (job, next) = ended else { return }
            let answer = stop.isAsked ? cancelledValue : (job.deadline.remaining() <= 0 ? timedOutValue : output)
            stop.ask()
            job.finish(answer)
            if let next { queue.async { [self] in start(next) } }
        }
    }

    private final class MockBackend: Sendable {
        struct State {
            var isStopped = false
            var compares: [ObjectIdentifier: Task<Void, Never>] = [:]
            var summaries: [ObjectIdentifier: Task<Void, Never>] = [:]
        }

        let compare: @Sendable (WorktreeCompareRequest) async -> WorktreeCompareReport
        let summary: @Sendable (WorktreeCompareRequest) async -> WorktreeDiffSummaryReport
        let state = Mutex(State())

        init(
            compare: @escaping @Sendable (WorktreeCompareRequest) async -> WorktreeCompareReport,
            summary: @escaping @Sendable (WorktreeCompareRequest) async -> WorktreeDiffSummaryReport
        ) {
            self.compare = compare
            self.summary = summary
        }
    }

    private enum Backend: Sendable {
        case real(
            git: GitCommand?, limits: WorktreeComparison.Limits,
            compares: Lane<WorktreeCompareReport>, summaries: Lane<WorktreeDiffSummaryReport>
        )
        case mock(MockBackend)
    }

    private let backend: Backend

    init(git: GitCommand?, limits: WorktreeComparison.Limits = WorktreeComparison.Limits()) {
        backend = .real(
            git: git, limits: limits,
            compares: Lane(
                label: "nexo.compare", maxQueued: limits.maxCompareQueue, timeout: limits.compare,
                timedOutValue: .problem(.timedOut), cancelledValue: .problem(.failed)
            ),
            summaries: Lane(
                label: "nexo.compare.summary", maxQueued: limits.maxSummaryQueue, timeout: limits.summary,
                timedOutValue: .unavailable, cancelledValue: .unavailable
            )
        )
    }

    init(
        compare: @escaping @Sendable (WorktreeCompareRequest) async -> WorktreeCompareReport,
        summary: @escaping @Sendable (WorktreeCompareRequest) async -> WorktreeDiffSummaryReport = { _ in .unavailable }
    ) {
        backend = .mock(MockBackend(compare: compare, summary: summary))
    }

    var isWorking: Bool {
        switch backend {
        case .real(_, _, let compares, let summaries): compares.isWorking || summaries.isWorking
        case .mock: false
        }
    }

    var queuedCompareCount: Int {
        switch backend {
        case .real(_, _, let compares, _): compares.queuedCount
        case .mock: 0
        }
    }

    func stop() {
        switch backend {
        case .real(_, _, let compares, let summaries):
            compares.stop()
            summaries.stop()
        case .mock(let mock):
            let tasks = mock.state.withLock { state -> [Task<Void, Never>] in
                state.isStopped = true
                let all = Array(state.compares.values) + Array(state.summaries.values)
                state.compares = [:]
                state.summaries = [:]
                return all
            }
            tasks.forEach { $0.cancel() }
        }
    }

    func cancel(connection: ObjectIdentifier) {
        switch backend {
        case .real(_, _, let compares, let summaries):
            compares.cancel(connection: connection)
            summaries.cancel(connection: connection)
        case .mock(let mock):
            let tasks = mock.state.withLock { state -> [Task<Void, Never>] in
                [state.compares.removeValue(forKey: connection), state.summaries.removeValue(forKey: connection)].compactMap(\.self)
            }
            tasks.forEach { $0.cancel() }
        }
    }

    /// Registers synchronously to preserve request order per connection, runs Git and `finish` off the terminal actor.
    func startCompare(
        _ request: WorktreeCompareRequest, for connection: ObjectIdentifier? = nil,
        finish: @escaping @Sendable (WorktreeCompareReport) -> Void
    ) {
        switch backend {
        case .real(let git, let limits, let compares, _):
            compares.submit(connection: connection, project: request.project, work: { stop, deadline in
                guard let git else { return .problem(.failed) }
                return WorktreeComparison(git: git, limits: limits, stop: stop).compare(request, until: deadline)
            }, finish: finish)
        case .mock(let mock):
            let task = Task.detached {
                let report = await mock.compare(request)
                finish(Task.isCancelled ? .problem(.failed) : report)
            }
            if let connection {
                let previous: Task<Void, Never>? = mock.state.withLock { state in
                    if state.isStopped { task.cancel(); return nil }
                    return state.compares.updateValue(task, forKey: connection)
                }
                previous?.cancel()
            }
        }
    }

    /// Registers synchronously to preserve request order per connection, runs Git and `finish` off the terminal actor.
    func startSummary(
        _ request: WorktreeCompareRequest, for connection: ObjectIdentifier? = nil,
        finish: @escaping @Sendable (WorktreeDiffSummaryReport) -> Void
    ) {
        switch backend {
        case .real(let git, let limits, _, let summaries):
            summaries.submit(connection: connection, project: request.project, work: { stop, deadline in
                guard let git else { return .unavailable }
                return WorktreeComparison(git: git, limits: limits, stop: stop).summary(request, until: deadline)
            }, finish: finish)
        case .mock(let mock):
            let task = Task.detached {
                let report = await mock.summary(request)
                finish(Task.isCancelled ? .unavailable : report)
            }
            if let connection {
                let previous: Task<Void, Never>? = mock.state.withLock { state in
                    if state.isStopped { task.cancel(); return nil }
                    return state.summaries.updateValue(task, forKey: connection)
                }
                previous?.cancel()
            }
        }
    }

    func compare(_ request: WorktreeCompareRequest, for connection: ObjectIdentifier? = nil) async -> WorktreeCompareReport {
        await withCheckedContinuation { continuation in
            startCompare(request, for: connection) { continuation.resume(returning: $0) }
        }
    }

    func summary(_ request: WorktreeCompareRequest, for connection: ObjectIdentifier? = nil) async -> WorktreeDiffSummaryReport {
        await withCheckedContinuation { continuation in
            startSummary(request, for: connection) { continuation.resume(returning: $0) }
        }
    }
}
