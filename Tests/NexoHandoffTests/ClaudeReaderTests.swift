#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
@testable import NexoHandoff
import Testing

@Suite struct ClaudeReaderTests {
    @Test func `excludes bash output, tool output, file contents, reasoning, compact summary, API error, and system records`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let canaries = [
            "CANARY_BASH_CMD_101", "CANARY_BASH_STDOUT_102", "CANARY_BASH_STDERR_103",
            "CANARY_LOCAL_OUT_104", "CANARY_TOOL_OUT_105", "CANARY_THINKING_106",
            "CANARY_API_BLOB_107", "CANARY_META_108", "CANARY_SIDECHAIN_109",
            "CANARY_API_ERR_110", "CANARY_SYS_PROMPT_111", "CANARY_TASK_NOTIF_112",
            "CANARY_COMPACT_SUMMARY_113", "CANARY_ORPHAN_ANSWERS_114",
        ]

        let lines = [
            #"{"type":"api-request-blob","sessionId":"s1","message":{"system":"CANARY_API_BLOB_107"}}"#,
            #"{"type":"user","uuid":"u0","parentUuid":null,"isMeta":true,"message":{"content":"CANARY_META_108"}}"#,
            #"{"type":"user","uuid":"u1","parentUuid":"u0","origin":{"kind":"human"},"promptSource":"typed","turnOrigin":"human","isSidechain":false,"message":{"content":"Keep cache normalized."}}"#,
            #"{"type":"user","uuid":"u-side","parentUuid":"u1","origin":{"kind":"human"},"isSidechain":true,"message":{"content":"CANARY_SIDECHAIN_109"}}"#,
            #"{"type":"user","uuid":"u-bin","parentUuid":"u1","turnOrigin":"human","rowSource":"local","isSidechain":false,"message":{"content":"<bash-input>echo CANARY_BASH_CMD_101</bash-input>"}}"#,
            #"{"type":"user","uuid":"u-bout","parentUuid":"u-bin","turnOrigin":"human","rowSource":"local","isSidechain":false,"message":{"content":"<bash-stdout>CANARY_BASH_STDOUT_102 </bash-stdout> X</bash-stdout><bash-stderr>CANARY_BASH_STDERR_103</bash-stderr>"}}"#,
            #"{"type":"user","uuid":"u-loc","parentUuid":"u-bout","isSidechain":false,"message":{"content":"<local-command-stdout>a </local-command-stdout> CANARY_LOCAL_OUT_104</local-command-stdout>"}}"#,
            #"{"type":"user","uuid":"u-sys","parentUuid":"u-loc","promptSource":"system","isSidechain":false,"message":{"content":"CANARY_SYS_PROMPT_111"}}"#,
            #"{"type":"user","uuid":"u-tn","parentUuid":"u-sys","origin":{"kind":"task-notification"},"isSidechain":false,"message":{"content":"CANARY_TASK_NOTIF_112"}}"#,
            // Answers WITHOUT questions must NOT be treated as person speech (Bloqueador 7)
            #"{"type":"user","uuid":"u-noq","parentUuid":"u-tn","isSidechain":false,"toolUseResult":{"answers":{"k":"CANARY_ORPHAN_ANSWERS_114"}},"message":{"content":[{"type":"tool_result","tool_use_id":"t0","content":"CANARY_TOOL_OUT_105"}]}}"#,
            #"{"type":"system","uuid":"cb1","parentUuid":null,"logicalParentUuid":"u-noq","subtype":"compact_boundary","isSidechain":false}"#,
            #"{"type":"user","uuid":"cs1","parentUuid":"cb1","isCompactSummary":true,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"CANARY_COMPACT_SUMMARY_113"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"cs1","isSidechain":false,"message":{"id":"m1","content":[{"type":"thinking","thinking":"CANARY_THINKING_106"},{"type":"text","text":"Normalized."}]}}"#,
            #"{"type":"assistant","uuid":"a-err","parentUuid":"a1","isSidechain":false,"isApiErrorMessage":true,"message":{"id":"m2","content":[{"type":"text","text":"CANARY_API_ERR_110"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"a-err","isSidechain":false,"message":{"id":"m3","content":[{"type":"text","text":"Green."}]}}"#,
            // Sidechain record at the very tail of the file: must NEVER become the live leaf!
            #"{"type":"user","uuid":"u-side-tail","parentUuid":"a2","origin":{"kind":"human"},"isSidechain":true,"message":{"content":"CANARY_SIDECHAIN_109"}}"#,
        ]

