import Foundation
@testable import NexoProtocol
import Testing

@Suite struct WorktreeCompareProtocolTests {
    private static let shaA = String(repeating: "a1", count: 20)
    private static let shaB = String(repeating: "b2", count: 20)
    private static let shaBase = String(repeating: "c3", count: 20)

    private func roundTrip<T: Codable & Equatable>(_ value: T) throws -> T {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    @Test func `compare requests and summary reports round-trip cleanly`() throws {
        let request = WorktreeCompareRequest(
            project: "/tmp/app-pedidos", sourcePath: "/wt/filtros", sourceBranch: "feat/filtros", targetBranch: "main"
        )
        #expect(try roundTrip(request) == request)

        let summary = WorktreeDiffSummary(files: 2, addedLines: 24, removedLines: 8)
        #expect(try roundTrip(WorktreeDiffSummaryReport.summary(summary)) == .summary(summary))
        #expect(try roundTrip(WorktreeDiffSummaryReport.unavailable) == .unavailable)
    }

    @Test func `compare reports cover diff, identical and every problem`() throws {
        let header = WorktreeDiffHeader(
            sourceBranch: "feat/filtros", targetBranch: "main",
            sourceCommit: Self.shaA, targetCommit: Self.shaB, mergeBase: Self.shaBase, sourceHasChanges: true
        )
        #expect(try roundTrip(WorktreeCompareReport.identical(header)) == .identical(header))

        let textFile = DiffFile(
            path: "src/pedidos/Lista.tsx",
            change: .modified,
            kind: .text,
            addedLines: 2,
            removedLines: 1,
            hunks: [
                DiffHunk(header: "@@ -28,6 +28,7 @@", lines: [
                    DiffLine(kind: .context, text: "  function Lista() {"),
                    DiffLine(kind: .removed, text: "-   const [status, setStatus] = useState('')"),
                    DiffLine(kind: .added, text: "+   const [params] = useSearchParams()"),
                    DiffLine(kind: .note, text: "\\ No newline at end of file"),
                ]),
            ],
            isTruncated: false
        )
        let binaryFile = DiffFile(
            path: "logo.png", rawPath: Data([0x6C, 0x6F, 0x67, 0x6F, 0xFF]), change: .modified, kind: .binary,
            oldBytes: 32_768, newBytes: 41_984
        )
        let symlinkFile = DiffFile(path: "link", change: .added, kind: .symlink)
        let submoduleFile = DiffFile(path: "vendor/sub", change: .modified, kind: .submodule)
        let largeFile = DiffFile(
            path: "bundle.min.js", change: .modified, kind: .tooLarge, oldBytes: 500_000, newBytes: 600_000, isTruncated: true
        )
        let diff = WorktreeDiff(
            header: header, addedLines: 24, removedLines: 8, totalFiles: 250,
            files: [textFile, binaryFile, symlinkFile, submoduleFile, largeFile], isTruncated: true
        )
        let report = WorktreeCompareReport.diff(diff)
        #expect(try roundTrip(report) == report)

        let frame = try Message.encode(Result<WorktreeCompareReport, NexoError>.success(report), n: 9)
        #expect(frame.encoded.count < Frame.serviceToWindowLimit)

        let problems: [WorktreeCompareProblem] = [
            .notRepository, .sourceMissing, .branchMissing, .sameBranch, .detachedHead,
            .unrelatedHistories, .needsPrograms, .conditionalSettings, .partialClone,
            .noAccess, .timedOut, .failed,
        ]
        for problem in problems {
            #expect(try roundTrip(WorktreeCompareReport.problem(problem)) == .problem(problem))
        }
    }
}
