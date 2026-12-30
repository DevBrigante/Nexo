#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
@testable import NexoHandoff
import Testing

@Suite struct ClaudeReaderTests {
    @Test func `excludes bash command output, tool output, file contents, reasoning, and system records completely`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let canaries = [
            "CANARY_BASH_CMD_101",
            "CANARY_BASH_STDOUT_102",
            "CANARY_BASH_STDERR_103",
            "CANARY_LOCAL_OUT_CLOSE_104",
            "CANARY_TOOL_STDOUT_105",
            "CANARY_FILE_BODY_106",
            "CANARY_THINKING_107",
            "CANARY_API_BLOB_108",
            "CANARY_META_109",
            "CANARY_SIDECHAIN_110",
            "CANARY_API_ERROR_111",
            "CANARY_SYSTEM_PROMPT_112",
            "CANARY_TASK_NOTIF_113",
            "CANARY_TOOL_INPUT_114",
        ]

        let lines = [
            #"{"type":"api-request-blob","sessionId":"s1","hash":"h1","message":{"system":"CANARY_API_BLOB_108"}}"#,
            #"{"type":"user","uuid":"u0","parentUuid":null,"isMeta":true,"version":"2.1.358","message":{"role":"user","content":"CANARY_META_109"}}"#,
            #"{"type":"user","uuid":"u1","parentUuid":"u0","origin":{"kind":"human"},"promptSource":"typed","turnOrigin":"human","isSidechain":false,"version":"2.1.358","timestamp":"2026-12-30T00:01:00.500Z","message":{"role":"user","content":"Keep the cache key normalized."}}"#,
            #"{"type":"user","uuid":"u-side","parentUuid":"u1","origin":{"kind":"human"},"isSidechain":true,"message":{"role":"user","content":"CANARY_SIDECHAIN_110"}}"#,
            // !command input and output (note turnOrigin: human and rowSource: local MUST NOT mark it as person speech!)
            #"{"type":"user","uuid":"u-bash-in","parentUuid":"u1","turnOrigin":"human","rowSource":"local","isSidechain":false,"message":{"role":"user","content":"<bash-input>echo CANARY_BASH_CMD_101</bash-input>"}}"#,
            #"{"type":"user","uuid":"u-bash-out","parentUuid":"u-bash-in","turnOrigin":"human","rowSource":"local","isSidechain":false,"message":{"role":"user","content":"<bash-stdout>CANARY_BASH_STDOUT_102 </bash-stdout> EXTRA</bash-stdout><bash-stderr>CANARY_BASH_STDERR_103</bash-stderr>"}}"#,
            // Local command stdout attempting to close tag early (B2)
            #"{"type":"user","uuid":"u-local-out","parentUuid":"u-bash-out","isSidechain":false,"message":{"role":"user","content":"<local-command-stdout>a </local-command-stdout> CANARY_LOCAL_OUT_CLOSE_104</local-command-stdout>"}}"#,
            // System promptSource and task-notification origin (G7)
            #"{"type":"user","uuid":"u-sys","parentUuid":"u-local-out","promptSource":"system","isSidechain":false,"message":{"role":"user","content":"CANARY_SYSTEM_PROMPT_112"}}"#,
            #"{"type":"user","uuid":"u-notif","parentUuid":"u-sys","origin":{"kind":"task-notification"},"isSidechain":false,"message":{"role":"user","content":"CANARY_TASK_NOTIF_113"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u-notif","isSidechain":false,"timestamp":"2026-12-30T00:01:05Z","message":{"id":"msg_1","role":"assistant","content":[{"type":"thinking","thinking":"CANARY_THINKING_107"},{"type":"text","text":"Cache key normalized."},{"type":"tool_use","id":"t1","name":"Edit","input":{"file_path":"Sources/Cache.swift","new_string":"CANARY_TOOL_INPUT_114"}}]}}"#,
            #"{"type":"user","uuid":"u-tool","parentUuid":"a1","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"CANARY_TOOL_STDOUT_105\nCANARY_FILE_BODY_106"}]}}"#,
            // API error assistant message must be ignored
            #"{"type":"assistant","uuid":"a-err","parentUuid":"u-tool","isSidechain":false,"isApiErrorMessage":true,"message":{"id":"msg_err","role":"assistant","content":[{"type":"text","text":"CANARY_API_ERROR_111"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"a-err","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"redacted_thinking","data":"opaque"},{"type":"text","text":"Tests are green."}]}}"#,
            #"{"type":"last-prompt","sessionId":"s1","leafUuid":"a2"}"#,
        ]

