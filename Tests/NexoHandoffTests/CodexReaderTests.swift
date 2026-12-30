import Foundation
@testable import NexoHandoff
import Testing

/// Thread-safe counter for verifying how many Codex pages were requested.
private final class FetchCounter: @unchecked Sendable {
    var requests: [CodexTurnsRequest] = []
}

@Suite struct CodexReaderTests {
    @Test func `fetches descending pages, stops when textBudget is met, and leaks no tool output, diffs, reasoning, or system wrappers`() throws {
        let canaries = [
            "CANARY_CODEX_CMD_301",
            "CANARY_CODEX_DIFF_302",
            "CANARY_CODEX_REASON_303",
            "CANARY_CODEX_FUNC_304",
            "CANARY_CODEX_MCP_305",
            "CANARY_CODEX_HOOK_306",
            "CANARY_CODEX_PLAN_307",
            "CANARY_CODEX_ENV_308",
            "CANARY_CODEX_SHELL_309",
            "CANARY_CODEX_SKILL_310",
        ]

        // Page 1 (newest turn, startedAt = 2000)
        let page1 = """
        {
          "data": [
            {
              "id": "turn-2",
              "status": "completed",
              "itemsView": "full",
              "startedAt": 1767032000,
              "completedAt": 1767032010,
              "items": [
                {
                  "type": "userMessage",
                  "id": "u2",
                  "content": [
                    {
                      "type": "text",
                      "text": "<environment_context>CANARY_CODEX_ENV_308</environment_context><user_shell_command>CANARY_CODEX_SHELL_309</user_shell_command><skill>CANARY_CODEX_SKILL_310</skill>\\nO manifesto abre <permissions> e nao fecha. Implemente backoff."
                    }
                  ]
                },
                {"type": "hookPrompt", "id": "h1", "fragments": [{"text": "CANARY_CODEX_HOOK_306"}]},
                {"type": "reasoning", "id": "r1", "summary": ["CANARY_CODEX_REASON_303"]},
                {"type": "commandExecution", "id": "c1", "command": "swift test", "commandActions": [], "cwd": "/tmp", "status": "completed", "aggregatedOutput": "CANARY_CODEX_CMD_301 \\ud83d"},
                {"type": "fileChange", "id": "f1", "status": "completed", "changes": [{"path": "A.swift", "kind": {"type": "update"}, "diff": "+CANARY_CODEX_DIFF_302"}]},
                {"type": "functionCallOutput", "id": "fo1", "name": "read", "output": "CANARY_CODEX_FUNC_304"},
                {"type": "mcpToolCall", "id": "m1", "server": "nexo", "tool": "x", "arguments": {}, "status": "completed", "result": "CANARY_CODEX_MCP_305"},
                {"type": "plan", "id": "p1", "text": "CANARY_CODEX_PLAN_307"},
                {"type": "agentMessage", "id": "a2", "text": "Backoff added with cap at 5s."}
              ]
            }
          ],
          "nextCursor": "codex-page-2"
        }
        """

        // Page 2 (older turn, startedAt = 1000)
        let page2 = """
        {
          "data": [
            {
              "id": "turn-1",
              "status": "completed",
              "itemsView": "full",
              "startedAt": 1767031000,
              "completedAt": 1767031015,
              "items": [
                {"type": "userMessage", "id": "u1", "content": [{"type": "text", "text": "Initial prompt"}]},
                {"type": "agentMessage", "id": "a1", "text": "Initial reply"}
              ]
            }
          ],
          "nextCursor": null
        }
        """

        let counter = FetchCounter()
        let fetcher: @Sendable (CodexTurnsRequest) throws -> Data = { req in
            counter.requests.append(req)
            switch req.cursor {
            case nil: return Data(page1.utf8)
            case "codex-page-2": return Data(page2.utf8)
            default: throw ConversationFailure.unknownFormat
            }
        }

        // Full budget fetches both pages and verifies descending contract.
        let full = try ConversationReader.codex(fetchPage: fetcher, textBudget: 64_000)
        #expect(counter.requests.count == 2)
        #expect(counter.requests[0] == CodexTurnsRequest(cursor: nil, sortDirection: .descending, itemsView: "full"))
        #expect(counter.requests[1] == CodexTurnsRequest(cursor: "codex-page-2", sortDirection: .descending, itemsView: "full"))
        #expect(!full.hasOlderUnread)
        #expect(full.entries.map(\.text) == [
            "Initial prompt",
            "Initial reply",
            "O manifesto abre ‹permissions> e nao fecha. Implemente backoff.",
            "Backoff added with cap at 5s.",
        ])

        for canary in canaries {
            for entry in full.entries {
                #expect(!entry.text.contains(canary), "Canary leaked: \(canary)")
            }
        }

        // Tight budget stops after page 1 without fetching page 2!
        let counterTight = FetchCounter()
        let tight = try ConversationReader.codex(
            fetchPage: { req in
                counterTight.requests.append(req)
                if req.cursor == nil { return Data(page1.utf8) }
                return Data(page2.utf8)
            },
            textBudget: 50
        )
        #expect(counterTight.requests.count == 1)
        #expect(tight.hasOlderUnread)
        #expect(tight.entries.count == 2)
    }

    @Test func `rejects ascending turn order, repeated nextCursor loops, summary itemsView, and missing fields (G5)`() {
        // Ascending order violates `sortDirection: desc`
        let ascendingPayload = """
        {
          "data": [
            {"id": "t1", "status": "completed", "startedAt": 1000, "items": []},
            {"id": "t2", "status": "completed", "startedAt": 2000, "items": []}
          ]
        }
        """
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.codex(fetchPage: { _ in Data(ascendingPayload.utf8) })
        }

        // Repeated nextCursor loop
        let loopPayload = #"{"data":[{"id":"t1","status":"completed","items":[]}],"nextCursor":"same"}"#
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.codex(fetchPage: { _ in Data(loopPayload.utf8) })
        }

        // Truncated itemsView
        for view in ["summary", "notLoaded"] {
            let truncated = #"{"data":[{"id":"t1","status":"completed","itemsView":"\#(view)","items":[]}]}"#
            #expect(throws: ConversationFailure.truncated) {
                try ConversationReader.codex(fetchPage: { _ in Data(truncated.utf8) })
            }
        }

        // Missing required fields / malformed JSON
        let badPayloads = [
            "not json",
            "{}",
            #"{"data":[{"status":"completed","items":[]}]}"#,
            #"{"data":[{"id":"t1","items":[]}]}"#,
            #"{"data":[{"id":"t1","status":"completed"}]}"#,
            #"{"data":[{"id":"t1","status":"completed","items":[{"id":"i1"}]}]}"#,
            #"{"data":[{"id":"t1","status":"completed","items":[{"type":"userMessage","id":"i1"}]}]}"#,
            #"{"data":[{"id":"t1","status":"completed","items":[{"type":"agentMessage","id":"i1"}]}]}"#,
        ]
        for bad in badPayloads {
            #expect(throws: ConversationFailure.unknownFormat) {
                try ConversationReader.codex(fetchPage: { _ in Data(bad.utf8) })
            }
        }

        // Fetcher error maps to `.fetchFailed`
        struct DummyError: Error {}
        #expect(throws: ConversationFailure.fetchFailed) {
            try ConversationReader.codex(fetchPage: { _ in throw DummyError() })
        }

        // Oversized page maps to `.tooLarge`
        #expect(throws: ConversationFailure.tooLarge) {
            try ConversationReader.codex(
                fetchPage: { _ in Data(#"{"data":[]}"#.utf8) },
                textBudget: 1024,
                maxPages: 10,
                maxPageBytes: 4
            )
        }
    }

    @Test func `records unknown Codex item and user input types in ignoredKinds`() throws {
        let payload = """
        {
          "data": [
            {
              "id": "t1",
              "status": "completed",
              "items": [
                {"type": "userMessage", "id": "u1", "content": [{"type": "text", "text": "Hi"}, {"type": "futureInput"}]},
                {"type": "futureWidget", "id": "w1"},
                {"type": "agentMessage", "id": "a1", "text": "Hello"}
              ]
            }
          ]
        }
        """
        let conv = try ConversationReader.codex(fetchPage: { _ in Data(payload.utf8) })
        #expect(conv.entries.map(\.text) == ["Hi", "Hello"])
        #expect(conv.ignoredKinds == ["futureInput", "futureWidget"])
    }
}
