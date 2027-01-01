import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

struct ChatStateTests {
    private func mention(_ name: String, at offset: Int, problem: ChatMentionChip.Problem? = nil) -> ChatMentionChip {
        ChatMentionChip(target: .chat(name), name: name, place: "app-pedidos", offset: offset, problem: problem)
    }

    private func attachments(_ count: Int, from first: Int = 0) -> [ChatAttachedFile] {
        (first..<first + count).map { ChatAttachedFile(id: "\($0)", name: "tela-\($0).png", kind: .image, bytes: 210_000) }
    }

    @Test func `nothing is sent while the agent answers or a menu is open`() {
        var state = ChatViewState(agent: .claudeCode)
        #expect(state.sendBlock() == .empty)
        state.composer.text = "Arruma o filtro"
        #expect(state.sendBlock() == nil)
        #expect(state.sendBlock(isMenuOpen: true) == .menuOpen)
        state.work = .working(since: .now)
        #expect(state.sendBlock() == .answering)
        state.work = .stopping
        #expect(state.sendBlock() == .answering)
        // The answer ended, and only its subagents go on.
        state.work = .subagents([.init(id: "1", kind: .subagent, name: "Testes")])
        #expect(state.sendBlock() == nil)
        state.unavailable = "Conecte o Claude Code para enviar."
        #expect(state.sendBlock() == .unavailable("Conecte o Claude Code para enviar."))
    }

    @Test func `escape stops only with nothing in the field`() {
        var state = ChatViewState(agent: .codex, work: .working(since: .now))
        #expect(state.escapeStops(state.composer))
        state.composer.text = " "
        #expect(!state.escapeStops(state.composer))
        state.composer = ChatComposerState(attachments: attachments(1))
        #expect(!state.escapeStops(state.composer))
        state.composer = ChatComposerState(mentions: [mention("Painel", at: 0)])
        #expect(!state.escapeStops(state.composer))
        state.composer = ChatComposerState()
        state.work = .stopping
        #expect(!state.escapeStops(state.composer))
        state.work = .idle
        #expect(!state.escapeStops(state.composer))
    }

    @Test func `a message goes back only with the agent stopped and where it was proved`() {
        var state = ChatViewState(agent: .codex)
        #expect(state.canEdit(ChatPersonMessage(text: "Oi", canGoBack: true)))
        #expect(!state.canEdit(ChatPersonMessage(text: "Oi")))
        state.work = .working(since: .now)
        #expect(!state.canEdit(ChatPersonMessage(text: "Oi", canGoBack: true)))
    }

    @Test func `what stops a message is said with its reason`() {
        #expect(ChatComposerState(text: " \n ").block == .empty)
        #expect(ChatComposerState(attachments: attachments(1)).block == nil)
        #expect(ChatComposerState(mentions: [mention("Painel", at: 0)]).block == nil)
        let broken = ChatComposerState(
            text: "Veja", mentions: [mention("Painel", at: 0), mention("Rotas", at: 4, problem: .deletedChat)]
        )
        #expect(broken.block?.message == "Esse chat foi apagado. Tire a menção para enviar.")
        #expect(ChatComposerState(attachments: attachments(34)).block?.message == "Cabem 32 anexos. Tire 2 anexos para enviar.")
        #expect(ChatComposerState(attachments: attachments(33)).block?.message == "Cabem 32 anexos. Tire 1 anexo para enviar.")
        #expect(ChatComposerState(text: String(repeating: "a", count: ChatComposerState.textLimit + 1)).block == .textTooLong)
        #expect(ChatSendBlock.answering.message == nil && ChatSendBlock.answering.help != nil)
    }

    @Test func `a message that comes back goes after the draft and loses nothing`() {
        var field = ChatComposerState()
        let message = ChatPersonMessage(
            text: "Faz o mesmo na 🙂", mentions: [mention("Painel", at: 15, problem: .deletedChat)], attachments: attachments(20)
        )
        field.takeBack(message)
        #expect(field.text == message.text && field.mentions.map(\.offset) == [15])
        // It is looked at again when it is sent.
        #expect(field.mentions[0].problem == nil)

        field = ChatComposerState(text: "Também 🙂", mentions: [mention("Rotas", at: 0)], attachments: attachments(20, from: 10))
        field.takeBack(message)
        #expect(field.text == "Também 🙂\n\nFaz o mesmo na 🙂")
        #expect(field.mentions.map(\.offset) == [0, 15 + "Também 🙂\n\n".utf16.count])
        #expect(field.attachments.count == 30)
        #expect(field.block == nil)

        field.takeBack(ChatPersonMessage(text: "", attachments: attachments(5, from: 40)))
        #expect(field.attachments.count == 35 && field.block == .tooManyAttachments(3))
    }

