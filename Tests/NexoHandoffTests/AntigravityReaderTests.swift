#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
@testable import NexoHandoff
import Testing

@Suite struct AntigravityReaderTests {
    @Test func `extracts USER_REQUEST body, discards system wrappers, and never leaks command output, thinking, or tool calls`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let canaries = [
            "CANARY_AGY_TOOL_OUT_501",
            "CANARY_AGY_THINKING_502",
            "CANARY_AGY_TOOL_ARG_503",
            "CANARY_AGY_SYSTEM_504",
            "CANARY_AGY_CHECKPOINT_505",
            "CANARY_AGY_META_506",
            "CANARY_AGY_SETTINGS_507",
            "CANARY_AGY_T3_INST_508",
        ]

        let lines = [
            #"{"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","content":"CANARY_AGY_SYSTEM_504"}"#,
            #"{"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-30T00:07:06Z","content":"<USER_REQUEST>\n<t3_code_instructions>CANARY_AGY_T3_INST_508</t3_code_instructions>\nAdd checksum verification.\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nCANARY_AGY_META_506\n</ADDITIONAL_METADATA>\n<USER_SETTINGS_CHANGE>\nCANARY_AGY_SETTINGS_507\n</USER_SETTINGS_CHANGE>"}"#,
            #"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","thinking":"CANARY_AGY_THINKING_502","tool_calls":[{"name":"run_command","args":{"CommandLine":"CANARY_AGY_TOOL_ARG_503"}}]}"#,
            #"{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"content":"CANARY_AGY_TOOL_OUT_501","truncated_fields":["content"]}"#,
            #"{"step_index":4,"source":"SYSTEM","type":"CHECKPOINT","status":"DONE","content":"CANARY_AGY_CHECKPOINT_505"}"#,
            #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-30T00:07:10Z","thinking":"CANARY_AGY_THINKING_502","truncated_fields":["thinking"],"content":"Checksum verification is wired."}"#,
        ]

        let file = try fixture.writeJSONLines("transcript.jsonl", lines: lines)
        let conv = try ConversationReader.antigravity(file)

