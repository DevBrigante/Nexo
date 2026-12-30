#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
@testable import NexoHandoff
import Testing

@Suite struct AntigravityReaderTests {
    @Test func `requires outer USER_REQUEST, preserves cited closing tags inside, handles tool ACTIVE-to-DONE, and warns on non-DONE speech (Bloqueador 5)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let file = try fixture.writeJSONLines("agy.jsonl", lines: [
            // Missing <USER_REQUEST>: MUST be omitted with notice (no fallback!)
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"PLAIN_WITHOUT_USER_REQUEST"}"#,
            // Outer <USER_REQUEST> containing a quoted </USER_REQUEST> inside user speech + attached media
            #"{"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nCite </USER_REQUEST> inside speech.\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nCANARY_META\n</ADDITIONAL_METADATA>","media":[{"mimeType":"image/png"}]}"#,
            // Non-speech step repeating on same step_index with WAITING/PENDING/GENERATING/DONE MUST NOT fail!
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"WAITING","content":"CANARY_TOOL_RUNNING"}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"GENERATING","content":"CANARY_TOOL_RUNNING"}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"CANARY_TOOL_DONE"}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"CANARY_TOOL_DONE"}"#,
            // Incomplete speech status != DONE (both PLANNER_RESPONSE and USER_INPUT) -> omitted WITH notice!
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","content":"CANARY_INCOMPLETE_SPEECH"}"#,
            #"{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"ACTIVE","content":"<USER_REQUEST>CANARY_INCOMPLETE_USER</USER_REQUEST>"}"#,
            // Valid rewind discarding step 5/6 and replacing with new 5/6 (including PLANNER PENDING -> DONE)
            #"{"step_index":5,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nOLD_REWOUND\n</USER_REQUEST>"}"#,
            #"{"step_index":6,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"OLD_REPLY"}"#,
            #"{"step_index":5,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nFinal prompt\n</USER_REQUEST>"}"#,
            #"{"step_index":6,"source":"MODEL","type":"PLANNER_RESPONSE","status":"PENDING","content":"Fin"}"#,
            #"{"step_index":6,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Final reply"}"#,
        ])

        let conv = try ConversationReader.antigravity(file)
        #expect(conv.omittedUncertainCount == 1)
        #expect(conv.incompleteStatusCount == 2)
        #expect(conv.entries.map(\.text) == [
            "Cite ‹/USER_REQUEST> inside speech.\n[A pessoa enviou uma imagem]",
            "Final prompt",
            "Final reply",
        ])

        let prepared = try HandoffText.prepare(sources: [HandoffSource(agentName: "Antigravity", kind: .antigravity(file: file))], branch: nil, files: [])
        let page = try prepared.page(after: nil, limit: 8_192)
        #expect(page.text.contains("fala(s) incompleta(s)"))
        #expect(page.text.contains("autoria incerta"))
        for canary in ["PLAIN_WITHOUT_USER_REQUEST", "CANARY_META", "CANARY_TOOL_RUNNING", "CANARY_TOOL_DONE", "CANARY_INCOMPLETE_SPEECH", "CANARY_INCOMPLETE_USER", "OLD_REWOUND", "OLD_REPLY"] {
            #expect(!page.text.contains(canary))
        }
    }

    @Test func `rejects invalid repeated or backward indices, warns on non-USER_EXPLICIT/MODEL origins, and declares left-out beginning`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let badBackward = try fixture.writeJSONLines("bad-back.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>Hi</USER_REQUEST>"}"#,
            #"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Two"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"One"}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) { try ConversationReader.antigravity(badBackward) }

        let dupDone = try fixture.writeJSONLines("dup-done.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>Hi</USER_REQUEST>"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"A"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"B"}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) { try ConversationReader.antigravity(dupDone) }

        let trunc = try fixture.writeJSONLines("trunc.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>Cut</USER_REQUEST>","truncated_fields":["content"]}"#,
        ])
        #expect(throws: ConversationFailure.truncated) { try ConversationReader.antigravity(trunc) }

        // Left-out beginning in Antigravity + non-human source notice + oversized line skipped
        var lines: [String] = []
        for i in 0..<8 {
            lines.append(#"{"step_index":\#(i),"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>Step \#(i) \#(String(repeating: "x", count: 80))</USER_REQUEST>"}"#)
        }
        lines.append(#"{"step_index":8,"source":"MODEL","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>IMPERSONATED</USER_REQUEST>"}"#)
        let longFile = try fixture.writeJSONLines("long-agy.jsonl", lines: lines)
        let partial = try ConversationReader.antigravity(longFile, speechBudget: 200)
        #expect(partial.hasOlderUnread)
        #expect(partial.omittedUncertainCount == 1)
        #expect(partial.entries.count < 8)
        #expect(!partial.entries.map(\.text).joined().contains("IMPERSONATED"))

        // File safety checks
        let link = try fixture.createSymlink("link.jsonl", to: longFile)
        #expect(throws: ConversationFailure.notRegularFile) { try ConversationReader.antigravity(link) }
        #expect(throws: ConversationFailure.notRegularFile) { try ConversationReader.antigravity(longFile, expectedUID: geteuid() &+ 1) }
    }
}