    @Test func `the text of the field has one letter for each mention`() {
        let mentions = [mention("A", at: 0), mention("B", at: 3), mention("C", at: 3)]
        let field = ChatFieldText.joined("oi 🙂", mentions).field
        #expect(field == "\u{FFFC}oi \u{FFFC}\u{FFFC}🙂")
        let back = ChatFieldText.split(field, places: [0, 4, 5])
        #expect(back.text == "oi 🙂" && back.offsets == [0, 3, 3])
        // Never between the halves of a letter, and never out of the text.
        let astray = [mention("A", at: 1), mention("B", at: 90), mention("C", at: -4)]
        #expect(ChatFieldText.joined("🙂", astray).field == "\u{FFFC}\u{FFFC}🙂\u{FFFC}")
        // A mark that nobody put there is not a mention.
        #expect(ChatFieldText.split("a\u{FFFC}b", places: []).text == "ab")
    }

    @Test func `what is pasted cannot bring a mention`() {
        #expect(ChatFieldText.clean("a\u{FFFC}b\r\nc\rd\u{7}\te") == "ab\nc\nd\te")
    }

    @Test func `voiceover reads what a mention is`() {
        #expect(mention("Painel", at: 0).spoken == "Menção, Painel, app-pedidos")
        let file = ChatMentionChip(target: .file("src/Lista.tsx"), name: "Lista.tsx", place: "src", offset: 0, problem: .missingFile)
        #expect(file.spoken == "Arquivo, Lista.tsx, src, Esse arquivo não existe mais. Tire a menção para enviar.")
    }
}

