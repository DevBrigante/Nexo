import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

@MainActor
struct ChatTranslationTests {
    private let service = ChatServiceStub()
    private let turn = UUID(), message = UUID()
    private let scene = ChatScene(agent: .claudeCode, home: "/Volumes/ana", folder: "/Volumes/ana/app-pedidos")

    private func items(_ state: ChatDTO.Turn.State, _ failure: ChatDTO.Turn.Failure? = nil, answered: Bool, then: [ChatDTO.Update.Change] = []) -> [ChatItem] {
        service.entries = [ChatPieces.message("Arruma o filtro", id: message, turn: turn, at: 1)]
        if answered { service.entries.append(ChatPieces.message("Vou ver.", .assistant, turn: turn, at: 2)) }
        service.turns = [ChatPieces.turn(turn, state, failure, message: message)]
        var replica = ChatReplica(service.snapshot)
        for change in then { _ = replica.apply(service.update(change)) }
        return ChatTranslation.items(replica, scene)
    }

    private func delivery(_ items: [ChatItem]) -> ChatPersonMessage.Delivery? {
        if case .person(let message)? = items.first?.body { message.delivery } else { nil }
    }

    private func notice(_ items: [ChatItem]) -> ChatNotice? { if case .notice(let notice)? = items.last?.body { notice } else { nil } }

    @Test func `a message says how far it got`() {
        #expect(delivery(items(.submitted, answered: false)) == .sending)
        #expect(delivery(items(.running, answered: false)) == .sent)
        #expect(delivery(items(.unknown, answered: false)) == .unconfirmed)
        #expect(delivery(items(.failed, .other, answered: false)) == .failed("O Claude Code não recebeu a mensagem."))
        #expect(delivery(items(.failed, .other, answered: true)) == .sent)
    }

    @Test func `each way to end has its words`() {
        #expect(items(.completed, answered: true).count == 2)
        #expect(items(.interrupted, answered: true).last?.body == .stop(.stopped(message: nil)))
        #expect(notice(items(.failed, .quota, answered: true))?.title == "O limite do Claude Code chegou ao fim")
        #expect(notice(items(.failed, .contextFull, answered: false))?.title == "Este chat encheu")
        #expect(notice(items(.failed, .processExited, answered: true))?.buttons.map(\.title) == ["Tentar de novo"])
        #expect(notice(items(.unknown, answered: true))?.kind == .unknown)
        #expect(notice(items(.unknown, answered: true))?.buttons.isEmpty == true)
    }

    @Test func `a stop that nobody confirmed is not a message in doubt`() {
        let stopping = ChatDTO.Update.Change.turn(ChatPieces.turn(turn, .running, message: message, isStopping: true))
        let ended = ChatDTO.Update.Change.turn(ChatPieces.turn(turn, .unknown, message: message))
        let items = items(.running, answered: false, then: [stopping, ended])
        #expect(delivery(items) == .sent)
        #expect(items.last?.body == .stop(.unconfirmed))
    }

    @Test func `the same thing done many times is one line`() {
        service.entries = [
            ChatPieces.activity(.command, turn: turn, at: 1), ChatPieces.activity(.command, turn: turn, at: 2),
            ChatPieces.activity(.command, .failed, turn: turn, at: 3), ChatPieces.activity(.tool, .completed, "WebSearch", turn: turn, at: 4),
        ]
        let lines = ChatTranslation.items(ChatReplica(service.snapshot), scene).compactMap { item in
            if case .activity(let line) = item.body { ChatTexts.activity(line).map(\.text).joined() } else { nil }
        }
        #expect(lines == ["Rodou 2 comandos", "Não conseguiu rodar 1 comando", "Usou WebSearch"])
    }

    // MARK: Questions

    private func request(_ question: ChatDTO.Question, _ state: ChatQuestion.State = .waiting) -> ChatQuestion {
        ChatTranslation.request(question, [:], scene, state: state)
    }

    @Test func `a question has all that the command line sent`() {
        let question = request(ChatPieces.question(
            turn: turn, command: "npm test", change: "Roda os testes", folder: "/Volumes/ana/app-pedidos",
            input: #"{"command":"npm test","description":"Roda os testes","timeout":5000}"#
        ))
        #expect(question.lines == [.text("npm test"), .text("Roda os testes"), .text("timeout: 5000")])
        #expect(question.placeText == "~/app-pedidos" && !question.isOutsideProject)
        #expect(question.options.map(\.kind) == [.refuse, .allowOnce])
    }

