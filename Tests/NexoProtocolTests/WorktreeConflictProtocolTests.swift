import Foundation
@testable import NexoProtocol
import Testing

@Suite struct WorktreeConflictProtocolTests {
    private static let commit = String(repeating: "a1", count: 20)
    private static let plan = WorktreeIntegrationPlan(
        project: "/tmp/a", sourcePath: "/wt/a", sourceBranch: "feat/a", targetBranch: "main",
        expectedSourceCommit: commit, expectedTargetCommit: commit
    )

    private func expect<Value: Codable & Equatable>(
        _ value: Value, _ json: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(String(decoding: try encoder.encode(value), as: UTF8.self) == json, sourceLocation: sourceLocation)
        #expect(try JSONDecoder().decode(Value.self, from: Data(json.utf8)) == value, sourceLocation: sourceLocation)
    }

    /// Neither side sends it, and neither takes it.
    private func expectRefused<Value: Codable>(_ value: Value, _ json: String? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(throws: NexoError.invalidResponse, sourceLocation: sourceLocation) { try JSONEncoder().encode(value) }
        guard let json else { return }
        #expect(throws: (any Error).self, sourceLocation: sourceLocation) { try JSONDecoder().decode(Value.self, from: Data(json.utf8)) }
    }

    @Test func `every report has its own bytes and comes back equal`() throws {
        let text = ConflictText(
            segments: [.common(["a", ""]), .conflict(target: ["\"b\""], source: [])], targetEndsWithoutNewline: true
        )
        try expect(ConflictReport.text(text), [
            #"{"text":{"segments":[{"common":["a",""]},{"conflict":{"source":[],"target":["\"b\""]}}],"#,
            #""sourceEndsWithoutNewline":false,"targetEndsWithoutNewline":true}}"#,
        ].joined())
        try expect(
            ConflictReport.headChanged(branch: "main", currentCommit: Self.commit),
            #"{"headChanged":{"branch":"main","currentCommit":"\#(Self.commit)"}}"#
        )
        try expect(
            ConflictReport.sourceChanged(branch: "a", currentCommit: Self.commit),
            #"{"sourceChanged":{"branch":"a","currentCommit":"\#(Self.commit)"}}"#
        )
        try expect(ConflictReport.problem(.unsupportedConflict), #"{"problem":"unsupportedConflict"}"#)
        try expect(ConflictChoice(path: Data([0x62, 0xFF]), side: .target), #"{"path":"Yv8=","side":"target"}"#)
        for text in ["{}", #"{"new":{}}"#, #"{"text":{"segments":[]}}"#] {
            #expect(throws: (any Error).self) { try JSONDecoder().decode(ConflictReport.self, from: Data(text.utf8)) }
        }
    }

    @Test func `a file is known by its bytes`() {
        #expect(ConflictFile(path: "açaí", kind: .contents).pathBytes == Data("açaí".utf8))
        #expect(ConflictFile(path: "a?", rawPath: Data([0x61, 0xFF]), kind: .contents).pathBytes == Data([0x61, 0xFF]))
        expectRefused(IntegrationOutcome.conflicts([ConflictFile(path: "a", kind: .contents), ConflictFile(path: "a", kind: .addedInBoth)]))
        // Equal for Swift, and two files for Git.
        let accents = [ConflictFile(path: "\u{E9}", kind: .contents), ConflictFile(path: "e\u{301}", kind: .contents)]
        #expect(throws: Never.self) { try JSONEncoder().encode(IntegrationOutcome.conflicts(accents)) }
    }

    @Test func `nothing beyond the limits goes from one side to the other`() throws {
        func files(_ count: Int) -> [ConflictFile] { (0..<count).map { ConflictFile(path: "f\($0)", kind: .contents) } }
        func choices(_ count: Int) -> ResolvedIntegration {
            ResolvedIntegration(plan: Self.plan, choices: files(count).map { ConflictChoice(path: $0.pathBytes, side: .target) })
        }
        #expect(throws: Never.self) { try JSONEncoder().encode(IntegrationOutcome.conflicts(files(200))) }
        #expect(throws: Never.self) { try JSONEncoder().encode(choices(200)) }
        let tooMany = (0...200).map { #"{"kind":"contents","path":"f\#($0)"}"# }.joined(separator: ",")
        expectRefused(IntegrationOutcome.conflicts(files(201)), #"{"conflicts":[\#(tooMany)]}"#)
        expectRefused(IntegrationOutcome.conflicts([]))
        let plan = String(decoding: try JSONEncoder().encode(Self.plan), as: UTF8.self)
        let same = Array(repeating: #"{"path":"YQ==","side":"target"}"#, count: 201).joined(separator: ",")
        expectRefused(choices(201), #"{"plan":\#(plan),"choices":[\#(same)]}"#)

        for path in [Data(), Data(repeating: 0x61, count: ConflictLimits.pathBytes + 1)] {
            let text = path.base64EncodedString()
            expectRefused(ConflictQuery(plan: Self.plan, path: path), #"{"plan":\#(plan),"path":"\#(text)"}"#)
            expectRefused(ConflictChoice(path: path, side: .source), #"{"path":"\#(text)","side":"source"}"#)
            expectRefused(ConflictFile(path: "a", rawPath: path, kind: .contents), #"{"path":"a","rawPath":"\#(text)","kind":"contents"}"#)
        }

        #expect(!ConflictText(segments: [.common(["a"])]).isWithinLimits)
        #expect(ConflictText(segments: [.conflict(target: [], source: [])]).isWithinLimits)
        let long = String(repeating: "a", count: ConflictLimits.textBytes / 2)
        #expect(ConflictText(segments: [.common([long]), .conflict(target: [long], source: [])]).isWithinLimits)
        expectRefused(ConflictText(segments: [.common([long]), .conflict(target: [long], source: ["a"])]))
        let lines = Array(repeating: "", count: ConflictLimits.versionLines)
        #expect(ConflictText(segments: [.common(lines), .conflict(target: lines, source: [])]).isWithinLimits)
        expectRefused(ConflictText(segments: [.common(lines), .conflict(target: lines, source: [""])]))
    }

    /// Every character takes two bytes, and every line is a part of its own.
    @Test func `the largest text and the largest set of choices fit in a frame`() throws {
        let line = String(repeating: "\"", count: ConflictLimits.textBytes / ConflictLimits.textLines)
        let segments = (0..<ConflictLimits.versionLines).flatMap { _ in
            [ConflictSegment.common([line]), .conflict(target: [line], source: [])]
        }
        let report = ConflictReport.text(ConflictText(segments: segments))
        let frame = try Message.encode(Result<ConflictReport, NexoError>.success(report), n: 9)
        #expect(frame.body.count < Frame.serviceToWindowLimit)
        #expect(try Message.readResponse(frame.body, as: ConflictReport.self) == report)

        let paths = (0..<ConflictLimits.files).map {
            Data(String(format: "%04d", $0).utf8) + Data(repeating: 0xFF, count: ConflictLimits.pathBytes - 4)
        }
        let resolved = ResolvedIntegration(plan: Self.plan, choices: paths.map { ConflictChoice(path: $0, side: .source) })
        #expect(try Message.encode(.finishIntegration(resolved), n: 9).body.count < Frame.windowToServiceLimit / 2)
        let outcome = IntegrationOutcome.conflicts(paths.map {
            ConflictFile(path: String(decoding: $0, as: UTF8.self), rawPath: $0, kind: .contents)
        })
        #expect(try Message.encode(Result<IntegrationOutcome, NexoError>.success(outcome), n: 9).body.count < Frame.serviceToWindowLimit)
    }

    @Test func `a request beyond the limits is one that the service does not know`() throws {
        let body = Data(#"{"n":3,"body":{"readConflict":{"query":{"path":"","plan":{}}}}}"#.utf8)
        let call = try Message.readCall(body)
        #expect(call.n == 3 && call.request == nil)
    }
}
