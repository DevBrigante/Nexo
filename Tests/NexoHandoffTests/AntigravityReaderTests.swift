import Foundation
@testable import NexoHandoff
import Testing

@Suite struct AntigravityReaderTests {
    @Test func `extracts only person input and planner response and never leaks command output, files, reasoning, or system text`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let canaries = [
            "CANARY_AGY_TOOL_OUTPUT_501",
            "CANARY_AGY_FILE_BODY_502",
            "CANARY_AGY_THINKING_503",
            "CANARY_AGY_TOOL_CALL_ARG_504",
            "CANARY_AGY_SYSTEM_MSG_505",
            "CANARY_AGY_CHECKPOINT_506",
            "CANARY_AGY_INLINE_REMINDER_507",
        ]

        let lines = [
            #"{"type":"SYSTEM_MESSAGE","step_index":0,"source":"SYSTEM","status":"DONE","created_at":"2026-12-29T19:00:00Z","content":"CANARY_AGY_SYSTEM_MSG_505"}"#,
            #"{"type":"USER_INPUT","step_index":1,"source":"USER_EXPLICIT","status":"DONE","created_at":"2026-12-29T19:00:01Z","content":"<system-reminder>CANARY_AGY_INLINE_REMINDER_507</system-reminder>\nAdd checksum verification to restore points."}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":2,"source":"MODEL","status":"DONE","created_at":"2026-12-29T19:00:02Z","thinking":"CANARY_AGY_THINKING_503","tool_calls":[{"name":"run_command","args":{"CommandLine":"CANARY_AGY_TOOL_CALL_ARG_504"}}]}"#,
            #"{"type":"GENERIC","step_index":3,"source":"MODEL","status":"DONE","created_at":"2026-12-29T19:00:03Z","exit_code":0,"content":"CANARY_AGY_TOOL_OUTPUT_501\nCANARY_AGY_FILE_BODY_502","truncated_fields":["content"]}"#,
            #"{"type":"CHECKPOINT","step_index":4,"source":"SYSTEM","status":"DONE","created_at":"2026-12-29T19:00:04Z","content":"CANARY_AGY_CHECKPOINT_506"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":5,"source":"MODEL","status":"DONE","created_at":"2026-12-29T19:00:05Z","thinking":"CANARY_AGY_THINKING_503","truncated_fields":["thinking"],"content":"Checksum verification is wired into RestorePoints."}"#,
        ]

        let file = try fixture.writeJSONLines("transcript.jsonl", lines: lines)
        let conversation = try ConversationReader.antigravity(file)

        #expect(conversation.ignoredKinds.isEmpty)
        #expect(conversation.entries.count == 2)
        #expect(conversation.entries[0].speaker == .person)
        #expect(conversation.entries[0].text == "Add checksum verification to restore points.")
        #expect(conversation.entries[0].date != nil)
        #expect(conversation.entries[1].speaker == .agent)
        #expect(conversation.entries[1].text == "Checksum verification is wired into RestorePoints.")

        let page = try #require(HandoffText.page(
            sources: [HandoffSource(agentName: "Antigravity", conversation: conversation)],
            branch: "feat/checksum",
            files: [],
            after: nil,
            limit: 8_192
        ))

        let combined = conversation.entries.map(\.text).joined(separator: "\n") + "\n" + page.text
        for canary in canaries {
            #expect(!combined.contains(canary), "Canary leaked: \(canary)")
        }
    }

    @Test func `fails with truncated when USER_INPUT or PLANNER_RESPONSE content is marked truncated`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let truncatedUser = try fixture.writeJSONLines("trunc-user.jsonl", lines: [
            #"{"type":"USER_INPUT","step_index":0,"source":"USER_EXPLICIT","status":"DONE","content":"Cut prompt","truncated_fields":["content"]}"#,
        ])
        #expect(throws: ConversationFailure.truncated) {
            try ConversationReader.antigravity(truncatedUser)
        }

        let truncatedReply = try fixture.writeJSONLines("trunc-reply.jsonl", lines: [
            #"{"type":"USER_INPUT","step_index":0,"source":"USER_EXPLICIT","status":"DONE","content":"Ask"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":1,"source":"MODEL","status":"DONE","content":"Cut reply","truncated_fields":["content"]}"#,
        ])
        #expect(throws: ConversationFailure.truncated) {
            try ConversationReader.antigravity(truncatedReply)
        }
    }

    @Test func `handles half-written tail, broken middle line, unknown kind, missing fields, symlink, and oversized file`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let partialTail = try fixture.writeJSONLines("partial.jsonl", lines: [
            #"{"type":"USER_INPUT","step_index":0,"content":"First question"}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Half writ"#,
        ], trailingNewline: false)
        let partialConv = try ConversationReader.antigravity(partialTail)
        #expect(partialConv.entries.map(\.text) == ["First question"])

        let brokenMiddle = try fixture.writeJSONLines("broken.jsonl", lines: [
            #"{"type":"USER_INPUT","step_index":0,"content":"First"}"#,
            #"not-json-line"#,
            #"{"type":"PLANNER_RESPONSE","step_index":1,"content":"Second"}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.antigravity(brokenMiddle)
        }

        let unknownType = try fixture.writeJSONLines("unknown.jsonl", lines: [
            #"{"type":"USER_INPUT","step_index":0,"content":"Keep"}"#,
            #"{"type":"FUTURE_ARTIFACT_EVENT","step_index":1,"payload":{}}"#,
            #"{"type":"PLANNER_RESPONSE","step_index":2,"content":"Kept"}"#,
        ])
        let unknownConv = try ConversationReader.antigravity(unknownType)
        #expect(unknownConv.entries.map(\.text) == ["Keep", "Kept"])
        #expect(unknownConv.ignoredKinds == ["FUTURE_ARTIFACT_EVENT"])

        let missingField = try fixture.writeJSONLines("missing.jsonl", lines: [
            #"{"type":"USER_INPUT","step_index":0}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.antigravity(missingField)
        }

        let symlink = try fixture.createSymlink("link.jsonl", to: unknownType)
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.antigravity(symlink)
        }

        let huge = try fixture.createSparseFile("huge-agy.jsonl", size: ConversationReader.maximumFileBytes + 1)
        #expect(throws: ConversationFailure.tooLarge) {
            try ConversationReader.antigravity(huge)
        }
    }
}