    @Test func `an edit shows what goes and what comes`() {
        let question = request(ChatPieces.question(
            .fileEdit, turn: turn, change: "/Volumes/ana/app-pedidos/Lista.tsx", folder: "/Volumes/ana/app-pedidos",
            input: #"{"file_path":"/Volumes/ana/app-pedidos/Lista.tsx","new_string":"b","old_string":"a","replace_all":true}"#
        ))
        #expect(question.kind == .change("Lista.tsx"))
        #expect(question.lines == [.text("/Volumes/ana/app-pedidos/Lista.tsx"), .removed("a"), .added("b"), .text("replace_all: 1")]
            || question.lines == [.text("/Volumes/ana/app-pedidos/Lista.tsx"), .removed("a"), .added("b"), .text("replace_all: true")])
    }

    @Test func `outside the project it is said, and a folder with the same start is outside`() {
        #expect(request(ChatPieces.question(turn: turn, command: "ls", folder: "/Volumes/ana/app-pedidos-2")).isOutsideProject)
        #expect(!request(ChatPieces.question(turn: turn, command: "ls", folder: "/Volumes/ana/app-pedidos/src")).isOutsideProject)
    }

    @Test func `nothing allows for longer than once, nor what is not whole`() {
        let always = ChatDTO.Question.Option(id: "always", label: "Sempre", kind: .allowAlways)
        let options = [always, .init(id: "allow", label: nil, kind: .allowOnce), .init(id: "stop", label: nil, kind: .cancel)]
        #expect(request(ChatPieces.question(turn: turn, command: "ls", options: options)).options.map(\.kind) == [.stop, .allowOnce])
        #expect(!request(ChatPieces.question(turn: turn, command: "ls", isIncomplete: true, options: options)).canBeAllowed)
    }

    @Test(arguments: [
        ("allow" as String?, ChatDTO.Question.Outcome.confirmed, ChatQuestion.State.answered(.allowedOnce)),
        ("deny", .confirmed, .answered(.refused)), (nil, .confirmed, .unconfirmed), ("allow", .unconfirmed, .unconfirmed), (nil, .expired, .expired),
    ])
    func `a question says how it ended`(_ answer: String?, _ outcome: ChatDTO.Question.Outcome, _ state: ChatQuestion.State) {
        let question = ChatPieces.question(turn: turn, command: "ls", answer: answer)
        service.questions = [question]
        var replica = ChatReplica(service.snapshot)
        _ = replica.apply(service.update(.questionSettled(question.id, outcome)))
        guard case .request(let shown)? = ChatTranslation.items(replica, scene).last?.body else { Issue.record("No question"); return }
        #expect(shown.state == state)
    }

    // MARK: The field

    @Test func `a draft goes and comes back the same`() throws {
        let other = ChatDTO.Reference(id: UUID(), project: nil)
        let file = ChatDTO.Attachment(id: UUID(), name: "tela.png", mediaType: "image/png", sizeBytes: 10, kind: .image)
        let draft = ChatDTO.Draft(text: "Veja e", mentions: [
            .init(target: .path("src/Lista.tsx", isFolder: false), utf16Offset: 5), .init(target: .chat(other, title: "Rotas"), utf16Offset: 6),
        ], attachments: [file])
        let field = ChatComposerState(draft), back = field.draft(draft.id, files: [file])
        #expect(field.mentions.map(\.name) == ["Lista.tsx", "Rotas"] && field.mentions[0].place == "src")
        #expect(back.text == draft.text && back.attachments == draft.attachments && back.mentions.map(\.target) == draft.mentions.map(\.target))
        #expect(ChatDTO.Reference(screenID: other.screenID) == other && ChatDTO.Reference(screenID: "x/y") == nil)
    }

    @Test func `a draft that changed in two places loses nothing`() {
        func field(_ text: String) -> ChatComposerState { ChatComposerState(text: text) }
        func merged(_ base: String, _ mine: String, _ theirs: String) -> String {
            ChatComposerState.merged(base: field(base), mine: field(mine), theirs: field(theirs)).text
        }
        #expect(merged("a", "a", "b") == "b")
        #expect(merged("a", "ab", "a") == "ab")
        #expect(merged("a", "ab", "") == "ab")
        #expect(merged("Resto", "Resto novo", "Voltou\n\nResto") == "Voltou\n\nResto novo")
        #expect(merged("", "Novo", "Voltou") == "Voltou\n\nNovo")
        #expect(merged("a", "b", "c") == "c\n\nb")
    }

    // MARK: Accounts

    @Test func `only what the service has proof of can be chosen`() {
        let replica = ChatReplica(service.snapshot)
        var offers = ChatOffers()
        offers.catalogs[service.account] = .ready(.init(models: nil, defaultModel: nil, permissions: [.ask, .acceptEdits]))
        let state = ChatTranslation.permission(replica, offers, requested: nil, failure: nil)
        #expect(state.isAvailable(.edits) && !state.isAvailable(.full) && state.mode == .ask && state.requested == nil)
    }

    @Test func `without a list there is only the model that the command line starts with`() {
        let other = UUID()
        var offers = ChatOffers(accounts: .init(
            revision: .init(source: "file", stamp: nil),
            accounts: [
                .init(id: service.account, provider: .claudeCode, name: "Trabalho", isEnabled: true),
                .init(id: other, provider: .claudeCode, name: "Conta pessoal", isEnabled: true),
            ], favorites: [], defaultPermission: .ask
        ))
        offers.catalogs[service.account] = .ready(.init(models: nil, defaultModel: nil, permissions: [.ask]))
        func state(isFixed: Bool) -> ChatModelState {
            ChatTranslation.models(offers, service.selection.desired, providers: [.claudeCode], isFixed: isFixed, now: .now)
        }
        #expect(state(isFixed: false).accounts.map(\.badge) == ["TR", "CP"])
        #expect(state(isFixed: false).title == "Modelo padrão")
        // What was said to one account stays with it.
        #expect(state(isFixed: true).accounts.map(\.id) == [service.account.uuidString])
    }
}
