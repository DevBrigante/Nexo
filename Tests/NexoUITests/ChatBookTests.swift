import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

@MainActor
struct ChatBookTests {
    private let service = ChatShelfStub()
    private let project = UUID(), other = UUID()

    private func book() async throws -> ChatBook {
        let timing = ChatController.Timing(draftPause: .milliseconds(1), frame: .milliseconds(1))
        let book = ChatBook(home: "/Volumes/casa", timing: timing) { [service] in try await service.ask($0) }
        book.projectsChanged(to: [project, other])
        book.linkChanged(to: .connected)
        book.use()
        try await until { book.library.read.count == 3 }
        return book
    }

    private func until(_ isDone: () -> Bool, _ location: SourceLocation = #_sourceLocation) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while !isDone() {
            guard ContinuousClock.now < limit else { return #expect(isDone(), "It took too long", sourceLocation: location) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    private func isReady(_ book: ChatBook) -> Bool { book.open?.state.unavailable == nil && book.open != nil }

    @Test func `without a use of the chats nothing is asked, and a new one reads first the list of its project`() async throws {
        service.add("", in: project)
        let book = ChatBook(home: "/Volumes/casa") { [service] in try await service.ask($0) }
        book.projectsChanged(to: [project, other])
        book.linkChanged(to: .connected)
        book.newChat(in: project)
        try await until { isReady(book) }
        #expect(book.library.read == [project])
        #expect(service.count { if case .list = $0 { true } else { false } } == 1)
        // The empty one that was there is the one that opens.
        #expect(book.open?.chat.id == service.chats.first?.id && service.chats.count == 1)
    }

    @Test func `each list has the chats of its project, and the most recent first`() async throws {
        service.add("Filtros", in: project)
        service.add("Relatório", in: project)
        service.add("Ideias", in: nil)
        service.add("Velho", in: project, isArchived: true)
        service.add("", in: project)
        let book = try await book()
        #expect(book.library.list(of: project).map(\.title) == ["Relatório", "Filtros"])
        #expect(book.library.list(of: nil).map(\.title) == ["Ideias"])
        #expect(book.library.list(of: project, isArchived: true).map(\.title) == ["Velho"])
    }

    @Test func `a new chat uses the agent of the last one, and is in no list`() async throws {
        service.add("Filtros", in: project, .codex)
        service.add("Ideias", in: nil, .antigravity)
        let book = try await book()
        book.newChat(in: project)
        try await until { isReady(book) || book.open?.summary.provider == .codex }
        #expect(service.opened == [.codex])
        #expect(book.library.list(of: project).count == 1)
    }

    @Test func `an empty chat that is left leaves nothing behind`() async throws {
        let book = try await book()
        book.newChat(in: project)
        try await until { isReady(book) }
        let id = try #require(book.open?.chat.id)
        await book.leave()
        #expect(book.open == nil && service.deleted == [id] && service.chats.isEmpty)
    }

    @Test func `one with something written stays, and comes back with it`() async throws {
        let book = try await book()
        book.newChat(in: project)
        try await until { isReady(book) }
        let id = book.open?.chat.id
        book.open?.act(.draftChanged(ChatComposerState(text: "Ainda não mandei")))
        await book.leave()
        #expect(service.deleted.isEmpty)
        book.newChat(in: project)
        #expect(book.open?.chat.id == id && service.opened.count == 1)
        try await until { book.open?.state.composer.text == "Ainda não mandei" }
    }

    @Test func `a chat whose conversation never came is never deleted`() async throws {
        let book = try await book()
        book.newChat(in: project)
        service.hold { if case .attach = $0 { true } else { false } }
        try await until { service.count { if case .attach = $0 { true } else { false } } == 1 }
        await book.leave()
        service.release()
        #expect(service.deleted.isEmpty)
    }

    @Test func `the answer of a chat that the person gave up on opens nothing`() async throws {
        let chat = service.add("Filtros", in: project)
        let book = try await book()
        service.hold { if case .open = $0 { true } else { false } }
        book.newChat(in: other)
        try await until { service.opened.count == 1 }
        book.show(chat.id)
        service.release()
        try await until { book.library.untold(in: other) != nil }
        #expect(book.open?.chat.id == chat.id)
    }

    @Test func `another project or another agent takes what was written along`() async throws {
        let book = try await book()
        book.newChat(in: project)
        try await until { isReady(book) }
        let first = book.open?.chat.id
        book.open?.act(.draftChanged(ChatComposerState(text: "Arruma o login")))
        book.moveNew(to: other)
        try await until { book.open?.chat.project == other }
        #expect(book.open?.state.composer.text == "Arruma o login")
        try await until { service.deleted == [first].compactMap(\.self) }
        // After that it is that chat of that project.
        #expect(book.library.untold(in: project) == nil)
    }

    @Test func `a conversation never changes project`() async throws {
        let chat = service.add("Filtros", in: project)
        service.entries[chat.id] = [ChatPieces.message("Oi", turn: UUID(), at: 1)]
        let book = try await book()
        book.show(chat.id)
        try await until { isReady(book) }
        book.moveNew(to: other)
        #expect(service.opened.isEmpty && book.open?.chat.project == project)
    }

    @Test func `without the service a new chat says why it did not open`() async throws {
        let book = try await book()
        var problems: [String] = []
        book.onProblem = { problems.append($0) }
        book.linkChanged(to: .otherVersion)
        book.newChat(in: project)
        #expect(book.open == nil && problems == ["O serviço do Nexo é de outra versão."])
        book.linkChanged(to: .connected)
        service.answers = [({ if case .open = $0 { true } else { false } }, .refused(.storageFailed))]
        book.newChat(in: project)
        try await until { problems.count == 2 }
        #expect(problems.last == "Não deu para abrir um chat novo. O Nexo não conseguiu salvar. Libere espaço no Mac.")
    }

    @Test func `a chat that is deleted elsewhere gives its place to an empty one`() async throws {
        let chat = service.add("Filtros", in: project)
        let book = try await book()
        service.chats = []
        book.show(chat.id)
        try await until { book.open.map { $0.chat.id != chat.id } ?? false }
        #expect(book.open?.chat.project == project && book.library.list(of: project).isEmpty)
    }

    @Test func `a list that was on its way does not undo what came meanwhile`() async throws {
        let chat = service.add("Filtros", in: project)
        let book = try await book()
        service.answers = [({ $0 == .list(project: project, after: nil) }, .list(.init(chats: [chat])))]
        service.hold { $0 == .list(project: project, after: nil) }
        book.refresh()
        var new = chat
        new.title = "Filtros salvos"
        book.receive(.init(chat: chat.id, epoch: UUID(), revision: 2, change: .summary(new)))
        service.release()
        try await until { service.answers.isEmpty }
        try await Task.sleep(for: .milliseconds(20))
        #expect(book.library.list(of: project).map(\.title) == ["Filtros salvos"])
    }

    @Test func `a list interrupted by a connection change can be read again`() async throws {
        let book = try await book()
        func projectReads() -> Int {
            service.count { if case .list(let listed, _) = $0 { listed == project } else { false } }
        }
        let before = projectReads()
        service.hold { if case .list(let project, _) = $0 { project == self.project } else { false } }
        book.refresh()
        try await until { projectReads() == before + 1 }
        book.linkChanged(to: .connecting)
        book.linkChanged(to: .connected)
        try await until { projectReads() == before + 2 }
        service.release()
    }
}
