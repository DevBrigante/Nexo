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
        #expect(!diff.header.sourceHasChanges)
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
        #expect(!cleanHeader.sourceHasChanges)
        #expect(cleanHeader.sourceCommit == cleanHeader.targetCommit)

        let zeroSummary = await summary(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/clean", targetBranch: "main"
        )
        #expect(zeroSummary == .summary(WorktreeDiffSummary(files: 0, addedLines: 0, removedLines: 0)))

        // Untracked file in source worktree: still identical commits, but `sourceHasChanges` is true.
        try "draft\n".write(toFile: worktree + "/untracked.txt", atomically: true, encoding: .utf8)
        let dirtyReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/clean", targetBranch: "main"
        )
        guard case .identical(let dirtyHeader) = dirtyReport else {
            Issue.record("Expected .identical with dirty flag, got \(dirtyReport)")
            return
        }
        #expect(dirtyHeader.sourceHasChanges)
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

        // Large file exceeding maxFileBytes falls back to `.tooLarge` with byte sizes.
        var byteCap = patientCompare
        byteCap.maxDiffBytes = 100
        byteCap.maxFileBytes = 100
        let largeReport = await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/limits", targetBranch: "main", limits: byteCap
        )
        guard case .diff(let largeDiff) = largeReport else {
            Issue.record("Expected .diff, got \(largeReport)")
            return
        }
        #expect(largeDiff.isTruncated)
        #expect(largeDiff.files.contains(where: { $0.kind == .tooLarge && $0.newBytes != nil }))

        // Timeout via slow git script.
        let slowGit = try disk.git(at: "diff-tree", "sleep 2")
        var fastTimeout = patientCompare
        fastTimeout.compare = .milliseconds(150)
        #expect(await compare(
            disk, project: project, sourcePath: worktree, sourceBranch: "feat/limits", targetBranch: "main",
            limits: fastTimeout, git: slowGit
        ) == .problem(.timedOut))
    }
}
