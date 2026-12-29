import Foundation
@testable import NexoProtocol
import Testing

@Suite struct WorktreeIntegrationProtocolTests {
    private static let commit = String(repeating: "a1", count: 20)

    private func encoded(_ outcome: IntegrationOutcome) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(outcome), as: UTF8.self)
    }

    @Test func `every outcome has its own bytes and comes back equal`() throws {
        let result = MergeResult(sourceBranch: "feat/a", targetBranch: "main", commit: Self.commit, wasFastForward: false)
        let outcomes: [(IntegrationOutcome, String)] = [
            (.merged(result), #"{"merged":{"commit":"\#(Self.commit)","sourceBranch":"feat/a","targetBranch":"main","wasFastForward":false}}"#),
            (.headChanged(branch: "main", currentCommit: Self.commit), #"{"headChanged":{"branch":"main","currentCommit":"\#(Self.commit)"}}"#),
            (.sourceChanged(branch: "feat/a", currentCommit: Self.commit), #"{"sourceChanged":{"branch":"feat/a","currentCommit":"\#(Self.commit)"}}"#),
            (.problem(.unsupportedConflict), #"{"problem":"unsupportedConflict"}"#),
            (
                .conflicts([ConflictFile(path: "src/a.txt", kind: .contents), ConflictFile(path: "b?", rawPath: Data([0x62, 0xFF]), kind: .deletedInSource)]),
                #"{"conflicts":[{"kind":"contents","path":"src/a.txt"},{"kind":"deletedInSource","path":"b?","rawPath":"Yv8="}]}"#
            ),
        ]
        for (outcome, text) in outcomes {
            #expect(try encoded(outcome) == text)
            #expect(try JSONDecoder().decode(IntegrationOutcome.self, from: Data(text.utf8)) == outcome)
        }
        for problem in IntegrationProblem.allCases {
            let data = Data(try encoded(.problem(problem)).utf8)
            #expect(try JSONDecoder().decode(IntegrationOutcome.self, from: data) == .problem(problem))
        }
    }

    @Test(arguments: [#"{"conflicts":{}}"#, #"{"conflicts":[]}"#, #"{"problem":"hasConflicts"}"#, #"{"problem":"new"}"#, #"{"headChanged":{"branch":"main"}}"#, "{}"])
    func `an outcome that this version does not know is an error`(text: String) {
        #expect(throws: (any Error).self) { try JSONDecoder().decode(IntegrationOutcome.self, from: Data(text.utf8)) }
    }
}
