import Foundation
@testable import NexoHandoff
import Testing

private final class CodexCounter: @unchecked Sendable {
    var cursors: [String?] = []
}

@Suite struct CodexReaderTests {
    @Test func `drops only whole measured system blocks, never cuts text mid-message, and supports image-only input (Bloqueador 6)`() throws {
        let page1 = """
        {
          "data": [
            {
              "id": "t2",
              "status": "completed",
              "itemsView": "full",
              "startedAt": 1767032000,
              "items": [
                {
                  "type": "userMessage",
                  "id": "u2",
                  "content": [
                    {"type": "text", "text": "<environment_context>\\nCANARY_ENV_WHOLE\\n</environment_context>"},
                    {"type": "text", "text": "<turn_aborted>CANARY_ABORT_WHOLE</turn_aborted>"},
                    {"type": "text", "text": "<instructions>Keep unmeasured whole tag</instructions>"},
                    {"type": "text", "text": "<permissions>Keep permissions tag</permissions>"},
                    {"type": "text", "text": "<environment_context>cited</environment_context>\\nKeep text after tag too."},
                    {"type": "text", "text": "O manifesto abre <permissions> e nao fecha."},
                    {"type": "image", "url": "https://example.invalid/shot.png"}
                  ]
                },
                {"type": "reasoning", "id": "r1", "summary": ["CANARY_REASON"]},
                {"type": "commandExecution", "id": "c1", "command": "ls", "commandActions": [], "cwd": "/tmp", "status": "completed", "aggregatedOutput": "CANARY_CMD \\ud83d"},
                {"type": "fileChange", "id": "f1", "status": "completed", "changes": [{"path": "A.swift", "diff": "CANARY_DIFF"}]},
                {"type": "agentMessage", "id": "a2", "text": "Reply 2."}
              ]
            }
          ],
          "nextCursor": "p2"
        }
        """

        let page2 = """
        {
          "data": [
            {
              "id": "t1",
              "status": "completed",
              "itemsView": "full",
              "startedAt": 1767031000,
              "items": [
                {"type": "userMessage", "id": "u1", "content": [{"type": "localImage", "path": "/tmp/img.png"}]},
                {"type": "agentMessage", "id": "a1", "text": "Reply 1."}
              ]
            }
          ],
          "nextCursor": null
        }
        """

        let counter = CodexCounter()
        let conv = try ConversationReader.codex(fetchPage: { req in
            counter.cursors.append(req.cursor)
            return Data((req.cursor == nil ? page1 : page2).utf8)
        })

        #expect(counter.cursors == [nil, "p2"])
        #expect(!conv.hasOlderUnread)
        #expect(conv.omittedUncertainCount == 2)
        #expect(conv.entries.map(\.text) == [
            "[A pessoa enviou uma imagem]",
            "Reply 1.",
            "‹instructions>Keep unmeasured whole tag‹/instructions>\n\n‹permissions>Keep permissions tag‹/permissions>\n\n‹environment_context>cited‹/environment_context>\nKeep text after tag too.\n\nO manifesto abre ‹permissions> e nao fecha.\n[A pessoa enviou uma imagem]",
            "Reply 2.",
        ])
        let all = conv.entries.map(\.text).joined(separator: "\n")
        for canary in ["CANARY_ENV_WHOLE", "CANARY_ABORT_WHOLE", "CANARY_REASON", "CANARY_CMD", "CANARY_DIFF"] {
            #expect(!all.contains(canary))
        }

        // Verify omitted system blocks surface as a notice in prepared handoff text.
        let prepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Codex", kind: .codex(fetchPage: { req in
                Data((req.cursor == nil ? page1 : page2).utf8)
            }))],
            branch: nil, files: []
        )
        let pageText = try prepared.page(after: nil, limit: 8_192).text
        #expect(pageText.contains("autoria incerta"))

        // Tight budget stops after page 1 without fetching page 2.
        let tightCounter = CodexCounter()
        let tight = try ConversationReader.codex(
            fetchPage: { req in
                tightCounter.cursors.append(req.cursor)
                return Data((req.cursor == nil ? page1 : page2).utf8)
            },
            speechBudget: 40
        )
        #expect(tightCounter.cursors == [nil])
        #expect(tight.hasOlderUnread)

        // maxCodexPages ceiling stops fetching and marks hasOlderUnread.
        var pageLimits = HandoffLimits.standard
        pageLimits.maxCodexPages = 2
        let pageCounter = CodexCounter()
        let capped = try ConversationReader.codex(
            fetchPage: { req in
                let idx = pageCounter.cursors.count
                pageCounter.cursors.append(req.cursor)
                let body = #"{"data":[{"id":"t\#(idx)","status":"completed","itemsView":"full","items":[{"type":"agentMessage","id":"a\#(idx)","text":"M\#(idx)"}]}],"nextCursor":"c\#(idx + 1)"}"#
                return Data(body.utf8)
            },
            limits: pageLimits
        )
        #expect(pageCounter.cursors == [nil, "c1"])
        #expect(capped.hasOlderUnread)
        #expect(capped.entries.map(\.text) == ["M1", "M0"])
    }

    @Test func `rejects ascending order, cursor loops, truncated itemsView, malformed payloads, and fetcher errors`() {
        let asc = #"{"data":[{"id":"t1","status":"completed","startedAt":1000,"items":[]},{"id":"t2","status":"completed","startedAt":2000,"items":[]}]}"#
        #expect(throws: ConversationFailure.unknownFormat) { try ConversationReader.codex(fetchPage: { _ in Data(asc.utf8) }) }

        let loop = #"{"data":[{"id":"t1","status":"completed","items":[]}],"nextCursor":"same"}"#
        #expect(throws: ConversationFailure.unknownFormat) { try ConversationReader.codex(fetchPage: { _ in Data(loop.utf8) }) }

        for view in ["summary", "notLoaded"] {
            let t = #"{"data":[{"id":"t1","status":"completed","itemsView":"\#(view)","items":[]}]}"#
            #expect(throws: ConversationFailure.truncated) { try ConversationReader.codex(fetchPage: { _ in Data(t.utf8) }) }
        }

        for bad in ["not json", "{}", #"{"data":[{"status":"completed","items":[]}]}"#, #"{"data":[{"id":"t1","status":"completed","items":[{"type":"agentMessage","id":"a1"}]}]}"#] {
            #expect(throws: ConversationFailure.unknownFormat) { try ConversationReader.codex(fetchPage: { _ in Data(bad.utf8) }) }
        }

        struct Boom: Error {}
        #expect(throws: ConversationFailure.fetchFailed) { try ConversationReader.codex(fetchPage: { _ in throw Boom() }) }
    }
}
