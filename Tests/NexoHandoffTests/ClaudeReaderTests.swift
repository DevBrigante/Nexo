import Foundation
@testable import NexoHandoff
import Testing

@Suite struct ClaudeReaderTests {
    @Test func `excludes command output, file contents, reasoning, and system text everywhere`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let canaries = [
            "CANARY_CMD_STDOUT_901",
            "CANARY_FILE_CONTENT_902",
            "CANARY_MODEL_THINKING_903",
            "CANARY_API_BLOB_SYSTEM_904",
            "CANARY_META_SYSTEM_905",
            "CANARY_SIDECHAIN_SECRET_906",
            "CANARY_INLINE_SYSTEM_REMINDER_907",
            "CANARY_LOCAL_CMD_OUT_908",
            "CANARY_TASK_NOTIFICATION_909",
            "CANARY_TOOL_USE_INPUT_910",
        ]

        let lines = [
            #"{"type":"api-request-blob","sessionId":"s1","hash":"h1","message":{"system":"CANARY_API_BLOB_SYSTEM_904"}}"#,
            #"{"type":"user","uuid":"u0","parentUuid":null,"isMeta":true,"version":"2.1.999","message":{"role":"user","content":"CANARY_META_SYSTEM_905"}}"#,
            #"{"type":"user","uuid":"u1","parentUuid":"u0","isSidechain":false,"version":"2.1.999","timestamp":"2026-12-29T18:00:00.500Z","message":{"role":"user","content":"<system-reminder>CANARY_INLINE_SYSTEM_REMINDER_907</system-reminder>\nRefactor the cache key builder.\n<local-command-stdout>CANARY_LOCAL_CMD_OUT_908</local-command-stdout>"}}"#,
            #"{"type":"user","uuid":"u-side","parentUuid":"u1","isSidechain":true,"message":{"role":"user","content":"CANARY_SIDECHAIN_SECRET_906"}}"#,
            #"{"type":"attachment","uuid":"att1","parentUuid":"u1","isSidechain":false,"attachment":{"type":"hook"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"att1","isSidechain":false,"timestamp":"2026-12-29T18:00:05Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"CANARY_MODEL_THINKING_903"},{"type":"text","text":"I updated the cache key builder to normalize paths."},{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"Sources/Cache.swift","new_string":"CANARY_TOOL_USE_INPUT_910"}}]}}"#,
            #"{"type":"user","uuid":"u-tool","parentUuid":"a1","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"CANARY_CMD_STDOUT_901\nCANARY_FILE_CONTENT_902"}]}}"#,
            #"{"type":"user","uuid":"u-hook","parentUuid":"u-tool","isSidechain":false,"message":{"role":"user","content":"<task-notification><summary>CANARY_TASK_NOTIFICATION_909</summary></task-notification>"}}"#,
            #"{"type":"system","uuid":"sys1","parentUuid":"u-hook","subtype":"turn_duration","isMeta":false}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"sys1","isSidechain":false,"message":{"role":"assistant","content":[{"type":"redacted_thinking","data":"opaque"},{"type":"text","text":"All unit tests are green now."}]}}"#,
            #"{"type":"last-prompt","sessionId":"s1","leafUuid":"a2"}"#,
        ]

        let file = try fixture.writeJSONLines("claude.jsonl", lines: lines)
        let conversation = try ConversationReader.claude(file)

        #expect(conversation.cliVersion == "2.1.999")
        #expect(conversation.ignoredKinds.isEmpty)
        #expect(conversation.entries.count == 3)
        #expect(conversation.entries[0].speaker == .person)
        #expect(conversation.entries[0].text == "Refactor the cache key builder.")
        #expect(conversation.entries[0].date != nil)
        #expect(conversation.entries[1].speaker == .agent)
        #expect(conversation.entries[1].text == "I updated the cache key builder to normalize paths.")
        #expect(conversation.entries[2].speaker == .agent)
        #expect(conversation.entries[2].text == "All unit tests are green now.")

