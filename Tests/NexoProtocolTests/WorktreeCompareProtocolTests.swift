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
            sourceCommit: Self.shaA, targetCommit: Self.shaB, mergeBase: Self.shaBase, sourceStatus: .dirty
        )
        #expect(try roundTrip(WorktreeCompareReport.identical(header)) == .identical(header))
        for status in [WorktreeDiffHeader.SourceStatus.clean, .dirty, .unknown] {
            let candidate = WorktreeDiffHeader(
                sourceBranch: "feat/filtros", targetBranch: "main",
                sourceCommit: Self.shaA, targetCommit: Self.shaB, mergeBase: Self.shaBase, sourceStatus: status
            )
            #expect(try roundTrip(candidate) == candidate)
        }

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

    @Test func `heavy compare payload near frame limit passes through FrameReader and oversized frame is rejected`() throws {
        let header = WorktreeDiffHeader(
            sourceBranch: "feat/heavy", targetBranch: "main",
            sourceCommit: Self.shaA, targetCommit: Self.shaB, mergeBase: Self.shaBase, sourceStatus: .clean
        )
        // Build a large diff (~5.5 MiB encoded) that approaches the 6 MiB comparison cap and stays under 8 MiB.
        let lineBody = "+" + String(repeating: "a", count: 500)
        let lines = Array(repeating: DiffLine(kind: .added, text: lineBody), count: 100)
        let files = (0..<100).map { i in
            DiffFile(
                path: "src/module-\(i)/file.swift", change: .added, kind: .text,
                addedLines: 100, removedLines: 0,
                hunks: [DiffHunk(header: "@@ -0,0 +1,100 @@", lines: lines)]
            )
        }
        let report = WorktreeCompareReport.diff(WorktreeDiff(
            header: header, addedLines: 10_000, removedLines: 0, totalFiles: 150, files: files, isTruncated: true
        ))
        let frame = try Message.encode(Result<WorktreeCompareReport, NexoError>.success(report), n: 42)
        #expect(frame.body.count > 4 << 20)
        #expect(frame.body.count <= 6 << 20)
        #expect(frame.body.count < Frame.serviceToWindowLimit)

        var reader = FrameReader(limit: Frame.serviceToWindowLimit)
        let encoded = frame.encoded
        let chunkSize = 64 << 10
        var offset = 0
        var received: Frame?
        while offset < encoded.count {
            let end = min(offset + chunkSize, encoded.count)
            encoded[offset..<end].withUnsafeBytes { reader.append($0) }
            if let next = try reader.next() { received = next }
            offset = end
        }
        let delivered = try #require(received)
        #expect(try Message.readNumber(delivered.body) == 42)
        #expect(try Message.readResponse(delivered.body, as: WorktreeCompareReport.self) == report)

        // Any frame exceeding `serviceToWindowLimit` is rejected by `FrameReader`.
        let oversized = Frame(kind: .control, body: Data(repeating: UInt8(ascii: "x"), count: Frame.serviceToWindowLimit + 1))
        var strict = FrameReader(limit: Frame.serviceToWindowLimit)
        oversized.encoded.prefix(Frame.headerSize).withUnsafeBytes { strict.append($0) }
        #expect(throws: NexoError.invalidFrame) { _ = try strict.next() }
    }
}