        let file = try fixture.writeJSONLines("claude.jsonl", lines: lines)
        let conv = try ConversationReader.claude(file)
        #expect(conv.entries.map(\.text) == ["Keep cache normalized.", "Normalized.", "Green."])
        #expect(conv.ignoredKinds.isEmpty)
        #expect(conv.omittedUncertainCount == 0)

        let prepared = try HandoffText.prepare(sources: [HandoffSource(agentName: "Claude Code", kind: .claude(file: file))], branch: "main", files: [])
        let page = try prepared.page(after: nil, limit: 8_192)
        for canary in canaries {
            #expect(!page.text.contains(canary), "Canary leaked: \(canary)")
        }
    }

    @Test func `what Claude Code keeps beside the conversation is no part that is missing, and an unknown record with text is`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }
        func read(_ beside: [String]) throws -> Conversation {
            let lines = beside + [
                #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Olá"}}"#,
            ] + beside + [
                #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Oi"}]}}"#,
            ] + beside
            return try ConversationReader.claude(try fixture.writeJSONLines(UUID().uuidString + ".jsonl", lines: lines))
        }
        for beside in [
            #"{"type":"ai-title","sessionId":"s1","aiTitle":"Um título"}"#, #"{"type":"session-owner","sessionId":"s1","owner":"x"}"#,
            #"{"type":"of-a-later-version","sessionId":"s1","uuid":null,"value":1}"#,
        ] {
            let conversation = try read([beside])
            #expect(conversation.entries.map(\.text) == ["Olá", "Oi"] && conversation.ignoredKinds.isEmpty, "\(beside)")
        }
        for beside in [
            #"{"type":"of-a-later-version","uuid":"x1","parentUuid":"u1"}"#, #"{"type":"of-a-later-version","message":{"content":"Texto"}}"#,
            #"{"type":"of-a-later-version","text":"Texto"}"#,
        ] {
            let conversation = try read([beside])
            #expect(conversation.entries.map(\.text) == ["Olá", "Oi"] && conversation.ignoredKinds == ["of-a-later-version"], "\(beside)")
        }
    }

    @Test func `extracts measured human forms, annotations notes, image-only, bare custom command, sdk pasted label, and queued_command leaf`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let lines = [
            // Custom /command with args and without args
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"<command-name>/revisar</command-name>\n<command-args>pagamentos</command-args>"}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"u1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"<command-name>/lint</command-name>\n<command-args></command-args>"}}"#,
            // SDK prompt with pasted_content: must say "Texto colado" (NOT "pela pessoa") with end marker
            #"{"type":"user","uuid":"u3","parentUuid":"u2","promptSource":"sdk","isSidechain":false,"message":{"content":"<pasted_content id=\"p1\">\nSDK snippet\n</pasted_content id=\"p1\">"}}"#,
            // Human pasted_content with end marker and neutralized inner tags
            #"{"type":"user","uuid":"u4","parentUuid":"u3","origin":{"kind":"human"},"promptSource":"typed","isSidechain":false,"message":{"content":"<pasted_content id=\"p2\">\n<permissions>cam</permissions>\n</pasted_content id=\"p2\">"}}"#,
            // Image-only, document-only, and text+attachments from person and from program
            #"{"type":"user","uuid":"u5","parentUuid":"u4","origin":{"kind":"human"},"isSidechain":false,"message":{"content":[{"type":"image","source":{"type":"base64","data":"AA=="}}]}}"#,
            #"{"type":"user","uuid":"u5b","parentUuid":"u5","origin":{"kind":"human"},"isSidechain":false,"message":{"content":[{"type":"document","source":{"type":"base64","data":"AA=="}}]}}"#,
            #"{"type":"user","uuid":"u5c","parentUuid":"u5b","origin":{"kind":"human"},"isSidechain":false,"message":{"content":[{"type":"text","text":"Veja o anexo"},{"type":"image","source":{"type":"base64","data":"AA=="}},{"type":"document","source":{"type":"base64","data":"AA=="}}]}}"#,
            #"{"type":"user","uuid":"u6","parentUuid":"u5c","promptSource":"sdk","isSidechain":false,"message":{"content":[{"type":"image","source":{"type":"base64","data":"AA=="}}]}}"#,
            // AskUserQuestion with questions + answers + annotations[q].notes, plus note WITHOUT answer
            #"{"type":"user","uuid":"u7","parentUuid":"u6","isSidechain":false,"toolUseResult":{"questions":[{"question":"Qual banco?"},{"question":"Observacao extra?"}],"answers":{"Qual banco?":"SQLite"},"annotations":{"Qual banco?":{"notes":"com modo WAL"},"Observacao extra?":{"notes":"Sem resposta direta"}}},"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"answered"}]}}"#,
            // Plain user record with uncertain authorship (no origin / no promptSource) -> omit and warn
            #"{"type":"user","uuid":"u7b","parentUuid":"u7","isSidechain":false,"message":{"content":"UNCERTAIN_PLAIN_USER"}}"#,
            // Rejection feedback + interruption
            #"{"type":"user","uuid":"u8","parentUuid":"u7b","isSidechain":false,"holdsPersonsWords":true,"userFeedback":"Use leia.txt","permissionDecision":{"decision":"reject"},"message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"rejected"}]}}"#,
            #"{"type":"user","uuid":"u9","parentUuid":"u8","isSidechain":false,"message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
            // queued_command WITHOUT origin -> omit and warn (Bloqueador 3)
            #"{"type":"attachment","uuid":"q-bad","parentUuid":"u9","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"prompt","prompt":"NO_ORIGIN_QUEUED"}}"#,
            // queued_command as final leaf with prompt as block list (Bloqueador 3)
            #"{"type":"attachment","uuid":"q-leaf","parentUuid":"q-bad","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"human"},"prompt":[{"type":"text","text":"Queued list prompt"}]}}"#,
        ]

        let file = try fixture.writeJSONLines("forms.jsonl", lines: lines)
        let conv = try ConversationReader.claude(file)

        #expect(conv.omittedUncertainCount == 2)
        #expect(conv.entries.count == 12)
        #expect(conv.entries[0].text == "/revisar: pagamentos")
        #expect(conv.entries[1].text == "/lint")
        #expect(conv.entries[2].kind == .speech(.program))
        #expect(conv.entries[2].text == "[Texto colado]\nSDK snippet\n[Fim do texto colado]")
        #expect(conv.entries[3].text == "[Texto colado pela pessoa]\n‹permissions>cam‹/permissions>\n[Fim do texto colado]")
        #expect(conv.entries[4].text == "[A pessoa enviou uma imagem]")
        #expect(conv.entries[5].text == "[A pessoa enviou um arquivo]")
        #expect(conv.entries[6].text == "Veja o anexo\n[A pessoa enviou uma imagem]\n[A pessoa enviou um arquivo]")
        #expect(conv.entries[7].kind == .speech(.program))
        #expect(conv.entries[7].text == "[Um programa enviou uma imagem]")
        #expect(conv.entries[8].text == "Pergunta: Qual banco?\nResposta: SQLite\nObservação: com modo WAL\n\nPergunta: Observacao extra?\nObservação: Sem resposta direta")
        #expect(conv.entries[9].text == "Use leia.txt")
        #expect(conv.entries[10].kind == .interruption)
        #expect(conv.entries[11].text == "Queued list prompt")
        let joined = conv.entries.map(\.text).joined()
        #expect(!joined.contains("NO_ORIGIN_QUEUED"))
        #expect(!joined.contains("UNCERTAIN_PLAIN_USER"))
    }

    @Test func `honors last-prompt leaf selection, ignores zeroed leafUuid, and falls back when leaf is not yet written`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        // 1. Unwritten leaf falls back to latest live record
        let unwritten = try fixture.writeJSONLines("unwritten-leaf.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"First question"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"First answer"}]}}"#,
            #"{"type":"last-prompt","leafUuid":"future-not-written-yet"}"#,
        ])
        #expect(try ConversationReader.claude(unwritten).entries.map(\.text) == ["First question", "First answer"])

        // 2. Valid last-prompt chooses an earlier branch over a newer trailing branch
        let rewound = try fixture.writeJSONLines("last-prompt-branch.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Root"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Kept leaf"}]}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"a1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"ABANDONED_TRAILING"}}"#,
            #"{"type":"last-prompt","leafUuid":"a1"}"#,
        ])
        #expect(try ConversationReader.claude(rewound).entries.map(\.text) == ["Root", "Kept leaf"])

        // 3. Zeroed leafUuid is ignored so an earlier valid last-prompt still governs the live leaf
        let zeroLeaf = try fixture.writeJSONLines("zero-leaf.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Root"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Kept by earlier last-prompt"}]}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"a1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"TRAILING_AFTER_REWIND"}}"#,
            #"{"type":"last-prompt","leafUuid":"a1"}"#,
            #"{"type":"last-prompt","leafUuid":"00000000-0000-0000-0000-000000000000"}"#,
        ])
        #expect(try ConversationReader.claude(zeroLeaf).entries.map(\.text) == ["Root", "Kept by earlier last-prompt"])
    }

    @Test func `connects only live descendants for parallel tool siblings (M1) and ignores delayed old-branch tail (M2)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let file = try fixture.writeJSONLines("parallel-m1-m2.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Start"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"msg_p","content":[{"type":"text","text":"BEFORE"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"a1","isSidechain":false,"message":{"id":"msg_p","content":[{"type":"tool_use","id":"t1","name":"slow","input":{}}]}}"#,
            #"{"type":"assistant","uuid":"a3","parentUuid":"a2","isSidechain":false,"message":{"id":"msg_p","content":[{"type":"text","text":"BETWEEN"}]}}"#,
            // Unconnected orphan with the SAME message.id from an unrelated parent must NOT attach!
            #"{"type":"assistant","uuid":"a-orphan","parentUuid":"unrelated-branch","isSidechain":false,"message":{"id":"msg_p","content":[{"type":"text","text":"ORPHAN_MUST_NOT_JOIN"}]}}"#,
            #"{"type":"user","uuid":"tr-slow","parentUuid":"a2","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"out"}]}}"#,
            #"{"type":"assistant","uuid":"a4","parentUuid":"tr-slow","isSidechain":false,"message":{"id":"msg_2","content":[{"type":"text","text":"AFTER"}]}}"#,
            #"{"type":"system","uuid":"late-old","parentUuid":"a-orphan","subtype":"turn_duration","isSidechain":false}"#,
        ])

        let conv = try ConversationReader.claude(file)
        #expect(conv.entries.map(\.text) == ["Start", "BEFORE\n\nBETWEEN", "AFTER"])
    }

    @Test func `follows parentUuid link across oversized lines without merging rewound branches (Bloqueio 1)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let hugePayload = String(repeating: "Z", count: 600)
        var limits = HandoffLimits.standard
        limits.maxLineBytes = 400

        // Case A: /rewind followed by oversized new human speech, WITH assistant reply after it.
        // The physically preceding line is the abandoned branch, so following parentUuid MUST skip it!
        let rewindWithReply = try fixture.writeJSONLines("rewind-oversized-reply.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Old live prompt"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Old live reply"}]}}"#,
            #"{"type":"user","uuid":"u-abandoned","parentUuid":"a1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"ABANDONED_MUST_NOT_MERGE"}}"#,
            #"{"type":"assistant","uuid":"a-abandoned","parentUuid":"u-abandoned","isSidechain":false,"message":{"id":"m-ab","content":[{"type":"text","text":"ABANDONED_REPLY"}]}}"#,
            #"{"parentUuid":"a1","isSidechain":false,"type":"user","origin":{"kind":"human"},"message":{"content":"\#(hugePayload)"},"uuid":"u-giant"}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"u-giant","isSidechain":false,"message":{"id":"m2","content":[{"type":"text","text":"After giant line"}]}}"#,
        ])
        let prepA = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Claude Code", kind: .claude(file: rewindWithReply))],
            branch: nil, files: [], limits: limits
        )
        #expect(!prepA.leftOutBeginning)
        let pageA = try prepA.page(after: nil, limit: 8_192)
        #expect(pageA.text.contains("Old live prompt"))
        #expect(pageA.text.contains("Old live reply"))
        #expect(pageA.text.contains("After giant line"))
        #expect(!pageA.text.contains("ABANDONED_MUST_NOT_MERGE"))
        #expect(!pageA.text.contains("ABANDONED_REPLY"))
        #expect(pageA.text.contains("acima do limite de tamanho"))
        #expect(!pageA.text.contains("ponto anterior legível"))

        // Case B: /rewind followed by oversized new human speech at the VERY TIP (no reply after it).
        let rewindAtTip = try fixture.writeJSONLines("rewind-oversized-tip.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Old live prompt"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Old live reply"}]}}"#,
            #"{"type":"user","uuid":"u-abandoned","parentUuid":"a1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"ABANDONED_AT_TIP"}}"#,
            #"{"parentUuid":"a1","isSidechain":false,"type":"user","origin":{"kind":"human"},"message":{"content":"\#(hugePayload)"},"uuid":"u-giant-tip"}"#,
        ])
        let convB = try ConversationReader.claude(rewindAtTip, limits: limits)
        #expect(convB.skippedOversizedLines == 1)
        #expect(!convB.hasOlderUnread)
        #expect(convB.entries.map(\.text) == ["Old live prompt", "Old live reply"])

        // Case C: Two oversized lines in the live chain -> beginning still reached cleanly!
        let twoOversized = try fixture.writeJSONLines("two-oversized.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Start"}}"#,
            #"{"parentUuid":"u1","isSidechain":false,"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"\#(hugePayload)"}]},"uuid":"g1"}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"g1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Middle"}]}}"#,
            #"{"parentUuid":"a1","isSidechain":false,"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"\#(hugePayload)"}]},"uuid":"g2"}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"g2","isSidechain":false,"message":{"id":"m2","content":[{"type":"text","text":"End"}]}}"#,
        ])
        let convC = try ConversationReader.claude(twoOversized, limits: limits)
        #expect(convC.skippedOversizedLines == 2)
        #expect(!convC.hasOlderUnread)
        #expect(convC.entries.map(\.text) == ["Start", "Middle", "End"])

        // Case D: One oversized line outside the chain (abandoned branch) and one inside the live chain.
        let oneOutOneIn = try fixture.writeJSONLines("one-out-one-in.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Start"}}"#,
            #"{"type":"user","uuid":"u-ab","parentUuid":"u1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"ABANDONED_BRANCH"}}"#,
            #"{"parentUuid":"u-ab","isSidechain":false,"type":"user","message":{"content":"\#(hugePayload)"},"uuid":"g-ab"}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Live middle"}]}}"#,
            #"{"parentUuid":"a1","isSidechain":false,"type":"user","message":{"content":"\#(hugePayload)"},"uuid":"g-live"}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"g-live","isSidechain":false,"message":{"id":"m2","content":[{"type":"text","text":"Live end"}]}}"#,
        ])
        let convD = try ConversationReader.claude(oneOutOneIn, limits: limits)
        #expect(convD.skippedOversizedLines == 2)
        #expect(!convD.hasOlderUnread)
        #expect(convD.entries.map(\.text) == ["Start", "Live middle", "Live end"])

        // Case E: Read byte limit reached before finding any speech -> warns, NEVER says "Sem mensagens anteriores registradas."
        var tinyRead = HandoffLimits.standard
        tinyRead.maxBytesReadPerSource = 200
        let toolTailFile = try fixture.writeJSONLines("tool-tail.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Far back"}}"#,
            #"{"type":"user","uuid":"tr1","parentUuid":"u1","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"\#(String(repeating: "A", count: 300))"}]}}"#,
            #"{"type":"user","uuid":"tr2","parentUuid":"tr1","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"\#(String(repeating: "B", count: 300))"}]}}"#,
        ])
        let capPrepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Claude Code", kind: .claude(file: toolTailFile))],
            branch: nil,
            files: [],
            limits: tinyRead
        )
        #expect(capPrepared.leftOutBeginning)
        let capPage = try capPrepared.page(after: nil, limit: 2_048)
        #expect(capPage.text.contains("limite de leitura de arquivo"))
        #expect(!capPage.text.contains("Sem mensagens anteriores registradas."))
    }

    @Test func `detects missing root, unlinked compact_boundary, missing uuid, wrong bool types, lone surrogates, and POSIX file safety`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let missingRoot = try fixture.writeJSONLines("missing-root.jsonl", lines: [
            #"{"type":"user","uuid":"u2","parentUuid":"missing-u1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Orphan"}}"#,
        ])
        #expect(throws: ConversationFailure.truncated) { try ConversationReader.claude(missingRoot) }

        let unlinkedCompact = try fixture.writeJSONLines("unlinked-compact.jsonl", lines: [
            #"{"type":"system","uuid":"cb1","parentUuid":null,"subtype":"compact_boundary","isSidechain":false}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"cb1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"After"}}"#,
        ])
        #expect(throws: ConversationFailure.truncated) { try ConversationReader.claude(unlinkedCompact) }

        let missingUUID = try fixture.writeJSONLines("no-uuid.jsonl", lines: [
            #"{"type":"user","origin":{"kind":"human"},"message":{"content":"No UUID"}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) { try ConversationReader.claude(missingUUID) }

        let wrongBool = try fixture.writeJSONLines("wrong-bool.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"isSidechain":"true","origin":{"kind":"human"},"message":{"content":"Bad"}}"#,
        ])
        #expect(throws: ConversationFailure.unknownFormat) { try ConversationReader.claude(wrongBool) }

        let surrogate = try fixture.writeJSONLines("surrogate.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Ok"}}"#,
            #"{"type":"user","uuid":"tr1","parentUuid":"u1","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"bad \ud83d and \udc00"}]}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"tr1","message":{"content":"half"#,
        ], trailingNewline: false)
        #expect(try ConversationReader.claude(surrogate).entries.map(\.text) == ["Ok"])

        #expect(throws: ConversationFailure.missing) {
            try ConversationReader.claude(fixture.directory.appendingPathComponent("absent.jsonl"))
        }
        #expect(throws: ConversationFailure.notRegularFile) { try ConversationReader.claude(fixture.directory) }
        let fifo = try fixture.createFIFO("pipe.jsonl")
        #expect(throws: ConversationFailure.notRegularFile) { try ConversationReader.claude(fifo) }
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(surrogate, expectedUID: geteuid() &+ 1)
        }
    }
}
