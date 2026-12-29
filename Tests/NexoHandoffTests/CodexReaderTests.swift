import Foundation
@testable import NexoHandoff
import Testing

@Suite struct CodexReaderTests {
    @Test func `extracts only userMessage and agentMessage and never leaks tool output, diffs, reasoning, or system blocks`() throws {
        let canaries = [
            "CANARY_CODEX_CMD_OUTPUT_301",
            "CANARY_CODEX_FILE_DIFF_302",
            "CANARY_CODEX_REASONING_303",
            "CANARY_CODEX_FUNC_OUTPUT_304",
            "CANARY_CODEX_MCP_RESULT_305",
            "CANARY_CODEX_HOOK_PROMPT_306",
            "CANARY_CODEX_PLAN_307",
            "CANARY_CODEX_SYSTEM_ENV_308",
        ]

        let payload = """
        {
          "data": [
            {
              "id": "turn-1",
              "status": "completed",
              "itemsView": "full",
              "startedAt": 1767031200,
              "completedAt": 1767031215,
              "items": [
                {
                  "type": "userMessage",
                  "id": "item-u1",
                  "content": [
                    {
                      "type": "text",
                      "text": "<environment_context>CANARY_CODEX_SYSTEM_ENV_308</environment_context>\\nImplement retry backoff for socket reconnect."
                    },
                    {
                      "type": "localImage",
                      "path": "/tmp/mock.png"
                    }
                  ]
                },
                {
                  "type": "hookPrompt",
                  "id": "item-h1",
                  "fragments": [{"text": "CANARY_CODEX_HOOK_PROMPT_306"}]
                },
                {
                  "type": "reasoning",
                  "id": "item-r1",
                  "summary": ["CANARY_CODEX_REASONING_303"],
                  "content": ["CANARY_CODEX_REASONING_303"]
                },
                {
                  "type": "commandExecution",
                  "id": "item-c1",
                  "command": "swift test",
                  "commandActions": [],
                  "cwd": "/workspace/demo",
                  "status": "completed",
                  "aggregatedOutput": "CANARY_CODEX_CMD_OUTPUT_301"
                },
                {
                  "type": "fileChange",
                  "id": "item-f1",
                  "status": "completed",
                  "changes": [
                    {
                      "path": "Sources/Socket.swift",
                      "kind": {"type": "update"},
                      "diff": "+CANARY_CODEX_FILE_DIFF_302"
                    }
                  ]
                },
                {
                  "type": "functionCallOutput",
                  "id": "item-fo1",
                  "name": "read",
                  "output": "CANARY_CODEX_FUNC_OUTPUT_304"
                },
                {
                  "type": "mcpToolCall",
                  "id": "item-m1",
                  "server": "nexo",
                  "tool": "inspect",
                  "arguments": {},
                  "status": "completed",
                  "result": {"content": [{"type": "text", "text": "CANARY_CODEX_MCP_RESULT_305"}]}
                },
                {
                  "type": "plan",
                  "id": "item-p1",
                  "text": "CANARY_CODEX_PLAN_307"
                },
                {
                  "type": "agentMessage",
                  "id": "item-a1",
                  "phase": "final_answer",
                  "text": "Added exponential backoff capped at 5 seconds."
                }
              ]
            }
          ],
          "nextCursor": "opaque-page-2"
        }
        """

        let conversation = try ConversationReader.codex(turns: Data(payload.utf8))
        #expect(conversation.ignoredKinds.isEmpty)
        #expect(conversation.entries.count == 2)
        #expect(conversation.entries[0].speaker == .person)
        #expect(conversation.entries[0].text == "Implement retry backoff for socket reconnect.")
        #expect(conversation.entries[0].date == Date(timeIntervalSince1970: 1_767_031_200))
        #expect(conversation.entries[1].speaker == .agent)
        #expect(conversation.entries[1].text == "Added exponential backoff capped at 5 seconds.")
        #expect(conversation.entries[1].date == Date(timeIntervalSince1970: 1_767_031_215))

        let page = try #require(HandoffText.page(
            sources: [HandoffSource(agentName: "Codex", conversation: conversation)],
            branch: "feat/backoff",
            files: [],
            after: nil,
            limit: 8_192
        ))

        let combined = conversation.entries.map(\.text).joined(separator: "\n") + "\n" + page.text
        for canary in canaries {
            #expect(!combined.contains(canary), "Canary leaked: \(canary)")
        }
    }

    @Test func `records unknown item and user input types in ignoredKinds`() throws {
        let payload = """
        {
          "data": [
            {
              "id": "turn-1",
              "status": "completed",
              "items": [
                {
                  "type": "userMessage",
                  "id": "u1",
                  "content": [
                    {"type": "text", "text": "Keep going"},
                    {"type": "futureAttachment", "id": "att-1"}
                  ]
                },
                {
                  "type": "futureTimelineWidget",
                  "id": "w1",
                  "value": 42
                },
                {
                  "type": "agentMessage",
                  "id": "a1",
                  "text": "Continuing."
                }
              ]
            }
          ]
        }
        """

        let conversation = try ConversationReader.codex(turns: Data(payload.utf8))
        #expect(conversation.entries.map(\.text) == ["Keep going", "Continuing."])
        #expect(conversation.ignoredKinds == ["futureAttachment", "futureTimelineWidget"])
    }

    @Test func `fails with truncated when itemsView is summary or notLoaded`() {
        for view in ["summary", "notLoaded"] {
            let payload = """
            {
              "data": [
                {
                  "id": "turn-1",
                  "status": "completed",
                  "itemsView": "\(view)",
                  "items": []
                }
              ]
            }
            """
            #expect(throws: ConversationFailure.truncated) {
                try ConversationReader.codex(turns: Data(payload.utf8))
            }
        }
    }

    @Test func `fails with unknownFormat on missing required fields or malformed JSON`() {
        let cases = [
            "not json",
            "{}",
            #"{"data":[{"status":"completed","items":[]}]}"#,
            #"{"data":[{"id":"t1","items":[]}]}"#,
            #"{"data":[{"id":"t1","status":"completed"}]}"#,
            #"{"data":[{"id":"t1","status":"completed","items":[{"id":"i1"}]}]}"#,
            #"{"data":[{"id":"t1","status":"completed","items":[{"type":"userMessage","id":"i1"}]}]}"#,
            #"{"data":[{"id":"t1","status":"completed","items":[{"type":"userMessage","id":"i1","content":[{"type":"text"}]}]}]}"#,
            #"{"data":[{"id":"t1","status":"completed","items":[{"type":"agentMessage","id":"i1"}]}]}"#,
        ]

        for payload in cases {
            #expect(throws: ConversationFailure.unknownFormat) {
                try ConversationReader.codex(turns: Data(payload.utf8))
            }
        }
    }

    @Test func `fails with tooLarge when payload exceeds limit`() {
        let payload = Data(#"{"data":[]}"#.utf8)
        #expect(throws: ConversationFailure.tooLarge) {
            try ConversationReader.codex(turns: payload, maxBytes: 4)
        }
    }
}
