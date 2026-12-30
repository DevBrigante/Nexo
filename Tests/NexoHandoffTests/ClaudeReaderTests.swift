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
            // Image-only message from person and from program
            #"{"type":"user","uuid":"u5","parentUuid":"u4","origin":{"kind":"human"},"isSidechain":false,"message":{"content":[{"type":"image","source":{"type":"base64","data":"AA=="}}]}}"#,
            #"{"type":"user","uuid":"u6","parentUuid":"u5","promptSource":"sdk","isSidechain":false,"message":{"content":[{"type":"image","source":{"type":"base64","data":"AA=="}}]}}"#,
            // AskUserQuestion with questions + answers + annotations[q].notes (Bloqueador 7)
            #"{"type":"user","uuid":"u7","parentUuid":"u6","isSidechain":false,"toolUseResult":{"questions":[{"question":"Qual banco?"}],"answers":{"Qual banco?":"SQLite"},"annotations":{"Qual banco?":{"notes":"com modo WAL"}}},"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"answered"}]}}"#,
            // Rejection feedback + interruption
            #"{"type":"user","uuid":"u8","parentUuid":"u7","isSidechain":false,"holdsPersonsWords":true,"userFeedback":"Use leia.txt","permissionDecision":{"decision":"reject"},"message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"rejected"}]}}"#,
            #"{"type":"user","uuid":"u9","parentUuid":"u8","isSidechain":false,"message":{"content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#,
            // queued_command WITHOUT origin -> omit and warn (Bloqueador 3)
            #"{"type":"attachment","uuid":"q-bad","parentUuid":"u9","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"prompt","prompt":"NO_ORIGIN_QUEUED"}}"#,
            // queued_command as final leaf with prompt as block list (Bloqueador 3)
            #"{"type":"attachment","uuid":"q-leaf","parentUuid":"q-bad","isSidechain":false,"attachment":{"type":"queued_command","commandMode":"prompt","origin":{"kind":"human"},"prompt":[{"type":"text","text":"Queued list prompt"}]}}"#,
        ]

        let file = try fixture.writeJSONLines("forms.jsonl", lines: lines)
        let conv = try ConversationReader.claude(file)

        #expect(conv.omittedUncertainCount == 1)
        #expect(conv.entries.count == 10)
        #expect(conv.entries[0].text == "/revisar: pagamentos")
        #expect(conv.entries[1].text == "/lint")
        #expect(conv.entries[2].kind == .speech(.program))
        #expect(conv.entries[2].text == "[Texto colado]\nSDK snippet\n[Fim do texto colado]")
        #expect(conv.entries[3].text == "[Texto colado pela pessoa]\n‹permissions>cam‹/permissions>\n[Fim do texto colado]")
        #expect(conv.entries[4].text == "[A pessoa enviou uma imagem]")
        #expect(conv.entries[5].kind == .speech(.program))
        #expect(conv.entries[5].text == "[Um programa enviou uma imagem]")
        #expect(conv.entries[6].text == "Pergunta: Qual banco?\nResposta: SQLite\nObservação: com modo WAL")
        #expect(conv.entries[7].text == "Use leia.txt")
        #expect(conv.entries[8].kind == .interruption)
        #expect(conv.entries[9].text == "Queued list prompt")
        #expect(!conv.entries.map(\.text).joined().contains("NO_ORIGIN_QUEUED"))
    }

    @Test func `falls back cleanly when last-prompt points to a record not yet written (Bloqueador 2)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let file = try fixture.writeJSONLines("unwritten-leaf.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"First question"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"First answer"}]}}"#,
            #"{"type":"last-prompt","leafUuid":"future-not-written-yet"}"#,
        ])

        let conv = try ConversationReader.claude(file)
        #expect(conv.entries.map(\.text) == ["First question", "First answer"])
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

    @Test func `skips oversized lines with notice, resumes after broken chain without merging abandoned branches, and ignores tools in speech budget (Bloqueador 4)`() throws {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }

        let hugePayload = String(repeating: "Z", count: 600)
        // Oversized tool_result breaks parentUuid chain, and an abandoned branch sits before it.
        let file = try fixture.writeJSONLines("oversized-chain.jsonl", lines: [
            #"{"type":"user","uuid":"u1","parentUuid":null,"origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Old live prompt"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"m1","content":[{"type":"text","text":"Old live reply"}]}}"#,
            #"{"type":"user","uuid":"u-abandoned","parentUuid":"a1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"ABANDONED_MUST_NOT_MERGE"}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"a1","origin":{"kind":"human"},"isSidechain":false,"message":{"content":"Before giant line"}}"#,
            // Oversized line (> maxLineBytes = 400) that holds uuid "tr-giant"
            #"{"type":"user","uuid":"tr-giant","parentUuid":"u2","isSidechain":false,"message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"\#(hugePayload)"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"tr-giant","isSidechain":false,"message":{"id":"m2","content":[{"type":"text","text":"After giant line"}]}}"#,
        ])

        var limits = HandoffLimits.standard
        limits.maxLineBytes = 400
        let prepared = try HandoffText.prepare(
            sources: [HandoffSource(agentName: "Claude Code", kind: .claude(file: file))],
            branch: nil,
            files: [],
            limits: limits
        )
        let page = try prepared.page(after: nil, limit: 8_192)
        #expect(page.text.contains("After giant line"))
        #expect(page.text.contains("Before giant line"))
        #expect(page.text.contains("Old live prompt"))
        #expect(!page.text.contains("ABANDONED_MUST_NOT_MERGE"))
        #expect(page.text.contains("acima do limite de tamanho"))
        #expect(page.text.contains("ponto anterior legível"))

        // Read byte limit reached before finding any speech -> warns, NEVER says "Sem mensagens anteriores registradas."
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
        let link = try fixture.createSymlink("link.jsonl", to: surrogate)
        #expect(throws: ConversationFailure.notRegularFile) { try ConversationReader.claude(link) }
        #expect(throws: ConversationFailure.notRegularFile) { try ConversationReader.claude(fixture.directory) }
        let fifo = try fixture.createFIFO("pipe.jsonl")
        #expect(throws: ConversationFailure.notRegularFile) { try ConversationReader.claude(fifo) }
        #expect(throws: ConversationFailure.notRegularFile) {
            try ConversationReader.claude(surrogate, expectedUID: geteuid() &+ 1)
        }
    }
}