struct ChatTextsTests {
    @Test func `durations and sizes are short`() {
        #expect([-5, 0, 59, 60, 3599, 3600, 3900, 7500].map(ChatTexts.duration)
            == ["0 s", "0 s", "59 s", "1 min", "59 min", "1 h", "1 h 05", "2 h 05"])
        #expect([0, 999, 1000, 210_400, 999_600, 4_200_000, 4_000_000, 12_600_000, -1].map(ChatTexts.size)
            == ["0 B", "999 B", "1 KB", "210 KB", "1 MB", "4,2 MB", "4 MB", "13 MB", "0 B"])
        #expect(ChatTexts.size(.max) == "9,2 EB")
        let now = Date(timeIntervalSinceReferenceDate: 100)
        #expect(ChatTexts.seconds(from: now.addingTimeInterval(9), to: now) == 0)
        #expect(ChatTexts.seconds(from: .distantPast, to: .distantFuture) > 0)
        #expect(ChatTexts.seconds(from: Date(timeIntervalSinceReferenceDate: -.infinity), to: now) == 0)
    }

    @Test func `the line above the field says what goes on`() {
        let now = Date(timeIntervalSinceReferenceDate: 1000), start = now.addingTimeInterval(-48)
        func waiting(_ kinds: ChatWork.Waiting.Kind...) -> [ChatWork.Waiting] {
            kinds.enumerated().map { .init(id: "\($0.offset)", kind: $0.element, name: "x") }
        }
        #expect(ChatTexts.work(.working(since: start), now: now) == "Trabalhando há 48 s")
        #expect(ChatTexts.work(.working(since: start, waitsFor: waiting(.chat, .chat)), now: now) == "Esperando 2 chats")
        #expect(ChatTexts.work(.working(since: start, waitsFor: waiting(.command, .chat)), now: now)
            == "Esperando 1 chat e 1 comando")
        #expect(ChatTexts.work(.working(since: start, waitsFor: waiting(.command, .chat, .subagent, .subagent)), now: now)
            == "Esperando 1 chat, 1 comando e 2 subagentes")
        #expect(ChatTexts.work(.stopping, now: now) == "Parando…")
        #expect(ChatTexts.work(.subagents(waiting(.subagent, .subagent)), now: now) == "2 subagentes continuam trabalhando")
        #expect(ChatTexts.work(.subagents(waiting(.subagent)), now: now) == "1 subagente continua trabalhando")
    }

    @Test func `an activity says what it did, and what it is about stands out`() {
        func text(_ line: ChatActivityLine) -> String {
            ChatTexts.activity(line).map { $0.isStrong ? "[\($0.text)]" : $0.text }.joined()
        }
        #expect(text(.init(kind: .read, state: .done, subject: .count(6), search: "filtro"))
            == "Leu [6 arquivos] e procurou por [filtro]")
        #expect(text(.init(kind: .command, state: .running, subject: .name("npm run lint"))) == "Rodando [npm run lint]")
        #expect(text(.init(kind: .message, state: .done, subject: .count(1), target: "Painel"))
            == "Enviou [1 mensagem] para [Painel]")
        #expect(text(.init(kind: .read, state: .failed, subject: .name("Painel"))) == "Não conseguiu ler [Painel]")
        #expect(text(.init(kind: .command, state: .unknown, subject: .name("npm test")))
            == "Não deu para confirmar se terminou de rodar [npm test]")
        // The name of a command stays on one line, and nothing hides in it.
        #expect(text(.init(kind: .command, state: .done, subject: .name("a\nb\u{202E}c"))) == "Rodou [a bc]")
        for kind in ChatActivityLine.Kind.allCases {
            for state in ChatActivityLine.State.allCases { #expect(!text(.init(kind: kind, state: state)).isEmpty) }
        }
    }

    @Test func `text from outside is only letters`() {
        #expect(ChatPlainText.line("  <b>oi</b>\u{2028}[x](https://exemplo.test) ") == "<b>oi</b> [x](https://exemplo.test)")
        #expect(ChatPlainText.line(String(repeating: "a", count: 500), limit: 10) == "aaaaaaaaa…")
        #expect(ChatPlainText.message("a\r\nb\u{202E}c\u{7}\u{FFFC}\td") == "a\nbc\td")
        #expect(ChatPlainText.message("👩‍👧 família") == "👩‍👧 família")
    }

    @Test func `the spaces at the ends of a mention name are part of it`() {
        for (spaced, plain) in [(" AGENTS.md", "AGENTS.md"), ("config.swift ", "config.swift")] {
            #expect(ChatPlainText.mentionName(spaced) == spaced)
            #expect(ChatPlainText.mentionName(spaced) != ChatPlainText.mentionName(plain))
            let chip = ChatMentionChip(target: .file(spaced), name: spaced, offset: 0)
            #expect(chip.spoken == "Arquivo, \(spaced)")
            let row = ChatMentionCandidate(target: .file(spaced), name: spaced)
            #expect(row.spoken(at: 0, of: 1) == "Arquivo, \(spaced), 1 de 1")
        }
        #expect(ChatPlainText.mentionName("\n a\u{202E}\u{7}.md \r\n") == " a.md ")
    }

    @Test func `the limit counts what is shown`() {
        #expect(ChatPlainText.line("ab\u{200B}\u{200B}\u{200B}c", limit: 3) == "abc")
        #expect(ChatPlainText.line("abc     ", limit: 3) == "abc")
        #expect(ChatPlainText.line("abc  d", limit: 3) == "ab…")
        #expect(ChatPlainText.line("abc", limit: 0).isEmpty && ChatPlainText.mentionName("abc", limit: -1).isEmpty)
    }

    @Test func `a mark that came in the text is not where a mention goes`() {
        let joined = ChatFieldText.joined("a\u{FFFC}b c", [ChatMentionChip(target: .file("A"), name: "A", offset: 4)])
        #expect(joined.field == "ab \u{FFFC}c" && joined.places == [3])
    }

    @Test func `nothing hides in what is asked`() {
        #expect(ChatPlainText.exact("rm \u{202E}x\u{200B}\u{A0}\t\r\u{1B}[0m\nfim")
            == "rm \\u202ex\\u200b\\u00a0\\t\\r\\u001b[0m\nfim")
        #expect(ChatPlainText.exact("a\u{E0041}\u{3164}") == "a\\u{e0041}\\u3164")
        #expect(ChatPlainText.exact("echo ação 'ok'") == "echo ação 'ok'")
    }
}