        #expect(conv.ignoredKinds.isEmpty)
        #expect(conv.omittedUncertainCount == 0)
        #expect(conv.entries.map(\.text) == [
            "Add checksum verification.",
            "Checksum verification is wired.",
        ])
        #expect(conv.entries[0].kind == .speech(.person))
        #expect(conv.entries[1].kind == .speech(.agent))

        let prepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Antigravity", kind: .antigravity(file: file))],
            branch: "feat/checksum",
            files: []
        )
        let page = try prepared.page(after: nil, limit: 8_192)
        let combined = conv.entries.map(\.text).joined(separator: "\n") + "\n" + page.text
        for canary in canaries {
            #expect(!combined.contains(canary), "Canary leaked: \(canary)")
        }
        #expect(!combined.contains("<USER_REQUEST>"))
        #expect(!combined.contains("</USER_REQUEST>"))
    }

    @Test func `handles real rewind pattern and ACTIVE-to-DONE planner updates while rejecting invalid repeated or backward indices`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        // Real rewind shape: step_index returns to 4 via a new USER_INPUT, discarding old 4 and 5,
        // and step 5 has ACTIVE then DONE update (only DONE is kept).
        let rewound = try fixture.writeJSONLines("rewind.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nFirst fruit: pineapple\n</USER_REQUEST>"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"pineapple"}"#,
            #"{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nSecond fruit: cashew\n</USER_REQUEST>"}"#,
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"cashew"}"#,
            #"{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nREWOUND_GUAVA_PROMPT\n</USER_REQUEST>"}"#,
            #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"REWOUND_GUAVA_REPLY"}"#,
            #"{"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nReplacement fruit: mango\n</USER_REQUEST>"}"#,
            #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"ACTIVE","content":"man"}"#,
            #"{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"mango"}"#,
        ])

        let conv = try ConversationReader.antigravity(rewound)
        #expect(conv.entries.map(\.text) == [
            "First fruit: pineapple",
            "pineapple",
            "Second fruit: cashew",
            "cashew",
            "Replacement fruit: mango",
            "mango",
        ])

        // Invalid: step_index goes backward via PLANNER_RESPONSE without a USER_INPUT rewind -> unknownFormat
        let badBackward = try fixture.writeJSONLines("bad-backward.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"Hi"}"#,
            #"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Two"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"One"}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.antigravity(badBackward)
        }

        // Invalid: duplicate DONE PLANNER_RESPONSE at the same step_index (not ACTIVE -> DONE) -> unknownFormat
        let dupDone = try fixture.writeJSONLines("dup-done.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"Hi"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"First"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Second"}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.antigravity(dupDone)
        }

        // Invalid: duplicate GENERIC at same step_index -> unknownFormat
        let dupGeneric = try fixture.writeJSONLines("dup-generic.jsonl", lines: [
            #"{"step_index":0,"source":"MODEL","type":"GENERIC","status":"DONE","content":"A"}"#,
            #"{"step_index":0,"source":"MODEL","type":"GENERIC","status":"DONE","content":"B"}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.antigravity(dupGeneric)
        }
    }

    @Test func `only accepts USER_EXPLICIT and MODEL origins and warns about any other source (G7)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let file = try fixture.writeJSONLines("origins.jsonl", lines: [
            #"{"step_index":0,"source":"MODEL","type":"USER_INPUT","status":"DONE","content":"MODEL_IMPERSONATING_USER"}"#,
            #"{"step_index":1,"source":"SYSTEM","type":"USER_INPUT","status":"DONE","content":"SYSTEM_IMPERSONATING_USER"}"#,
            #"{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\nReal user question\n</USER_REQUEST>"}"#,
            #"{"step_index":3,"source":"HOOK","type":"PLANNER_RESPONSE","status":"DONE","content":"HOOK_IMPERSONATING_MODEL"}"#,
            #"{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Real model reply"}"#,
        ])

        let conv = try ConversationReader.antigravity(file)
        #expect(conv.entries.map(\.text) == ["Real user question", "Real model reply"])
        #expect(conv.omittedUncertainCount == 3)

        let prepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Antigravity", kind: .antigravity(file: file))],
            branch: nil,
            files: []
        )
        let page = try prepared.page(after: nil, limit: 8_192)
        #expect(page.text.contains("3 registro(s) de autoria incerta"))
        #expect(!page.text.contains("MODEL_IMPERSONATING_USER"))
        #expect(!page.text.contains("SYSTEM_IMPERSONATING_USER"))
        #expect(!page.text.contains("HOOK_IMPERSONATING_MODEL"))
    }

    @Test func `fails with truncated on truncated_fields content and enforces file safety checks`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let truncUser = try fixture.writeJSONLines("trunc-user.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"Cut","truncated_fields":["content"]}"#,
        ])
        #expect(throws: ConversationFailure.truncated) {
            try ConversationReader.antigravity(truncUser)
        }

        let truncReply = try fixture.writeJSONLines("trunc-reply.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"Ask"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"Cut","truncated_fields":["content"]}"#,
        ])
        #expect(throws: ConversationFailure.truncated) {
            try ConversationReader.antigravity(truncReply)
        }

        let partial = try fixture.writeJSONLines("partial.jsonl", lines: [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"Keep"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","content":"Half"#,
        ], trailingNewline: false)
        let partialConv = try ConversationReader.antigravity(partial)
        #expect(partialConv.entries.map(\.text) == ["Keep"])

        let link = try fixture.createSymlink("link.jsonl", to: partial)
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.antigravity(link)
        }

        let fifo = try fixture.createFIFO("pipe.jsonl")
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.antigravity(fifo)
        }

        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.antigravity(
                partial,
                textBudget: 1024,
                maxBytesRead: 1024,
                maxLineBytes: 1024,
                expectedUID: geteuid() &+ 1
            )
        }
    }
}
