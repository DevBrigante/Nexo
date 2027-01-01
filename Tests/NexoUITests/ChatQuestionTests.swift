import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

struct ChatQuestionTests {
    private typealias Option = ChatQuestion.Option
    private let refuse = Option(id: "no", kind: .refuse), once = Option(id: "yes", kind: .allowOnce)
    private let scoped = Option(id: "chat", kind: .allowScope, scope: "Permitir npm test neste chat")
    private let stop = Option(id: "stop", kind: .stop)

    private func request(
        _ lines: [ChatQuestion.Line] = [.text("npm test")], kind: ChatQuestion.Kind = .command, isIncomplete: Bool = false,
        options: [Option]? = nil, state: ChatQuestion.State = .waiting
    ) -> ChatQuestion {
        ChatQuestion(
            id: "1", agent: .codex, kind: kind, lines: lines, place: "~/app-pedidos", isIncomplete: isIncomplete,
            options: options ?? [once, refuse], state: state
        )
    }

    @Test func `refusing comes first and allowing once comes last`() {
        #expect(request(options: [once, scoped, stop, refuse]).options.map(\.id) == ["no", "chat", "yes"])
        #expect(request(options: [stop]).options.map(\.title) == ["Parar resposta"])
        #expect(request(options: [once, once, refuse]).options.count == 2)
        // Nobody knows what this one would allow.
        #expect(request(options: [refuse, Option(id: "x", kind: .allowScope, scope: "\u{200B}")]).options.map(\.id) == ["no"])
    }

    @Test func `what is not whole cannot be allowed`() {
        for lines: [ChatQuestion.Line] in [
            [], [.text(" ")], Array(repeating: .text("a"), count: ChatQuestion.lineLimit + 1),
            [.text(String(repeating: "a", count: ChatQuestion.textLimit + 1))],
            [.text(String(repeating: "\n", count: ChatQuestion.lineLimit + 1))],
        ] {
            let request = request(lines)
            #expect(request.isIncomplete && !request.canBeAllowed)
            #expect(request.options.map(\.id) == ["no"] && request.lines.count <= ChatQuestion.lineLimit)
            #expect(request.note == "Para fazer esse pedido de novo, use o Codex no terminal.")
        }
        #expect(!request(isIncomplete: true).canBeAllowed)
        #expect(request().canBeAllowed && request().note == nil)
    }

    @Test func `the lines are shown as they came`() {
        let request = request([.text("echo a\necho \u{202E}b"), .removed("antes"), .added("depois")])
        #expect(request.lines.map(\.shown) == ["echo a", "echo \\u202eb", "− antes", "+ depois"])
        #expect(request.summary == "echo a")
    }

    @Test func `each question and each end has its words`() {
        #expect(request().title == "Codex quer rodar um comando")
        #expect(request(kind: .change("Pedidos.tsx")).title == "Codex quer mudar Pedidos.tsx")
        #expect(request(kind: .internet).title == "Codex quer acesso a toda a internet")
        #expect(request(kind: .internet).placeText == "Qualquer site")
        func ending(_ state: ChatQuestion.State) -> String {
            let ending = request(state: state).ending
            return [ending?.text, ending?.subject, ending?.detail].compactMap(\.self).joined(separator: "|")
        }
        #expect(ending(.answered(.allowedOnce)) == "Você permitiu uma vez: |npm test")
        #expect(ending(.answered(.refused)) == "Você recusou: |npm test")
        #expect(ending(.expired) == "A pergunta expirou. O comando não foi permitido.")
        #expect(ending(.unconfirmed) == "Não deu para confirmar se o comando rodou.|Confira na pasta antes de pedir de novo.")
        #expect(ending(.unknown(.unconfirmed)).hasSuffix("Não deu para confirmar como a pergunta foi encerrada."))
        #expect(request().isOpen && request(state: .sending).isOpen && !request(state: .expired).isOpen)
        #expect(request().announcement == "Codex quer rodar um comando" && request(state: .sending).announcement == "Enviando resposta…")
    }

    @Test func `a short one is allowed only while all of it shows`() {
        var reading = ChatQuestionReading()
        reading.show(0...100, height: 100)
        #expect(reading.canAllow(0...100, height: 100, lines: 6))
        #expect(!reading.canAllow(30...100, height: 100, lines: 6))
        #expect(!reading.canAllow(0...60, height: 100, lines: 6))
        #expect(!reading.canAllow(nil, height: 100, lines: 6))
        #expect(!reading.canAllow(0...0, height: 0, lines: 0))
    }

    @Test func `a long one is allowed only open and read to its end`() {
        var reading = ChatQuestionReading()
        #expect(reading.isFolded(lines: 7) && !reading.isFolded(lines: 6))
        reading.show(0...90, height: 90)
        #expect(!reading.canAllow(0...90, height: 90, lines: 7))
        reading.unfold()
        #expect(!reading.canAllow(500...900, height: 900, lines: 40))
        // A jump to the end is not reading.
        reading.show(600...900, height: 900)
        #expect(!reading.canAllow(600...900, height: 900, lines: 40))
        for start in stride(from: CGFloat(0), through: 600, by: 200) { reading.show(start...(start + 300), height: 900) }
        #expect(reading.canAllow(600...900, height: 900, lines: 40))
        #expect(!reading.canAllow(400...700, height: 900, lines: 40))
        reading.reset()
        #expect(!reading.canAllow(600...900, height: 900, lines: 40))
    }
}
