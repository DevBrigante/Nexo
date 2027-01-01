import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

struct ChatAnnouncementsTests {
    private func request(_ state: ChatQuestion.State) -> ChatItem {
        ChatItem(id: "p", body: .request(ChatQuestion(
            id: "1", agent: .claudeCode, kind: .command, lines: [.text("npm test")],
            options: [.init(id: "n", kind: .refuse), .init(id: "s", kind: .allowOnce)], state: state
        )))
    }

    @Test func `a question is told once, without its command`() {
        let empty = ChatViewState(agent: .claudeCode)
        var asked = empty
        asked.items = [request(.waiting)]
        #expect(ChatAnnouncements.between(empty, and: asked) == ["Claude Code quer rodar um comando"])
        #expect(ChatAnnouncements.between(asked, and: asked).isEmpty)
        var sending = asked
        sending.items = [request(.sending)]
        #expect(ChatAnnouncements.between(asked, and: sending) == ["Enviando resposta…"])
        var over = asked
        over.items = [request(.expired)]
        #expect(ChatAnnouncements.between(sending, and: over) == ["A pergunta expirou. O comando não foi permitido."])
        // A chat that was opened with it.
        #expect(ChatAnnouncements.between(empty, and: over).isEmpty)
    }

    @Test func `a stop says where the message is`() {
        var old = ChatViewState(agent: .codex, items: [.init(id: "m", body: .person(.init(text: "Oi")))], work: .working(since: .now))
        var stopping = old
        stopping.work = .stopping
        #expect(ChatAnnouncements.between(old, and: stopping) == ["Parando…"])
        old = stopping
        var back = stopping
        back.work = .idle
        back.items = []
        back.composer.text = "Oi"
        back.composerVersion = 1
        #expect(ChatAnnouncements.between(old, and: back) == ["Resposta parada. A mensagem voltou para o campo."])
        var stopped = stopping
        stopped.work = .idle
        stopped.items.append(.init(id: "s", body: .stop(.stopped(message: "m"))))
        #expect(ChatAnnouncements.between(old, and: stopped) == ["Resposta parada."])
        stopped.items[1].body = .stop(.unconfirmed)
        #expect(ChatAnnouncements.between(old, and: stopped) == ["Não deu para confirmar se o agente parou."])
    }

    @Test func `nothing says that it stopped without a sign of it`() {
        let stopping = ChatViewState(agent: .codex, work: .stopping)
        var idle = stopping
        idle.work = .idle
        #expect(ChatAnnouncements.between(stopping, and: idle).isEmpty)
    }

    @Test func `an answer of the agent is not read by itself`() {
        let empty = ChatViewState(agent: .codex)
        var answered = empty
        answered.items = [.init(id: "a", body: .agent("Pronto."))]
        #expect(ChatAnnouncements.between(empty, and: answered).isEmpty)
    }

    @Test func `a mention that broke is told`() {
        var old = ChatViewState(agent: .codex)
        old.composer.mentions = [.init(target: .file("a.txt"), name: "a.txt", offset: 0)]
        var new = old
        new.composer.mentions[0].problem = .missingFile
        #expect(ChatAnnouncements.between(old, and: new) == ["Esse arquivo não existe mais. Tire a menção para enviar."])
    }
}