        let page = try #require(HandoffText.page(
            sources: [HandoffSource(agentName: "Claude Code", conversation: conversation)],
            branch: "feat/cache-keys",
            files: [ChangedFile(path: "Sources/Cache.swift", isCommitted: false)],
            after: nil,
            limit: 8_192
        ))

        let combined = conversation.entries.map(\.text).joined(separator: "\n") + "\n" + page.text
        for canary in canaries {
            #expect(!combined.contains(canary), "Canary leaked: \(canary)")
        }
    }

    @Test func `follows live branch across rewind and compaction`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            // Shared prefix before rewind
            #"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"Step 1: use SQLite for local index."}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"SQLite schema drafted."}]}}"#,
            // Abandoned branch after rewind
            #"{"type":"user","uuid":"u2-old","parentUuid":"a1","message":{"role":"user","content":"ABANDONED_REWIND_REQUEST"}}"#,
            #"{"type":"assistant","uuid":"a2-old","parentUuid":"u2-old","message":{"role":"assistant","content":[{"type":"text","text":"ABANDONED_REWIND_REPLY"}]}}"#,
            #"{"type":"last-prompt","leafUuid":"a2-old"}"#,
            // Live branch resumed from a1
            #"{"type":"user","uuid":"u2-live","parentUuid":"a1","message":{"role":"user","content":"Step 2: add WAL mode before compaction."}}"#,
            #"{"type":"assistant","uuid":"a2-live","parentUuid":"u2-live","message":{"role":"assistant","content":[{"type":"text","text":"WAL mode enabled."}]}}"#,
            // Compaction boundary breaks parentUuid but keeps logicalParentUuid
            #"{"type":"system","uuid":"cb1","parentUuid":null,"logicalParentUuid":"a2-live","subtype":"compact_boundary"}"#,
            #"{"type":"user","uuid":"cs1","parentUuid":"cb1","isCompactSummary":true,"message":{"role":"user","content":"COMPACT_SUMMARY_SHOULD_NOT_APPEAR"}}"#,
            // Continuation after compaction
            #"{"type":"user","uuid":"u3","parentUuid":"cs1","message":{"role":"user","content":"Step 3: write migration tests."}}"#,
            #"{"type":"assistant","uuid":"a3","parentUuid":"u3","message":{"role":"assistant","content":[{"type":"text","text":"Migration tests added."}]}}"#,
            #"{"type":"last-prompt","leafUuid":"a3"}"#,
        ]

        let file = try fixture.writeJSONLines("branched-compacted.jsonl", lines: lines)
        let conversation = try ConversationReader.claude(file)

        #expect(conversation.entries.map(\.text) == [
            "Step 1: use SQLite for local index.",
            "SQLite schema drafted.",
            "Step 2: add WAL mode before compaction.",
            "WAL mode enabled.",
            "Step 3: write migration tests.",
            "Migration tests added.",
        ])
        let fullText = conversation.entries.map(\.text).joined(separator: "\n")
        #expect(!fullText.contains("ABANDONED_REWIND_REQUEST"))
        #expect(!fullText.contains("ABANDONED_REWIND_REPLY"))
        #expect(!fullText.contains("COMPACT_SUMMARY_SHOULD_NOT_APPEAR"))
    }

    @Test func `honors last-prompt leaf after rewind without a new message`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            #"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"Keep this prompt"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"Keep this reply"}]}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"a1","message":{"role":"user","content":"Rewound prompt"}}"#,
            #"{"type":"last-prompt","leafUuid":"a1"}"#,
        ]

        let file = try fixture.writeJSONLines("rewound-leaf.jsonl", lines: lines)
        let conversation = try ConversationReader.claude(file)
        #expect(conversation.entries.map(\.text) == ["Keep this prompt", "Keep this reply"])
    }

    @Test func `ignores half-written final line while CLI is still writing`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            #"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"Check parser state"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"Parser looks healthy."}]}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"a1","message":{"role":"user","content":"Still writ"#,
        ]

        let file = try fixture.writeJSONLines("partial-tail.jsonl", lines: lines, trailingNewline: false)
        let conversation = try ConversationReader.claude(file)
        #expect(conversation.entries.map(\.text) == ["Check parser state", "Parser looks healthy."])
    }

    @Test func `fails with unknownFormat on an invalid line in the middle`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            #"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"First"}}"#,
            #"{corrupted json in the middle"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"Second"}]}}"#,
        ]

        let file = try fixture.writeJSONLines("broken-middle.jsonl", lines: lines)
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(file)
        }
    }

    @Test func `records unknown record and content block types in ignoredKinds and continues`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            #"{"type":"future-telemetry-v9","sessionId":"s1","payload":{"n":1}}"#,
            #"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":[{"type":"text","text":"Keep working"},{"type":"audio_clip","id":"clip1"}]}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"citation_card","ref":"doc1"},{"type":"text","text":"Done"}]}}"#,
        ]

        let file = try fixture.writeJSONLines("unknown-kind.jsonl", lines: lines)
        let conversation = try ConversationReader.claude(file)

        #expect(conversation.entries.map(\.text) == ["Keep working", "Done"])
        #expect(conversation.ignoredKinds == ["future-telemetry-v9", "audio_clip", "citation_card"])
    }

    @Test func `fails with unknownFormat when required fields are missing`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let missingType = try fixture.writeJSONLines("no-type.jsonl", lines: [
            #"{"uuid":"u1","message":{"content":"hello"}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(missingType)
        }

        let missingMessage = try fixture.writeJSONLines("no-message.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(missingMessage)
        }

        let missingContent = try fixture.writeJSONLines("no-content.jsonl", lines: [
            #"{"type":"assistant","uuid":"a1","parentUuid":null,"message":{"role":"assistant"}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(missingContent)
        }

        let missingBlockText = try fixture.writeJSONLines("no-block-text.jsonl", lines: [
            #"{"type":"assistant","uuid":"a1","parentUuid":null,"message":{"content":[{"type":"text"}]}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(missingBlockText)
        }
    }

    @Test func `detects broken parent chain as truncated and cycle as unknownFormat`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let brokenParent = try fixture.writeJSONLines("broken-parent.jsonl", lines: [
            #"{"type":"user","uuid":"u2","parentUuid":"missing-u1","message":{"role":"user","content":"Orphan"}}"#,
        ])
        #expect(throws: ConversationFailure.truncated) {
            try ConversationReader.claude(brokenParent)
        }

        let cyclic = try fixture.writeJSONLines("cycle.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":"a1","message":{"role":"user","content":"Loop A"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"role":"assistant","content":[{"type":"text","text":"Loop B"}]}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(cyclic)
        }
    }

    @Test func `rejects symlink, directory, missing file, and oversized file`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let missing = fixture.directory.appendingPathComponent("does-not-exist.jsonl")
        #expect(throws: ConversationFailure.missing) {
            try ConversationReader.claude(missing)
        }

        let target = try fixture.writeJSONLines("real.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"message":{"role":"user","content":"Hi"}}"#,
        ])
        let symlink = try fixture.createSymlink("shortcut.jsonl", to: target)
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(symlink)
        }

        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(fixture.directory)
        }

        let huge = try fixture.createSparseFile("huge.jsonl", size: ConversationReader.maximumFileBytes + 1)
        #expect(throws: ConversationFailure.tooLarge) {
            try ConversationReader.claude(huge)
        }

        // Also exercise the chunked-read size limit on a small file.
        #expect(throws: ConversationFailure.tooLarge) {
            try ConversationReader.claude(target, maxBytes: 16)
        }
    }
}