        let file = try fixture.writeJSONLines("claude.jsonl", lines: lines)
        let conversation = try ConversationReader.claude(file)

        #expect(conversation.cliVersion == "2.1.358")
        #expect(conversation.ignoredKinds.isEmpty)
        #expect(conversation.omittedUncertainCount == 0)
        #expect(conversation.entries.map(\.text) == [
            "Keep the cache key normalized.",
            "Cache key normalized.",
            "Tests are green.",
        ])

        let prepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Claude Code", kind: .claude(file: file))],
            branch: "feat/cache",
            files: [ChangedFile(path: "Sources/Cache.swift", isCommitted: false)]
        )
        let page = try prepared.page(after: nil, limit: 8_192)
        let combined = conversation.entries.map(\.text).joined(separator: "\n") + "\n" + page.text
        for canary in canaries {
            #expect(!combined.contains(canary), "Canary leaked: \(canary)")
        }
    }

    @Test func `extracts all measured human forms, program sdk speaker, interruption marker, pasted content, and uncertain omission`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            // 1. Custom /command with <command-args> and origin.kind == human
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":"<command-message>revisar</command-message>\n<command-name>/revisar</command-name>\n<command-args>pagamentos; nao mexa no frete</command-args>"}}"#,
            // 2. SDK prompt (third speaker: .program)
            #"{"type":"user","uuid":"u2","parentUuid":"u1","promptSource":"sdk","rowSource":"local","isSidechain":false,"message":{"role":"user","content":"Run automated check"}}"#,
            // 3. Pasted content with embedded system tags (must stay, unlabeled from pasted_content, tags neutralized)
            #"{"type":"user","uuid":"u3","parentUuid":"u2","origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"\n<pasted_content id=\"ab12\">\nInspect this:\n<system-reminder>pasted note</system-reminder>\n<permissions>camera</permissions>\n</pasted_content id=\"ab12\">\n"}}"#,
            // 4. Typed text with unclosed system tag (must NOT be truncated!)
            #"{"type":"user","uuid":"u4","parentUuid":"u3","origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"O manifesto abre <permissions> e nao fecha. DECISAO: usar SQLite"}}"#,
            // 5. Queued message sent while a tool was running (attachment queued_command)
            #"{"type":"attachment","uuid":"att-q","parentUuid":"u4","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"human"},"prompt":"PARE: mensagem durante ferramenta"}}"#,
            // 6. Queued message sent while agent was streaming without tools (promptSource: queued)
            #"{"type":"user","uuid":"u5","parentUuid":"att-q","promptSource":"queued","isSidechain":false,"message":{"role":"user","content":"Mensagem enfileirada sem origin"}}"#,
            // 7. Tool rejection with userFeedback
            #"{"type":"declined-call","sessionId":"s1"}"#,
            #"{"type":"user","uuid":"u6","parentUuid":"u5","isSidechain":false,"holdsPersonsWords":true,"userFeedback":"NAO: use o arquivo leia.txt","permissionDecision":{"decision":"reject","source":"user_reject"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"The user rejected this tool"}]}}"#,
            // 8. Tool rejection without reason (must NOT appear)
            #"{"type":"user","uuid":"u7","parentUuid":"u6","isSidechain":false,"toolDenialKind":"user-rejected","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"The user doesn't want to proceed"}]}}"#,
            // 9. AskUserQuestion answered via toolUseResult.answers
            #"{"type":"user","uuid":"u8","parentUuid":"u7","isSidechain":false,"toolUseResult":{"questions":[{"question":"Qual banco usar?"}],"answers":{"Qual banco usar?":"SQLite"}},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t3","content":"Your questions have been answered"}]}}"#,
            // 10. Interruption marker (not speech!)
            #"{"type":"user","uuid":"u9","parentUuid":"u8","isSidechain":false,"message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
            // 11. Uncertain authorship (no origin, no promptSource, plain text -> omit AND warn!)
            #"{"type":"user","uuid":"u10","parentUuid":"u9","isSidechain":false,"message":{"role":"user","content":"UNCERTAIN_AUTHOR_TEXT_777"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u10","isSidechain":false,"message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"Entendido."}]}}"#,
        ]

        let file = try fixture.writeJSONLines("authorship.jsonl", lines: lines)
        let conv = try ConversationReader.claude(file)

        #expect(conv.ignoredKinds.isEmpty) // declined-call is known
        #expect(conv.omittedUncertainCount == 1)

        // Verify kinds and contents
        #expect(conv.entries.count == 10)
        #expect(conv.entries[0].kind == .speech(.person))
        #expect(conv.entries[0].text == "/revisar: pagamentos; nao mexa no frete")
        #expect(conv.entries[1].kind == .speech(.program))
        #expect(conv.entries[1].text == "Run automated check")
        #expect(conv.entries[2].kind == .speech(.person))
        #expect(conv.entries[2].text.contains("[Texto colado pela pessoa]"))
        #expect(conv.entries[2].text.contains("‹system-reminder>pasted note‹/system-reminder>"))
        #expect(!conv.entries[2].text.contains("<pasted_content"))
        #expect(!conv.entries[2].text.contains("<system-reminder>"))
        #expect(conv.entries[3].kind == .speech(.person))
        #expect(conv.entries[3].text == "O manifesto abre ‹permissions> e nao fecha. DECISAO: usar SQLite")
        #expect(conv.entries[4].kind == .speech(.person))
        #expect(conv.entries[4].text == "PARE: mensagem durante ferramenta")
        #expect(conv.entries[5].kind == .speech(.person))
        #expect(conv.entries[5].text == "Mensagem enfileirada sem origin")
        #expect(conv.entries[6].kind == .speech(.person))
        #expect(conv.entries[6].text == "NAO: use o arquivo leia.txt")
        #expect(conv.entries[7].kind == .speech(.person))
        #expect(conv.entries[7].text == "Pergunta: Qual banco usar?\nResposta: SQLite")
        #expect(conv.entries[8].kind == .interruption)
        #expect(conv.entries[9].kind == .speech(.agent))

        let prepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Claude Code", kind: .claude(file: file))],
            branch: nil,
            files: []
        )
        let page = try prepared.page(after: nil, limit: 8_192)
        #expect(page.text.contains("### Um programa pediu [Claude Code]"))
        #expect(page.text.contains("### A pessoa interrompeu o agente [Claude Code]"))
        #expect(page.text.contains("autoria incerta"))
        #expect(!page.text.contains("UNCERTAIN_AUTHOR_TEXT_777"))
    }

    @Test func `keeps text between parallel tool calls sharing the same message id (M1)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"Run both tools"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"msg_p","role":"assistant","content":[{"type":"text","text":"TEXT BEFORE tools."}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"a1","isSidechain":false,"message":{"id":"msg_p","role":"assistant","content":[{"type":"tool_use","id":"t1","name":"slow","input":{}}]}}"#,
            #"{"type":"assistant","uuid":"a3","parentUuid":"a2","isSidechain":false,"message":{"id":"msg_p","role":"assistant","content":[{"type":"text","text":"TEXT BETWEEN tools."}]}}"#,
            #"{"type":"assistant","uuid":"a4","parentUuid":"a3","isSidechain":false,"message":{"id":"msg_p","role":"assistant","content":[{"type":"tool_use","id":"t2","name":"fast","input":{}}]}}"#,
            // Fast tool finishes first (parent = a4)
            #"{"type":"user","uuid":"tr-fast","parentUuid":"a4","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"CANARY_FAST_OUT"}]}}"#,
            // Slow tool finishes last (parent = a2, skipping a3 and a4 in parentUuid chain!)
            #"{"type":"user","uuid":"tr-slow","parentUuid":"a2","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"CANARY_SLOW_OUT"}]}}"#,
            #"{"type":"assistant","uuid":"a5","parentUuid":"tr-slow","isSidechain":false,"message":{"id":"msg_after","role":"assistant","content":[{"type":"text","text":"Done after tools."}]}}"#,
        ]

        let file = try fixture.writeJSONLines("parallel.jsonl", lines: lines)
        let conv = try ConversationReader.claude(file)

        #expect(conv.entries.map(\.text) == [
            "Run both tools",
            "TEXT BEFORE tools.\n\nTEXT BETWEEN tools.",
            "Done after tools.",
        ])
        let joined = conv.entries.map(\.text).joined(separator: "\n")
        #expect(!joined.contains("CANARY_FAST_OUT"))
        #expect(!joined.contains("CANARY_SLOW_OUT"))
    }

    @Test func `follows live branch across rewind, compaction, delayed old-branch tail (M2), and zero leafUuid`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"Step 1"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"Reply 1"}]}}"#,
            // Abandoned rewind branch
            #"{"type":"user","uuid":"u2-old","parentUuid":"a1","origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"ABANDONED_OLD_BRANCH"}}"#,
            #"{"type":"assistant","uuid":"a2-old","parentUuid":"u2-old","isSidechain":false,"message":{"id":"m2old","role":"assistant","content":[{"type":"text","text":"ABANDONED_REPLY"}]}}"#,
            // Live branch after rewind, with sentinel zero last-prompt in the middle
            #"{"type":"user","uuid":"u2-live","parentUuid":"a1","origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"Step 2 live"}}"#,
            #"{"type":"last-prompt","leafUuid":"00000000-0000-0000-0000-000000000000"}"#,
            #"{"type":"assistant","uuid":"a2-live","parentUuid":"u2-live","isSidechain":false,"message":{"id":"m2","role":"assistant","content":[{"type":"text","text":"Reply 2 live"}]}}"#,
            // Compaction with logicalParentUuid
            #"{"type":"system","uuid":"cb1","parentUuid":null,"logicalParentUuid":"a2-live","subtype":"compact_boundary","isSidechain":false}"#,
            #"{"type":"user","uuid":"cs1","parentUuid":"cb1","isCompactSummary":true,"isSidechain":false,"message":{"role":"user","content":"COMPACT_SUMMARY_CANARY"}}"#,
            #"{"type":"user","uuid":"u-cmd","parentUuid":"cs1","isSidechain":false,"message":{"role":"user","content":"<command-name>/compact</command-name><command-args></command-args>"}}"#,
            #"{"type":"user","uuid":"u3","parentUuid":"u-cmd","origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"Step 3 after compact"}}"#,
            #"{"type":"assistant","uuid":"a3","parentUuid":"u3","isSidechain":false,"message":{"id":"m3","role":"assistant","content":[{"type":"text","text":"Reply 3"}]}}"#,
            // Delayed system/attachment record from the old abandoned branch appended at the end (M2!)
            #"{"type":"system","uuid":"sys-late","parentUuid":"a2-old","subtype":"turn_duration","isSidechain":false}"#,
        ]

        let file = try fixture.writeJSONLines("branch-m2.jsonl", lines: lines)
        let conv = try ConversationReader.claude(file)

        #expect(conv.entries.map(\.text) == [
            "Step 1",
            "Reply 1",
            "Step 2 live",
            "Reply 2 live",
            "Step 3 after compact",
            "Reply 3",
        ])
    }

    @Test func `fails with truncated on compact_boundary without logicalParentUuid and unknownFormat on missing uuid or wrong boolean types (G7, G8)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let unlinkedCompact = try fixture.writeJSONLines("unlinked-compact.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"message":{"role":"user","content":"Before"}}"#,
            #"{"type":"system","uuid":"cb1","parentUuid":null,"subtype":"compact_boundary","isSidechain":false}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"cb1","origin":{"kind":"human"},"message":{"role":"user","content":"After"}}"#,
        ])
        #expect(throws: ConversationFailure.truncated) {
            try ConversationReader.claude(unlinkedCompact)
        }

        let missingUUID = try fixture.writeJSONLines("no-uuid.jsonl", lines: [
            #"{"type":"user","origin":{"kind":"human"},"message":{"role":"user","content":"No UUID"}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(missingUUID)
        }

        let stringSidechain = try fixture.writeJSONLines("string-bool.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"isSidechain":"true","origin":{"kind":"human"},"message":{"role":"user","content":"Subagent leak"}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(stringSidechain)
        }

        let stringMeta = try fixture.writeJSONLines("string-meta.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"isMeta":"true","origin":{"kind":"human"},"message":{"role":"user","content":"Meta leak"}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(stringMeta)
        }
    }

    @Test func `repairs lone UTF-16 surrogates in tool output (M3), ignores half-written tail, and fails on middle corruption`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let withSurrogate = try fixture.writeJSONLines("surrogate.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"Check logs"}}"#,
            #"{"type":"user","uuid":"tr1","parentUuid":"u1","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"cut emoji \ud83d and low \udc00 here"}]}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"tr1","isSidechain":false,"message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"Logs checked."}]}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"a1","message":{"role":"user","content":"half wr"#,
        ], trailingNewline: false)

        let conv = try ConversationReader.claude(withSurrogate)
        #expect(conv.entries.map(\.text) == ["Check logs", "Logs checked."])

        let brokenMiddle = try fixture.writeJSONLines("broken-middle.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"message":{"role":"user","content":"First"}}"#,
            #"{not valid json"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"Second"}]}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) {
            try ConversationReader.claude(brokenMiddle)
        }
    }

    @Test func `reads from the tail with textBudget and maxBytesRead, declaring left-out beginning (B4)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        var lines: [String] = []
        var parent = "null"
        for i in 1...10 {
            let uuid = "u\(i)"
            let body = "Message \(i) " + String(repeating: "x", count: 80)
            lines.append(#"{"type":"user","uuid":"\#(uuid)","parentUuid":\#(parent),"origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"role":"user","content":"\#(body)"}}"#)
            parent = "\"\(uuid)\""
        }

        let file = try fixture.writeJSONLines("long.jsonl", lines: lines)
        let conv = try ConversationReader.claude(file, textBudget: 200, maxBytesRead: 1024 * 1024)
        #expect(conv.hasOlderUnread)
        #expect(conv.entries.count < 10)
        #expect(conv.entries.last?.text.hasPrefix("Message 10 ") == true)

        // Also test maxBytesRead stopping before the start of file.
        let convByteCap = try ConversationReader.claude(file, textBudget: 1_000_000, maxBytesRead: 400)
        #expect(convByteCap.hasOlderUnread)
        #expect(convByteCap.entries.count < 10)
    }

    @Test func `enforces O_NOFOLLOW, O_NONBLOCK on FIFO, regular file, owner UID, missing file, and max line size`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let missing = fixture.directory.appendingPathComponent("missing.jsonl")
        #expect(throws: ConversationFailure.missing) {
            try ConversationReader.claude(missing)
        }

        let target = try fixture.writeJSONLines("real.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"message":{"role":"user","content":"Hello"}}"#,
        ])

        // Symlink rejected (O_NOFOLLOW)
        let link = try fixture.createSymlink("shortcut.jsonl", to: target)
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(link)
        }

        // Directory rejected (S_IFREG)
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(fixture.directory)
        }

        // FIFO rejected without blocking (O_NONBLOCK + S_IFREG)
        let fifo = try fixture.createFIFO("pipe.jsonl")
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(fifo)
        }

        // Wrong owner UID rejected (st_uid != expectedUID)
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(
                target,
                textBudget: 1024,
                maxBytesRead: 1024,
                maxLineBytes: 1024,
                expectedUID: geteuid() &+ 1
            )
        }

        // Single line exceeding maxLineBytes rejected with .tooLarge
        #expect(throws: ConversationFailure.tooLarge) {
            try ConversationReader.claude(
                target,
                textBudget: 1024,
                maxBytesRead: 1024,
                maxLineBytes: 32,
                expectedUID: geteuid()
            )
        }
    }

    @Test func `records unknown kinds and reports them in prepared handoff notices`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let file = try fixture.writeJSONLines("unknown.jsonl", lines: [
            #"{"type":"future-record-v9","uuid":"f1","parentUuid":null,"isSidechain":false}"#,
            #"{"type":"user","uuid":"u1","parentUuid":"f1","origin":{"kind":"human"},"isSidechain":false,"message":{"role":"user","content":[{"type":"text","text":"Keep working"},{"type":"audio_clip","id":"c1"}]}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","role":"assistant","content":[{"type":"citation_card","ref":"d1"},{"type":"text","text":"Done"}]}}"#,
        ])

        let conv = try ConversationReader.claude(file)
        #expect(conv.entries.map(\.text) == ["Keep working", "Done"])
        #expect(conv.ignoredKinds == ["future-record-v9", "audio_clip", "citation_card"])

        let prepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Claude Code", kind: .claude(file: file))],
            branch: nil,
            files: []
        )
        #expect(prepared.notices.contains { $0.contains("future-record-v9") && $0.contains("audio_clip") })
    }
}
