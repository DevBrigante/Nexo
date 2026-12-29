import Foundation
@testable import NexoProtocol
@testable import NexoService
import Testing

private let patientCompare = WorktreeComparison.Limits(compare: .seconds(60), summary: .seconds(30))

@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeComparisonTests {
    private func compare(
        _ disk: Disk, project: String, sourcePath: String, sourceBranch: String, targetBranch: String,
        limits: WorktreeComparison.Limits = patientCompare, git: GitCommand? = nil
    ) async -> WorktreeCompareReport {
        await WorktreeComparer(git: git ?? disk.git, limits: limits).compare(WorktreeCompareRequest(
            project: project, sourcePath: sourcePath, sourceBranch: sourceBranch, targetBranch: targetBranch
        ))
    }

    private func summary(
        _ disk: Disk, project: String, sourcePath: String, sourceBranch: String, targetBranch: String,
        limits: WorktreeComparison.Limits = patientCompare, git: GitCommand? = nil
    ) async -> WorktreeDiffSummaryReport {
        await WorktreeComparer(git: git ?? disk.git, limits: limits).summary(WorktreeCompareRequest(
            project: project, sourcePath: sourcePath, sourceBranch: sourceBranch, targetBranch: targetBranch
        ))
    }

    @Test func `three-dot diff reports only source commits, captures both SHAs and ignores target-only commits`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-filtros"
        try await disk.run(project, "worktree", "add", "-b", "feat/filtros", worktree)
        let mergeBase = try await disk.run(project, "rev-parse", "HEAD")

        // Commit on target (`main`) after branching: must not show up inverted in three-dot diff.
        try "from main\n".write(toFile: project + "/only-main.txt", atomically: true, encoding: .utf8)
        try await disk.run(project, "add", "only-main.txt")
        try await disk.run(project, "commit", "-m", "main change")
        let targetCommit = try await disk.run(project, "rev-parse", "main")

        // Modify, add and delete in `feat/filtros`.
        try "a\nadded line\n".write(toFile: worktree + "/a.txt", atomically: true, encoding: .utf8)
        try "new 1\nnew 2\n".write(toFile: worktree + "/added.txt", atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: worktree + "/run.sh")
        try await disk.run(worktree, "add", "-A")
        try await disk.run(worktree, "commit", "-m", "feat changes")
        let sourceCommit = try await disk.run(worktree, "rev-parse", "HEAD")

        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/filtros", targetBranch: "main"
        )
        guard case .diff(let diff) = report else {
            Issue.record("Expected .diff, got \(report)")
            return
        }
        #expect(diff.header.sourceBranch == "feat/filtros")
        #expect(diff.header.targetBranch == "main")
        #expect(diff.header.sourceCommit == sourceCommit)
        #expect(diff.header.targetCommit == targetCommit)
        #expect(diff.header.mergeBase == mergeBase)
        #expect(diff.header.sourceStatus == .clean)
        #expect(diff.totalFiles == 3)
        #expect(diff.addedLines == 3)
        #expect(diff.removedLines == 1)
        #expect(!diff.isTruncated)
        #expect(diff.files.map({ $0.path }) == ["a.txt", "added.txt", "run.sh"])
        #expect(!diff.files.contains(where: { $0.path == "only-main.txt" }))
        #expect(diff.files[0].change == .modified && diff.files[0].kind == .text)
        #expect(diff.files[1].change == .added && diff.files[1].addedLines == 2)
        #expect(diff.files[2].change == .deleted && diff.files[2].removedLines == 1)
        #expect(diff.files[0].hunks.first?.lines.contains(where: { $0.kind == .added && $0.text == "+added line" }) == true)

        let sum = await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/filtros", targetBranch: "main"
        )
        #expect(sum == .summary(WorktreeDiffSummary(files: 3, addedLines: 3, removedLines: 1)))
    }

    @Test func `identical branches and uncommitted worktree changes are reported accurately`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-clean"
        try await disk.run(project, "worktree", "add", "-b", "feat/clean", worktree)

        // Identical and clean.
        let cleanReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/clean", targetBranch: "main"
        )
        guard case .identical(let cleanHeader) = cleanReport else {
            Issue.record("Expected .identical, got \(cleanReport)")
            return
        }
        #expect(cleanHeader.sourceStatus == .clean)
        #expect(cleanHeader.sourceCommit == cleanHeader.targetCommit)

        let zeroSummary = await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/clean", targetBranch: "main"
        )
        #expect(zeroSummary == .summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0)))

        // Untracked file in source worktree: still identical commits, but `sourceStatus` is `.dirty`.
        try "draft\n".write(toFile: worktree + "/untracked.txt", atomically: true, encoding: .utf8)
        let dirtyReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/clean", targetBranch: "main"
        )
        guard case .identical(let dirtyHeader) = dirtyReport else {
            Issue.record("Expected .identical with dirty flag, got \(dirtyReport)")
            return
        }
        #expect(dirtyHeader.sourceStatus == .dirty)

        // Failing `git status` reports `.unknown`, never `.clean`.
        let failingStatusGit = try disk.git(at: "status --porcelain", "exit 128")
        let unknownReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/clean", targetBranch: "main",
            git: failingStatusGit
        )
        guard case .identical(let unknownHeader) = unknownReport else {
            Issue.record("Expected .identical with unknown status, got \(unknownReport)")
            return
        }
        #expect(unknownHeader.sourceStatus == .unknown)
    }

    @Test func `what the Finder leaves in a folder is no change, until a commit has it`() async throws {
        let disk = try Disk(), project = try await disk.project(), worktree = disk.base + "/wt"
        try await disk.run(project, "worktree", "add", "-b", "feat/finder", worktree)
        func status() async throws -> WorktreeDiffHeader.SourceStatus? {
            let report = await compare(disk, project: project, sourcePath: worktree, sourceBranch: "feat/finder", targetBranch: "main")
            // The worktree alone says the same.
            let alone = await summary(
                disk, project: project, sourcePath: worktree, sourceBranch: "feat/finder", targetBranch: "feat/finder"
            )
            guard case .identical(let header) = report else { return nil }
            #expect((alone == .summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0))) == (header.sourceStatus == .clean))
            return header.sourceStatus
        }
        for name in Finder.itsOwn {
            try Finder.write(name, in: worktree)
            #expect(try await status() == .clean, "\(name)")
        }
        for name in Finder.others {
            try Finder.write(name, in: worktree)
            #expect(try await status() == .dirty, "\(name)")
            try FileManager.default.removeItem(atPath: worktree + "/" + name)
        }
        try await disk.run(worktree, "add", "src/.DS_Store")
        #expect(try await status() == .dirty)
        try await disk.run(worktree, "commit", "-m", "finder")
        try await disk.run(project, "merge", "-q", "feat/finder")
        #expect(try await status() == .clean)
        try "other".write(toFile: worktree + "/src/.DS_Store", atomically: true, encoding: .utf8)
        #expect(try await status() == .dirty)
    }

    @Test func `binary files report exact byte sizes without hunks`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let oldBinary = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02, 0x03] + Array(repeating: UInt8(0x41), count: 100))
        try oldBinary.write(to: URL(filePath: project + "/logo.png"))
        try await disk.run(project, "add", "logo.png")
        try await disk.run(project, "commit", "-m", "add binary")

        let worktree = disk.base + "/wt-bin"
        try await disk.run(project, "worktree", "add", "-b", "feat/bin", worktree)

        let newBinary = Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x09, 0x08, 0x07] + Array(repeating: UInt8(0x42), count: 250))
        try newBinary.write(to: URL(filePath: worktree + "/logo.png"))
        let addedBinary = Data([0x00, 0xFF, 0x01, 0x02, 0x03])
        try addedBinary.write(to: URL(filePath: worktree + "/icon.bin"))
        try await disk.run(worktree, "add", "-A")
        try await disk.run(worktree, "commit", "-m", "update binaries")

        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/bin", targetBranch: "main"
        )
        guard case .diff(let diff) = report else {
            Issue.record("Expected .diff, got \(report)")
            return
        }
        #expect(diff.files.count == 2)
        let icon = try #require(diff.files.first(where: { $0.path == "icon.bin" }))
        #expect(icon.kind == .binary && icon.change == .added && icon.oldBytes == nil && icon.newBytes == 5 && icon.hunks.isEmpty)
        let logo = try #require(diff.files.first(where: { $0.path == "logo.png" }))
        #expect(logo.kind == .binary && logo.change == .modified && logo.oldBytes == Int64(oldBinary.count) && logo.newBytes == Int64(newBinary.count) && logo.hunks.isEmpty)
    }

    @Test func `symlinks are classified without following targets`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-link"
        try await disk.run(project, "worktree", "add", "-b", "feat/link", worktree)

        try FileManager.default.createSymbolicLink(atPath: worktree + "/etc-link", withDestinationPath: "/etc/hosts")
        try await disk.run(worktree, "add", "etc-link")
        try await disk.run(worktree, "commit", "-m", "add symlink")

        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/link", targetBranch: "main"
        )
        guard case .diff(let diff) = report else {
            Issue.record("Expected .diff, got \(report)")
            return
        }
        #expect(diff.files.count == 1)
        #expect(diff.files[0].kind == .symlink && diff.files[0].change == .added)
        #expect(diff.files[0].hunks.first?.lines.contains(where: { $0.text == "+/etc/hosts" }) == true)
    }

    @Test func `errors cover same branch, detached head, missing branch, unrelated histories and missing source`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-err"
        try await disk.run(project, "worktree", "add", "-b", "feat/err", worktree)

        #expect(await compare(disk, project: project, sourcePath: worktree, sourceBranch: "feat/err", targetBranch: "feat/err") == .problem(.sameBranch))
        #expect(await compare(disk, project: project, sourcePath: worktree, sourceBranch: "feat/err", targetBranch: "nonexistent") == .problem(.branchMissing))
        // Revision expressions and symbolic refs are rejected by strict branch validation.
        for badTarget in ["main~1", "main^0", "main@{0}", "HEAD", "@"] {
            #expect(await compare(disk, project: project, sourcePath: worktree, sourceBranch: "feat/err", targetBranch: badTarget) == .problem(.branchMissing))
        }
        try await disk.run(project, "symbolic-ref", "refs/heads/alias-main", "refs/heads/main")
        #expect(await compare(disk, project: project, sourcePath: worktree, sourceBranch: "feat/err", targetBranch: "alias-main") == .problem(.branchMissing))
        #expect(await compare(disk, project: disk.base + "/missing", sourcePath: worktree, sourceBranch: "feat/err", targetBranch: "main") == .problem(.notRepository))
        #expect(await compare(disk, project: project, sourcePath: disk.base + "/missing-wt", sourceBranch: "feat/err", targetBranch: "main") == .problem(.sourceMissing))

        // Unrelated histories via orphan branch.
        let orphan = disk.base + "/wt-orphan"
        try await disk.run(project, "worktree", "add", "--orphan", "-b", "feat/orphan", orphan)
        try "hello\n".write(toFile: orphan + "/orphan.txt", atomically: true, encoding: .utf8)
        try await disk.run(orphan, "add", "orphan.txt")
        try await disk.run(orphan, "commit", "-m", "orphan")
        #expect(await compare(disk, project: project, sourcePath: orphan, sourceBranch: "feat/orphan", targetBranch: "main") == .problem(.unrelatedHistories))

        // Detached HEAD.
        let detached = disk.base + "/wt-detached"
        try await disk.run(project, "worktree", "add", "--detach", detached, "HEAD")
        #expect(await compare(disk, project: project, sourcePath: detached, sourceBranch: "feat/err", targetBranch: "main") == .problem(.detachedHead))
    }

    @Test func `limits truncate file count, long lines, large files and timeouts`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-limits"
        try await disk.run(project, "worktree", "add", "-b", "feat/limits", worktree)

        for i in 1...6 {
            try "line \(i)\n".write(toFile: worktree + "/file-\(i).txt", atomically: true, encoding: .utf8)
        }
        try (String(repeating: "x", count: 500) + "\n").write(toFile: worktree + "/long.txt", atomically: true, encoding: .utf8)
        try await disk.run(worktree, "add", "-A")
        try await disk.run(worktree, "commit", "-m", "many files")

        var tight = patientCompare
        tight.maxFiles = 3
        tight.maxLineLength = 80
        let truncatedReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/limits", targetBranch: "main", limits: tight
        )
        guard case .diff(let truncated) = truncatedReport else {
            Issue.record("Expected truncated .diff, got \(truncatedReport)")
            return
        }
        #expect(truncated.isTruncated && truncated.totalFiles == 7 && truncated.files.count == 3)

        var lineCap = patientCompare
        lineCap.maxLineLength = 80
        let longReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/limits", targetBranch: "main", limits: lineCap
        )
        guard case .diff(let withLong) = longReport else {
            Issue.record("Expected .diff with long line, got \(longReport)")
            return
        }
        let longFile = try #require(withLong.files.first(where: { $0.path == "long.txt" }))
        #expect(longFile.isTruncated && withLong.isTruncated)
        let longLine = try #require(longFile.hunks.first?.lines.first(where: { $0.kind == .added }))
        #expect(longLine.text.hasSuffix("…") && longLine.text.count == 81)

        // Large file exceeding maxFileBytes falls back to `.tooLarge` with exact byte sizes.
        var byteCap = patientCompare
        byteCap.maxDiffBytes = 1400
        byteCap.maxFileBytes = 400
        let largeReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/limits", targetBranch: "main", limits: byteCap
        )
        guard case .diff(let largeDiff) = largeReport else {
            Issue.record("Expected .diff, got \(largeReport)")
            return
        }
        #expect(largeDiff.isTruncated)
        let tooLargeFile = try #require(largeDiff.files.first(where: { $0.path == "long.txt" }))
        #expect(tooLargeFile.kind == .tooLarge && tooLargeFile.oldBytes == nil && tooLargeFile.newBytes == 501 && tooLargeFile.isTruncated)

        // Timeout via slow git script.
        let slowGit = try disk.git(at: "diff-tree", "sleep 2")
        var fastTimeout = patientCompare
        fastTimeout.compare = .milliseconds(150)
        #expect(await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/limits", targetBranch: "main",
            limits: fastTimeout, git: slowGit
        ) == .problem(.timedOut))
    }

    @Test func `encoded size cap drops whole files from the end, preserves real totals and passes FrameReader`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-encoded"
        try await disk.run(project, "worktree", "add", "-b", "feat/encoded", worktree)

        // 120 files of 500 short lines each would expand well past the encoded limit if uncapped.
        let content = (0..<500).map { "line-\($0)" }.joined(separator: "\n") + "\n"
        for i in 0..<120 {
            let name = String(format: "f-%03d.txt", i)
            try content.write(toFile: worktree + "/" + name, atomically: true, encoding: .utf8)
        }
        try await disk.run(worktree, "add", "-A")
        try await disk.run(worktree, "commit", "-m", "many lines")

        // First test the default total-line cap and 6 MiB encoded limit end-to-end.
        let fullReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/encoded", targetBranch: "main"
        )
        guard case .diff(let fullDiff) = fullReport else {
            Issue.record("Expected .diff, got \(fullReport)")
            return
        }
        #expect(fullDiff.totalFiles == 120)
        #expect(fullDiff.addedLines == 60_000)
        #expect(fullDiff.isTruncated)
        let fullFrame = try Message.encode(Result<WorktreeCompareReport, NexoError>.success(fullReport), n: 1)
        #expect(fullFrame.body.count <= 6 << 20)
        #expect(fullFrame.body.count < Frame.serviceToWindowLimit)
        var fullReader = FrameReader(limit: Frame.serviceToWindowLimit)
        fullFrame.encoded.withUnsafeBytes { fullReader.append($0) }
        let deliveredFull = try #require(try fullReader.next())
        #expect(try Message.readResponse(deliveredFull.body, as: WorktreeCompareReport.self) == fullReport)

        // Now exercise `trimToEncodedLimit` directly with a tight encoded limit and high line cap.
        var tightEncoded = patientCompare
        tightEncoded.maxTotalLines = 100_000
        tightEncoded.maxDiffBytes = 8 << 20
        tightEncoded.maxEncodedBytes = 120 << 10
        let trimmedReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/encoded", targetBranch: "main",
            limits: tightEncoded
        )
        guard case .diff(let trimmed) = trimmedReport else {
            Issue.record("Expected trimmed .diff, got \(trimmedReport)")
            return
        }
        #expect(trimmed.isTruncated)
        #expect(trimmed.totalFiles == 120)
        #expect(trimmed.addedLines == 60_000)
        #expect(!trimmed.files.isEmpty && trimmed.files.count < 120)
        #expect(trimmed.files.first?.path == "f-000.txt")
        let trimmedFrame = try Message.encode(Result<WorktreeCompareReport, NexoError>.success(trimmedReport), n: 2)
        #expect(trimmedFrame.body.count <= tightEncoded.maxEncodedBytes)
        var reader = FrameReader(limit: Frame.serviceToWindowLimit)
        trimmedFrame.encoded.withUnsafeBytes { reader.append($0) }
        let delivered = try #require(try reader.next())
        #expect(try Message.readResponse(delivered.body, as: WorktreeCompareReport.self) == trimmedReport)
    }

    @Test func `diff orderFile and header quoting never associate content with the wrong file`() async throws {
        // Direct parser checks for unquoted, spaced, quoted, escaped, octal, and mismatched headers.
        #expect(WorktreeComparison.parseDiffHeaderPath(Data("diff --git a/foo.txt b/foo.txt\n".utf8)) == Data("foo.txt".utf8))
        #expect(WorktreeComparison.parseDiffHeaderPath(Data("diff --git a/dir b/file.txt b/dir b/file.txt\n".utf8)) == Data("dir b/file.txt".utf8))
        #expect(WorktreeComparison.parseDiffHeaderPath(Data("diff --git \"a/a\\\"b\\\\c\\t\\303\\247.txt\" \"b/a\\\"b\\\\c\\t\\303\\247.txt\"\n".utf8)) == Data("a\"b\\c\tç.txt".utf8))
        #expect(WorktreeComparison.parseDiffHeaderPath(Data("diff --git \"a/raw\\377.bin\" \"b/raw\\377.bin\"\n".utf8)) == Data([0x72, 0x61, 0x77, 0xFF, 0x2E, 0x62, 0x69, 0x6E]))
        #expect(WorktreeComparison.parseDiffHeaderPath(Data("diff --git a/one.txt b/two.txt\n".utf8)) == nil)
        #expect(WorktreeComparison.parseDiffHeaderPath(Data("diff --git x/one.txt y/one.txt\n".utf8)) == nil)

        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-order"
        try await disk.run(project, "worktree", "add", "-b", "feat/order", worktree)

        try "alpha-only\n".write(toFile: worktree + "/alpha.txt", atomically: true, encoding: .utf8)
        try "zeta-only\n".write(toFile: worktree + "/zeta.txt", atomically: true, encoding: .utf8)
        try "quoted-only\n".write(toFile: worktree + "/has \"quote\" ç.txt", atomically: true, encoding: .utf8)
        try await disk.run(worktree, "add", "-A")
        try await disk.run(worktree, "commit", "-m", "ordered files")

        // Configure repository `diff.orderFile` to reverse the order.
        let orderFile = disk.base + "/order.txt"
        try "zeta.txt\nalpha.txt\n".write(toFile: orderFile, atomically: true, encoding: .utf8)
        try await disk.run(project, "config", "diff.orderFile", orderFile)
        try await disk.run(project, "config", "diff.noprefix", "true")
        try await disk.run(project, "config", "diff.mnemonicPrefix", "true")

        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/order", targetBranch: "main"
        )
        guard case .diff(let diff) = report else {
            Issue.record("Expected .diff, got \(report)")
            return
        }
        let alpha = try #require(diff.files.first(where: { $0.path == "alpha.txt" }))
        let zeta = try #require(diff.files.first(where: { $0.path == "zeta.txt" }))
        let quoted = try #require(diff.files.first(where: { $0.path == "has \"quote\" ç.txt" }))
        #expect(alpha.hunks.flatMap(\.lines).map(\.text) == ["+alpha-only"])
        #expect(zeta.hunks.flatMap(\.lines).map(\.text) == ["+zeta-only"])
        #expect(quoted.hunks.flatMap(\.lines).map(\.text) == ["+quoted-only"])
    }

    @Test func `blank context survives repository settings and a missing individual patch is truncated`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let path = project + "/a.txt"
        try "a\n\nb\n".write(toFile: path, atomically: true, encoding: .utf8)
        try await disk.run(project, "commit", "-am", "blank context")
        try await disk.run(project, "switch", "-c", "feature")
        try "a\n\nc\n".write(toFile: path, atomically: true, encoding: .utf8)
        try await disk.run(project, "commit", "-am", "change last line")
        try await disk.run(project, "config", "diff.suppressBlankEmpty", "true")

        let report = await compare(disk, project: project, sourcePath: project, sourceBranch: "feature", targetBranch: "main")
        guard case .diff(let diff) = report else { Issue.record("Expected a patch"); return }
        #expect(diff.files.first?.hunks.first?.lines.map(\.text) == [" a", " ", "-b", "+c"])

        // Neither the bulk nor the individual read returns a section, despite the raw change.
        let emptyGit = try disk.git(at: "diff -U3", "exit 0")
        let missing = await compare(
            disk, project: project, sourcePath: project, sourceBranch: "feature", targetBranch: "main", git: emptyGit
        )
        guard case .diff(let partial) = missing else { Issue.record("Expected an incomplete patch"); return }
        #expect(partial.isTruncated && partial.files.first?.isTruncated == true)
    }

    @Test func `literal pathspecs isolate glob-named files in per-file diff reads`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-glob"
        try await disk.run(project, "worktree", "add", "-b", "feat/glob", worktree)

        try "star-content\n".write(toFile: worktree + "/*.txt", atomically: true, encoding: .utf8)
        try "other-content\n".write(toFile: worktree + "/other.txt", atomically: true, encoding: .utf8)
        // Add a larger file so bulk diff exceeds `maxDiffBytes` and forces per-file fallback.
        try (String(repeating: "z", count: 400) + "\n").write(toFile: worktree + "/big.dat", atomically: true, encoding: .utf8)
        try await disk.run(worktree, "--literal-pathspecs", "add", "--", "*.txt", "other.txt", "big.dat")
        try await disk.run(worktree, "commit", "-m", "glob name")

        var perFileLimits = patientCompare
        perFileLimits.maxDiffBytes = 350
        perFileLimits.maxFileBytes = 350
        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/glob", targetBranch: "main",
            limits: perFileLimits
        )
        guard case .diff(let diff) = report else {
            Issue.record("Expected .diff, got \(report)")
            return
        }
        let star = try #require(diff.files.first(where: { $0.path == "*.txt" }))
        let lines = star.hunks.flatMap(\.lines).map(\.text)
        #expect(lines == ["+star-content"])
        #expect(!lines.contains("+other-content"))
    }

    @Test func `a stuck disk times out without holding the lane or renewing the next deadline`() async throws {
        let lane = WorktreeComparer.Lane<WorktreeCompareReport>(
            label: "test.compare", maxQueued: 2, timeout: .seconds(1),
            timedOutValue: .problem(.timedOut), cancelledValue: .problem(.failed)
        )
        let gate = DispatchSemaphore(value: 0), started = Flag(), returned = Flag()
        defer { gate.signal() }
        let (answers, sender) = AsyncStream.makeStream(of: WorktreeCompareReport.self)
        var iterator = answers.makeAsyncIterator()
        let finish: @Sendable (WorktreeCompareReport) -> Void = { sender.yield($0) }
        lane.submit(connection: nil, project: "/stuck", work: { _, _ in
            started.set()
            _ = gate.wait(timeout: .now() + 30)
            returned.set()
            return .problem(.failed)
        }, finish: finish)
        lane.submit(connection: nil, project: "/queued", work: { _, deadline in
            // It can already have expired by the time the lane advances.
            #expect(deadline.remaining() < 0.5)
            return .problem(.branchMissing)
        }, finish: finish)

        #expect(await iterator.next() == .problem(.timedOut))
        let queued = await iterator.next()
        #expect(queued == .problem(.timedOut) || queued == .problem(.branchMissing))
        try #require(started.isSet && !returned.isSet)

        lane.submit(connection: nil, project: "/ready", work: { _, _ in .problem(.sameBranch) }, finish: finish)
        #expect(await iterator.next() == .problem(.sameBranch))
        #expect(!returned.isSet)
        gate.signal()
        try #require(await waitUntil { returned.isSet })
    }

    @Test func `cancelling a read stuck in the disk frees the lane for the next one`() async throws {
        // Comparisons and summaries go through the same kind of lane.
        let lane = WorktreeComparer.Lane<WorktreeDiffSummaryReport>(
            label: "test.summary", maxQueued: 2, timeout: .seconds(20),
            timedOutValue: .unavailable, cancelledValue: .unavailable
        )
        let gate = DispatchSemaphore(value: 0), started = Flag(), returned = Flag()
        defer { gate.signal() }
        let first = NSObject(), second = NSObject()
        let (answers, sender) = AsyncStream.makeStream(of: WorktreeDiffSummaryReport.self)
        var iterator = answers.makeAsyncIterator()
        let finish: @Sendable (WorktreeDiffSummaryReport) -> Void = { sender.yield($0) }
        let ready = WorktreeDiffSummaryReport.summary(WorktreeDiffSummary(files: 1, addedLines: 1, removedLines: 0))

        lane.submit(connection: ObjectIdentifier(first), project: "/stuck", work: { _, _ in
            started.set()
            gate.wait()
            returned.set()
            return .unavailable
        }, finish: finish)
        try #require(await waitUntil { started.isSet })
        // The same window asks for another one.
        lane.submit(connection: ObjectIdentifier(first), project: "/ready", work: { stop, deadline in
            !stop.isAsked && deadline.remaining() > 5 ? ready : .unavailable
        }, finish: finish)
        #expect(await iterator.next() == .unavailable)
        #expect(await iterator.next() == ready)
        #expect(!returned.isSet)

        // The late answer of the stuck one reaches nobody, and does not end the read of another window.
        let release = DispatchSemaphore(value: 0), running = Flag()
        lane.submit(connection: ObjectIdentifier(second), project: "/other", work: { _, _ in
            running.set()
            release.wait()
            return ready
        }, finish: finish)
        try #require(await waitUntil { running.isSet })
        gate.signal()
        try #require(await waitUntil { returned.isSet })
        #expect(lane.isWorking)
        release.signal()
        #expect(await iterator.next() == ready)
        try #require(await waitUntil { !lane.isWorking })
    }

    @Test func `whoever hears an answer can ask again at once`() async {
        let lane = WorktreeComparer.Lane<WorktreeCompareReport>(
            label: "test.again", maxQueued: 0, timeout: .seconds(20),
            timedOutValue: .problem(.timedOut), cancelledValue: .problem(.failed)
        )
        let second = await withCheckedContinuation { continuation in
            lane.submit(connection: nil, project: "/first", work: { _, _ in .problem(.branchMissing) }, finish: { _ in
                lane.submit(connection: nil, project: "/second", work: { _, _ in .problem(.sameBranch) }, finish: {
                    continuation.resume(returning: $0)
                })
            })
        }
        #expect(second == .problem(.sameBranch))
    }

    @Test func `stuck reads are limited by project and in total, and a disk that answers gives its place back`() async throws {
        let lane = WorktreeComparer.Lane<WorktreeCompareReport>(
            label: "test.readers", maxQueued: 2, timeout: .seconds(20),
            timedOutValue: .problem(.timedOut), cancelledValue: .problem(.failed)
        )
        let firstDisk = DispatchSemaphore(value: 0), otherDisks = DispatchSemaphore(value: 0), window = NSObject()
        defer {
            for _ in 0..<2 { firstDisk.signal() }
            for _ in 0..<6 { otherDisks.signal() }
        }
        func strand(_ project: String, on disk: DispatchSemaphore) async throws {
            let started = Flag(), answered = Flag()
            lane.submit(connection: ObjectIdentifier(window), project: project, work: { _, _ in
                started.set()
                disk.wait()
                return .problem(.noAccess)
            }, finish: {
                #expect($0 == .problem(.failed))
                answered.set()
            })
            try #require(await waitUntil { started.isSet })
            lane.cancel(connection: ObjectIdentifier(window))
            try #require(await waitUntil { answered.isSet })
        }
        func ask(_ project: String) async -> WorktreeCompareReport {
            await withCheckedContinuation { continuation in
                lane.submit(connection: nil, project: project, work: { _, _ in .problem(.sameBranch) }, finish: {
                    continuation.resume(returning: $0)
                })
            }
        }
        let works = WorktreeCompareReport.problem(.sameBranch), refused = WorktreeCompareReport.problem(.timedOut)

        // One stuck read leaves the project a second try, and two leave it none.
        try await strand("/a", on: firstDisk)
        #expect(await ask("/a") == works)
        try await strand("/a", on: firstDisk)
        #expect(await ask("/a") == refused)
        #expect(await ask("/b") == works)

        for project in ["/b", "/b", "/c", "/c", "/d", "/d"] { try await strand(project, on: otherDisks) }
        #expect(await ask("/e") == refused)

        // The first disk answers one of the two reads.
        firstDisk.signal()
        #expect(await waitUntil { await ask("/e") == works })
        #expect(await ask("/a") == works)
        #expect(await ask("/b") == refused)
    }

    @Test func `comparer caps concurrency, replaces same-connection requests and kills git on disconnect`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-conc"
        try await disk.run(project, "worktree", "add", "-b", "feat/conc", worktree)
        try "one\n".write(toFile: worktree + "/one.txt", atomically: true, encoding: .utf8)
        try await disk.run(worktree, "add", "one.txt")
        try await disk.run(worktree, "commit", "-m", "one")

        let pidFile = disk.base + "/slow-git.pid"
        let gateFile = disk.base + "/release-git"
        let blockingGit = try disk.git(at: "diff-tree", """
        if [ ! -f '\(gateFile)' ]; then
            echo $$ > '\(pidFile).tmp' && mv '\(pidFile).tmp' '\(pidFile)'
            exec /bin/sleep 30
        fi
        """)
        var concLimits = patientCompare
        concLimits.maxCompareQueue = 1
        let comparer = WorktreeComparer(git: blockingGit, limits: concLimits)
        let core = ServiceCore(power: FakePower(), comparer: comparer)
        let (clientA, _) = try window(core)
        let (clientB, _) = try window(core)
        let (clientC, _) = try window(core)

        let request = WorktreeCompareRequest(
            project: project, sourcePath: worktree, sourceBranch: "feat/conc", targetBranch: "main"
        )

        // 1. Start compare on clientA (blocks in diff-tree), queue clientB, overflow clientC.
        let firstA = Task { try await clientA.request(.compareWorktree(request), as: WorktreeCompareReport.self) }
        try #require(await waitUntil { FileManager.default.fileExists(atPath: pidFile) })
        let firstPID = try #require(Int32(String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))

        // A summary request still runs in its independent lane while full compare is busy.
        let summaryReport = try await clientA.request(.worktreeDiffSummary(request), as: WorktreeDiffSummaryReport.self)
        #expect(summaryReport == .summary(WorktreeDiffSummary(files: 1, addedLines: 1, removedLines: 0)))

        let queuedB = Task { try await clientB.request(.compareWorktree(request), as: WorktreeCompareReport.self) }
        try #require(await waitUntil { comparer.queuedCompareCount == 1 })
        let overflowC = try await clientC.request(.compareWorktree(request), as: WorktreeCompareReport.self)
        #expect(overflowC == .problem(.failed))

        // 2. Sending a newer compare on clientA cancels firstA and terminates its Git process.
        try "go".write(toFile: gateFile, atomically: true, encoding: .utf8)
        let secondA = Task { try await clientA.request(.compareWorktree(request), as: WorktreeCompareReport.self) }
        #expect(try await firstA.value == .problem(.failed))
        #expect(await waitUntil(.seconds(5)) { kill(firstPID, 0) != 0 })
        guard case .diff(let diffB) = try await queuedB.value else {
            Issue.record("Expected clientB to succeed after firstA stopped")
            return
        }
        guard case .diff(let diffA2) = try await secondA.value else {
            Issue.record("Expected secondA to succeed")
            return
        }
        #expect(diffB.totalFiles == 1 && diffA2.totalFiles == 1)

        // 3. Closing a connection cancels its active compare and kills its Git process.
        try FileManager.default.removeItem(atPath: gateFile)
        try FileManager.default.removeItem(atPath: pidFile)
        let (ephemeral, _) = try window(core)
        let hanging = Task { try? await ephemeral.request(.compareWorktree(request), as: WorktreeCompareReport.self) }
        try #require(await waitUntil { FileManager.default.fileExists(atPath: pidFile) })
        let disconnectPID = try #require(Int32(String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        ephemeral.close()
        #expect(await waitUntil(.seconds(5)) { kill(disconnectPID, 0) != 0 })
        _ = await hanging.value
    }

    @Test func `recreating the same worktree on the same branch invalidates the read without retrying`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/recreated"
        try await disk.run(project, "worktree", "add", "-b", "feature", worktree)
        let marker = disk.base + "/replaced"
        let replaceOnce = try disk.git(at: "status --porcelain", """
        if [ ! -f '\(marker)' ]; then
            git -C '\(project)' worktree remove '\(worktree)' || exit 1
            git -C '\(project)' worktree add -q '\(worktree)' feature || exit 1
            touch '\(marker)'
        fi
        """)
        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feature", targetBranch: "main", git: replaceOnce
        )
        try #require(FileManager.default.fileExists(atPath: marker))
        #expect(report == .problem(.failed))

        try FileManager.default.removeItem(atPath: marker)
        let single = await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feature", targetBranch: "feature", git: replaceOnce
        )
        try #require(FileManager.default.fileExists(atPath: marker))
        #expect(single == .unavailable)
    }

    @Test func `a worktree recreated after its branch moved is not read by the second try`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/recreated"
        try await disk.run(project, "worktree", "add", "-b", "feature", worktree)
        let count = disk.base + "/count"
        // The last look at the branch in the first try, when the worktree was already found to be the same.
        func replacing(at look: Int) throws -> GitCommand {
            try "".write(toFile: count, atomically: true, encoding: .utf8)
            return try disk.git(at: "for-each-ref", """
            echo >> '\(count)'
            if [ $(wc -l < '\(count)') -eq \(look) ]; then
                git -C '\(worktree)' -c user.name=Test -c user.email=test commit -q --allow-empty -m moved || exit 1
                git -C '\(project)' worktree remove '\(worktree)' || exit 1
                git -C '\(project)' worktree add -q '\(worktree)' feature || exit 1
            fi
            """)
        }
        func looks() throws -> Int { try String(contentsOfFile: count, encoding: .utf8).count }

        // The source and the target, before and after the read.
        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feature", targetBranch: "main",
            git: try replacing(at: 3)
        )
        #expect(report == .problem(.failed))
        #expect(try looks() == 4)

        let counts = await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feature", targetBranch: "main",
            git: try replacing(at: 3)
        )
        #expect(counts == .unavailable)
        #expect(try looks() == 4)

        // Only the source, before and after.
        let single = await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feature", targetBranch: "feature",
            git: try replacing(at: 2)
        )
        #expect(single == .unavailable)
        #expect(try looks() == 2)
    }

    @Test func `snapshot recheck retries once when a branch moves mid-read and fails if it keeps moving`() async throws {
        let disk = try Disk()
        let project = try await disk.project()
        let worktree = disk.base + "/wt-snap"
        try await disk.run(project, "worktree", "add", "-b", "feat/snap", worktree)
        try "v1\n".write(toFile: worktree + "/snap.txt", atomically: true, encoding: .utf8)
        try await disk.run(worktree, "add", "snap.txt")
        try await disk.run(worktree, "commit", "-m", "v1")

        // Move `feat/snap` once during `diff-tree`: first attempt sees mismatch, retry succeeds with the new commit.
        let movedOnce = disk.base + "/moved-once"
        let moveOnceGit = try disk.git(at: "diff-tree", """
        if [ ! -f '\(movedOnce)' ]; then
            touch '\(movedOnce)'
            git -C '\(worktree)' -c user.name=Test -c user.email=test commit --allow-empty -m 'mid-read' >/dev/null 2>&1
        fi
        """)
        let retried = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/snap", targetBranch: "main",
            git: moveOnceGit
        )
        let latestSource = try await disk.run(worktree, "rev-parse", "HEAD")
        guard case .diff(let retriedDiff) = retried else {
            Issue.record("Expected .diff after single retry, got \(retried)")
            return
        }
        #expect(retriedDiff.header.sourceCommit == latestSource)

        // Move `feat/snap` on every `diff-tree`: fails after the single retry.
        let alwaysMovingGit = try disk.git(at: "diff-tree", """
        git -C '\(worktree)' -c user.name=Test -c user.email=test commit --allow-empty -m 'always-moving' >/dev/null 2>&1
        """)
        #expect(await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/snap", targetBranch: "main",
            git: alwaysMovingGit
        ) == .problem(.failed))
    }

    @Test func `submodules still appear with diff.ignoreSubmodules=all, type T parses both sections, and combining marks keep line kind`() async throws {
        // Direct parser check for first-byte classification with combining mark immediately after `+`/`-`/` `.
        let combiningDiff = Data("""
        diff --git a/accent.txt b/accent.txt
        @@ -1,2 +1,2 @@
         \u{0301}ctx
        -\u{0301}old
        +\u{0301}new
        """.utf8)
        let parsedCombining = WorktreeComparison.parseFileHunks(combiningDiff, maxLines: 100, maxBytes: 4096, maxLineLength: 200)
        #expect(parsedCombining.hunks.count == 1)
        #expect(parsedCombining.hunks[0].lines.map(\.kind) == [.context, .removed, .added])

        let disk = try Disk()
        let project = try await disk.project()
        let sub = try await disk.repository("sub").folder
        let subCommit1 = try await disk.run(sub, "rev-parse", "HEAD")
        try "sub2\n".write(toFile: sub + "/sub.txt", atomically: true, encoding: .utf8)
        try await disk.run(sub, "add", "sub.txt")
        try await disk.run(sub, "commit", "-m", "sub2")
        let subCommit2 = try await disk.run(sub, "rev-parse", "HEAD")

        // Add gitlink (submodule mode 160000) directly to index/commit without needing file:// protocol.
        try await disk.run(project, "update-index", "--add", "--cacheinfo", "160000,\(subCommit1),vendor/sub")
        try await disk.run(project, "commit", "-m", "add submodule")

        let worktree = disk.base + "/wt-sub-t"
        try await disk.run(project, "worktree", "add", "-b", "feat/sub-t", worktree)
        try await disk.run(worktree, "update-index", "--cacheinfo", "160000,\(subCommit2),vendor/sub")

        // Type T change: regular file `a.txt` replaced by a symlink.
        try FileManager.default.removeItem(atPath: worktree + "/a.txt")
        try FileManager.default.createSymbolicLink(atPath: worktree + "/a.txt", withDestinationPath: "target.txt")
        try await disk.run(worktree, "add", "a.txt")
        try await disk.run(worktree, "commit", "-m", "update sub and type change")

        // Repository configures `diff.ignoreSubmodules = all`; commit comparison must still report the submodule.
        try await disk.run(project, "config", "diff.ignoreSubmodules", "all")

        let report = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/sub-t", targetBranch: "main"
        )
        guard case .diff(let diff) = report else {
            Issue.record("Expected .diff, got \(report)")
            return
        }
        #expect(diff.header.sourceStatus == .clean)
        let subFile = try #require(diff.files.first(where: { $0.path == "vendor/sub" }))
        #expect(subFile.kind == .submodule && subFile.change == .modified)

        let typeChanged = try #require(diff.files.first(where: { $0.path == "a.txt" }))
        #expect(typeChanged.change == .typeChanged && typeChanged.kind == .symlink)
        #expect(typeChanged.hunks.count == 2)
        let allLines = typeChanged.hunks.flatMap(\.lines).map(\.text)
        #expect(allLines.contains("-a") && allLines.contains("+target.txt"))
        #expect(!allLines.contains(where: { $0.hasPrefix("--- ") || $0.hasPrefix("+++ ") }))

        let sum = await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/sub-t", targetBranch: "main"
        )
        #expect(sum == .summary(WorktreeDiffSummary(files: 2, addedLines: 2, removedLines: 2)))

        // The nested repository has a different HEAD than the recorded gitlink.
        _ = try await disk.repository("wt-sub-t/vendor/sub")
        let changed = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/sub-t", targetBranch: "main"
        )
        guard case .diff(let dirty) = changed else { Issue.record("Expected a submodule diff"); return }
        #expect(dirty.header.sourceStatus == .dirty)
        #expect(await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/sub-t", targetBranch: "feat/sub-t"
        ) == .unavailable)
    }

    @Test func `single worktree summary checks clean status while full compare still rejects same branch`() async throws {
        let disk = try Disk()
        let project = try await disk.project()

        // Full compare rejects same branch; lightweight summary checks clean status for `treesSingle`.
        #expect(await compare(disk, project: project, sourcePath: project, sourceBranch: "main", targetBranch: "main") == .problem(.sameBranch))
        #expect(await summary(disk, project: project, sourcePath: project, sourceBranch: "main", targetBranch: "main") == .summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0)))

        // Failing status is never treated as clean.
        let failingStatusGit = try disk.git(at: "status --porcelain", "exit 128")
        #expect(await summary(
            disk, project: project, sourcePath: project, sourceBranch: "main", targetBranch: "main", git: failingStatusGit
        ) == .unavailable)

        // Uncommitted changes report unavailable (so `treesSingle` does not say "sem alterações").
        try "dirty\n".write(toFile: project + "/dirty.txt", atomically: true, encoding: .utf8)
        #expect(await summary(disk, project: project, sourcePath: project, sourceBranch: "main", targetBranch: "main") == .unavailable)
    }
}
