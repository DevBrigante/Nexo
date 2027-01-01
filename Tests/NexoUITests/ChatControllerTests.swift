import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

@MainActor
struct ChatControllerTests {
    private let service = ChatServiceStub()
    private let turn = UUID()

    private func controller() -> ChatController {
        let timing = ChatController.Timing(draftPause: .milliseconds(1), frame: .milliseconds(1))
        return ChatController(service.summary, scene: ChatScene(agent: .claudeCode), timing: timing) { [service] in try await service.ask($0) }
    }

    private func open() async throws -> ChatController {
        let controller = controller()
        controller.linkChanged(to: .connected)
        try await until { controller.state.unavailable == nil }
        return controller
    }

    private func until(_ isDone: () -> Bool, _ location: SourceLocation = #_sourceLocation) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while !isDone() {
            guard ContinuousClock.now < limit else { return #expect(isDone(), "It took too long", sourceLocation: location) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func write(_ text: String, in controller: ChatController) { controller.act(.draftChanged(ChatComposerState(text: text))) }

    private func send(_ text: String, in controller: ChatController) {
        write(text, in: controller)
        controller.act(.send(ChatComposerState(text: text), version: controller.state.composerVersion))
    }

    private func people(_ controller: ChatController) -> [ChatPersonMessage] {
        controller.state.items.compactMap { if case .person(let message) = $0.body { message } else { nil } }
    }

    private func notices(_ controller: ChatController) -> [String] {
        controller.state.items.compactMap { if case .notice(let notice) = $0.body { notice.title } else { nil } }
    }

    // MARK: The state

    @Test func `nothing is sent before the chat is open or while there is no service`() async throws {
        let controller = controller()
        #expect(controller.state.unavailable == "Reconectando ao serviço do Nexo…")
        controller.linkChanged(to: .otherVersion)
        #expect(controller.state.unavailable == "O serviço do Nexo é de outra versão.")
        send("Oi", in: controller)
        controller.linkChanged(to: .connected)
        try await until { controller.state.unavailable == nil }
        #expect(service.sent.isEmpty && controller.state.composer.text == "Oi")
    }

    @Test func `updates that come before the state are not lost`() async throws {
        let controller = controller()
        service.hold { if case .attach = $0 { true } else { false } }
        controller.linkChanged(to: .connected)
        try await until { service.attaches == 1 }
        let old = service.update(.storage(isFailing: true))
        controller.receive(old)
        let next = ChatPieces.message("Oi", turn: turn, at: 1)
        // The state has the first one in it, and not the second.
        let state = service.snapshot
        service.answers = [({ if case .attach = $0 { true } else { false } }, .snapshot(state))]
        controller.receive(service.update(.entry(next, replacing: nil)))
        service.release()
        try await until { controller.replica != nil }
        #expect(people(controller).map(\.text) == ["Oi"])
        #expect(service.attaches == 1)
    }

    @Test func `a window that fell behind asks again and shows what it has meanwhile`() async throws {
        service.entries = [ChatPieces.message("Oi", turn: turn, at: 1)]
        let controller = try await open()
        service.hold { if case .attach = $0 { true } else { false } }
        service.entries.append(ChatPieces.message("Olá", .assistant, turn: turn, at: 2))
        controller.receive(service.update(.resync))
        try await until { service.attaches == 2 }
        #expect(controller.state.items.count == 1)
        controller.receive(service.update(.storage(isFailing: false)))
        #expect(service.attaches == 2)
        service.release()
        try await until { controller.state.items.count == 2 }
    }

    @Test func `the answer of a connection that fell changes nothing`() async throws {
        let controller = controller()
        service.hold { if case .attach = $0 { true } else { false } }
        controller.linkChanged(to: .connected)
        try await until { service.attaches == 1 }
        controller.linkChanged(to: .connecting)
        service.release()
        try await Task.sleep(for: .milliseconds(20))
        #expect(controller.replica == nil && controller.state.unavailable == ChatLink.connecting.problem)
        controller.linkChanged(to: .connected)
        try await until { controller.replica != nil }
    }

    @Test func `a chat that was deleted leaves`() async throws {
        let controller = try await open()
        var isGone = false
        controller.onGone = { isGone = true }
        service.answers = [({ if case .attach = $0 { true } else { false } }, .refused(.unknownChat))]
        controller.receive(service.update(.resync))
        try await until { isGone }
    }

    // MARK: The draft

    @Test func `the draft is saved with the last revision, and only the last text goes`() async throws {
        let controller = try await open()
        write("A", in: controller)
        write("Ar", in: controller)
        try await until { service.draft.draft?.text == "Ar" }
        write("Arruma", in: controller)
        try await until { service.draft.draft?.text == "Arruma" }
        #expect(service.attaches == 1)
        write("", in: controller)
        try await until { service.draft.draft == nil }
    }

    @Test func `its own save is not a change of another window`() async throws {
        let controller = try await open()
        write("A", in: controller)
        try await until { service.draft.draft?.text == "A" }
        controller.receive(service.update(.draft(revision: service.draft.revision)))
        try await Task.sleep(for: .milliseconds(20))
        #expect(service.attaches == 1 && controller.state.composer.text == "A")
    }

    @Test func `a draft that changed in the service comes before what is being written`() async throws {
        let controller = try await open()
        write("Resto", in: controller)
        try await until { service.draft.draft?.text == "Resto" }
        service.draft = .init(revision: UUID(), draft: .init(text: "Voltou\n\nResto"))
        let version = controller.state.composerVersion
        write("Resto novo", in: controller)
        try await until { service.draft.draft?.text == "Voltou\n\nResto novo" }
        #expect(controller.state.composer.text == "Voltou\n\nResto novo" && controller.state.composerVersion == version + 1)
    }

    @Test func `what was written with no service is saved by the next one`() async throws {
        let controller = try await open()
        controller.linkChanged(to: .connecting)
        write("Sem serviço", in: controller)
        try await Task.sleep(for: .milliseconds(20))
        #expect(service.saves.isEmpty)
        controller.linkChanged(to: .connected)
        try await until { service.draft.draft?.text == "Sem serviço" }
        #expect(controller.state.composer.text == "Sem serviço")
    }

    @Test func `closing saves first and lets the chat go on`() async throws {
        let controller = try await open()
        write("Depois", in: controller)
        await controller.close()
        #expect(service.draft.draft?.text == "Depois")
        #expect(service.requests.last == .detach(service.chat))
    }

    // MARK: Sending

    @Test func `a message goes out once, even when asked for twice`() async throws {
        let controller = try await open()
        write("Oi", in: controller)
        let version = controller.state.composerVersion
        service.hold { if case .send = $0 { true } else { false } }
        controller.act(.send(ChatComposerState(text: "Oi"), version: version))
        controller.act(.send(ChatComposerState(text: "Oi"), version: version))
        try await until { service.sent.count == 1 }
        #expect(people(controller).map(\.delivery) == [.sending] && controller.state.composer.isEmpty)
        let message = service.sent[0]
        controller.receive(service.update(.entry(ChatPieces.message("Oi", id: message.id, turn: turn, at: 1), replacing: nil)))
        service.release()
        try await until { controller.state.unavailable == nil }
        #expect(people(controller).count == 1 && service.sent.count == 1)
    }

    @Test func `a refused message goes back to the field before what was written meanwhile`() async throws {
        let controller = try await open()
        service.hold { if case .send = $0 { true } else { false } }
        service.answers = [({ if case .send = $0 { true } else { false } }, .refused(.providerUnavailable))]
        send("Primeira", in: controller)
        try await until { service.sent.count == 1 }
        write("Segunda", in: controller)
        service.release()
        try await until { controller.state.composer.text == "Primeira\n\nSegunda" }
        #expect(people(controller).isEmpty)
        #expect(notices(controller) == ["A mensagem não foi enviada. O Claude Code não está disponível neste Mac."])
        // The same message, for the service to know it if it had gone.
        try await until { service.draft.draft?.id == service.sent[0].id }
    }

    @Test func `with the answer lost, the chat says if the message got there`() async throws {
        let controller = try await open()
        service.answers = [({ if case .send = $0 { true } else { false } }, nil)]
        service.hold { if case .attach = $0 { true } else { false } }
        send("Oi", in: controller)
        try await until { service.attaches == 2 }
        service.entries = [ChatPieces.message("Oi", id: service.sent[0].id, turn: turn, at: 1)]
        service.release()
        try await until { people(controller).map(\.delivery) == [.sent] }
        #expect(controller.state.composer.isEmpty && service.sent.count == 1 && notices(controller).isEmpty)
    }

    @Test func `one that did not get there goes back to the field, and nothing sends it again`() async throws {
        let controller = try await open()
        service.hold { if case .send = $0 { true } else { false } }
        send("Oi", in: controller)
        try await until { service.sent.count == 1 }
        controller.linkChanged(to: .connecting)
        controller.linkChanged(to: .connected)
        try await until { controller.state.composer.text == "Oi" }
        service.release()
        try await Task.sleep(for: .milliseconds(20))
        #expect(service.sent.count == 1 && people(controller).isEmpty)
        #expect(controller.state.composer.text == "Oi")
    }

    @Test func `one that got there late leaves the field`() async throws {
        let controller = try await open()
        service.answers = [({ if case .send = $0 { true } else { false } }, nil)]
        send("Oi", in: controller)
        try await until { controller.state.composer.text == "Oi" }
        controller.receive(service.update(.entry(ChatPieces.message("Oi", id: service.sent[0].id, turn: turn, at: 1), replacing: nil)))
        try await until { controller.state.composer.isEmpty && people(controller).count == 1 }
        #expect(notices(controller).isEmpty)
    }

    @Test func `the draft of a message that was sent does not come back`() async throws {
        let controller = try await open()
        write("Oi", in: controller)
        try await until { service.draft.draft?.text == "Oi" }
        controller.act(.send(ChatComposerState(text: "Oi"), version: controller.state.composerVersion))
        try await until { service.sent.count == 1 }
        #expect(service.sent[0].id == service.draft.draft?.id)
        service.draft = .init(revision: UUID(), draft: nil)
        controller.receive(service.update(.draft(revision: service.draft.revision)))
        controller.receive(service.update(.entry(ChatPieces.message("Oi", id: service.sent[0].id, turn: turn, at: 1), replacing: nil)))
        write("Outra", in: controller)
        try await until { service.draft.draft?.text == "Outra" }
        #expect(service.attaches == 1 && service.draft.draft?.id != service.sent[0].id)
    }

    @Test func `sending again is a new message, and only when the person asks`() async throws {
        let message = UUID()
        service.entries = [ChatPieces.message("Oi", id: message, turn: turn, at: 1)]
        service.turns = [ChatPieces.turn(turn, .failed, .other, message: message)]
        let controller = try await open()
        #expect(service.sent.isEmpty)
        controller.act(.retry(item: message.uuidString))
        try await until { service.sent.count == 1 }
        #expect(service.sent[0].text == "Oi" && service.sent[0].id != message)
    }

    // MARK: While the agent works

    @Test func `stopping waits for the service`() async throws {
        service.turns = [ChatPieces.turn(turn, .running)]
        let controller = try await open()
        #expect(controller.state.work == .working(since: .init(timeIntervalSince1970: 100)))
        controller.act(.stop)
        controller.act(.stop)
        #expect(controller.state.work == .stopping)
        try await until { service.requests.contains(.interrupt(service.chat, turn: turn)) }
        controller.receive(service.update(.turn(ChatPieces.turn(turn, .interrupted))))
        try await until { controller.state.work == .idle }
        #expect(service.requests.count { if case .interrupt = $0 { true } else { false } } == 1)
    }

    @Test func `a question is answered once, with what it offers`() async throws {
        let question = ChatPieces.question(turn: turn, command: "npm test")
        service.turns = [ChatPieces.turn(turn, .running)]
        service.questions = [question]
        let controller = try await open()
        controller.act(.answer(request: question.id.uuidString, option: "always"))
        controller.act(.answer(request: question.id.uuidString, option: "allow"))
        controller.act(.answer(request: question.id.uuidString, option: "deny"))
        try await until { service.requests.contains(.permissionReply(service.chat, turn: turn, question: question.id, option: "allow")) }
        guard case .request(let shown)? = controller.state.items.last?.body else { Issue.record("No question"); return }
        #expect(shown.state == .sending)
        #expect(service.requests.count { if case .permissionReply = $0 { true } else { false } } == 1)
    }

    // MARK: Choices

    @Test func `a permission is on the screen only after it is confirmed`() async throws {
        let controller = try await open()
        controller.act(.setPermission(.edits))
        try await until { service.selection.desired?.permission == .acceptEdits && controller.state.permission.requested == .edits }
        #expect(controller.state.permission.mode == .ask)
        service.selection.confirmedPermission = .acceptEdits
        service.selection.status = .confirmed
        controller.receive(service.update(.selection(service.selection)))
        try await until { controller.state.permission.mode == .edits && controller.state.permission.requested == nil }
    }

    @Test func `a chat with no account starts with the first one that works, asking for permission`() async throws {
        service.selection = .init(revision: UUID(), desired: nil, status: .pending)
        _ = try await open()
        #expect(service.selection.desired == .init(accountID: service.account, permission: .ask))
    }

    @Test func `an account that cannot be used says why`() async throws {
        service.answers = [({ if case .catalog = $0 { true } else { false } }, .catalogUnavailable(.incompatibleVersion))]
        let controller = controller()
        controller.linkChanged(to: .connected)
        try await until { controller.state.unavailable == "O Chat ainda não funciona com esta versão do Claude Code." }
        send("Oi", in: controller)
        #expect(service.sent.isEmpty && controller.state.composer.text == "Oi")
    }

    // MARK: Attachments

    @Test func `a file is in the field after the service has its copy`() async throws {
        let controller = try await open()
        let file = ChatDTO.Attachment(id: UUID(), name: "tela.png", mediaType: "image/png", sizeBytes: 9, kind: .image)
        func isFile(_ request: ChatRequest) -> Bool { if case .attachFile = request { true } else { false } }
        service.answers = [(isFile, .attached(file)), (isFile, .refused(.fileTooLarge))]
        let version = controller.state.composerVersion
        await controller.attach(files: [("/tmp/tela.png", "image/png"), ("/tmp/grande.png", "image/png")])
        #expect(controller.state.composer.attachments.map(\.name) == ["tela.png"] && controller.state.composerVersion == version)
        #expect(notices(controller) == ["O arquivo é grande demais."])
        try await until { service.draft.draft?.attachments == [file] }
        send("Veja", in: controller)
        try await until { service.sent.first?.attachments == [file] }
    }

    // MARK: Context

    @Test func `a compaction is asked for once, and its failure can be tried again`() async throws {
        service.capabilities.compacts = true
        service.context.usage = .init(used: 300_000, total: 1_000_000, threshold: 367_000, readAt: .init(timeIntervalSince1970: 0))
        let controller = try await open()
        service.hold { if case .compact = $0 { true } else { false } }
        controller.act(.compact)
        controller.act(.compact)
        #expect(controller.state.context?.isCompacting == true)
        func asks() -> Int { service.requests.count { if case .compact = $0 { true } else { false } } }
        try await until { asks() == 1 }
        let failed = ChatDTO.Compaction(
            id: UUID(), turnID: nil, origin: .manual, state: .failed, before: nil, after: nil, failure: nil, at: .init(timeIntervalSince1970: 9)
        )
        service.answers = [({ if case .compact = $0 { true } else { false } }, .context(.init(compaction: failed)))]
        controller.receive(service.update(.context(.init(usage: service.context.usage, compaction: failed))))
        service.release()
        try await until { controller.state.context?.isCompacting == false }
        #expect(controller.state.items.last?.body == .compaction(.failed(canRetry: true)))
        controller.act(.retry(item: ChatTranslation.compactionID))
        try await until { asks() == 2 }
    }

    @Test func `a message that waits for a compaction can come back to the field`() async throws {
        let controller = try await open()
        send("Agora a lista", in: controller)
        try await until { controller.state.unavailable == nil && !service.sent.isEmpty }
        let message = service.sent[0], waiting = ChatDTO.Waiting(revision: UUID(), message: message)
        controller.receive(service.update(.context(.init(waiting: waiting))))
        try await until { controller.state.hasWaiting }
        #expect(people(controller).map(\.text) == ["Agora a lista"])
        #expect(controller.state.sendBlock() == .compacting)
        // As the service does it: the same message is the draft again.
        let revision = UUID()
        service.draft = .init(revision: revision, draft: message)
        service.answers = [({ if case .cancelWaiting = $0 { true } else { false } }, .draftSaved(revision: revision))]
        controller.act(.cancelWaiting)
        controller.receive(service.update(.draft(revision: revision)))
        controller.receive(service.update(.context(.init())))
        try await until { controller.state.composer.text == "Agora a lista" && !controller.state.hasWaiting }
        #expect(people(controller).isEmpty && service.sent.count == 1)
    }

    @Test func `a chat that starts with an image takes its name from it`() async throws {
        service.title = ""
        let controller = try await open()
        let image = ChatDTO.Attachment(id: UUID(), name: "tela.png", mediaType: "image/png", sizeBytes: 10, kind: .image)
        service.answers = [({ if case .attachFile = $0 { true } else { false } }, .attached(image))]
        await controller.attach(files: [(path: "/Volumes/casa/tela.png", mediaType: "image/png")])
        controller.act(.send(controller.state.composer, version: controller.state.composerVersion))
        try await until { service.requests.contains(.rename(service.chat, title: "tela.png")) }
    }
}
