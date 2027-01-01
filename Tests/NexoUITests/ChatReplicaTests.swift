import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

@MainActor
struct ChatReplicaTests {
    private let service = ChatServiceStub()
    private let turn = UUID()

    private func texts(_ replica: ChatReplica) -> [String] {
        replica.main.entries.compactMap { if case .message(let message) = $0.item { message.text } else { nil } }
    }

    @Test func `updates apply once and in order`() {
        var replica = ChatReplica(service.snapshot)
        let first = service.update(.entry(ChatPieces.message("Um", turn: turn, at: 1), replacing: nil))
        let second = service.update(.entry(ChatPieces.message("Dois", turn: turn, at: 2), replacing: nil))
        let outcome1 = replica.apply(first)
        #expect(outcome1 == .applied)
        let outcome2 = replica.apply(first)
        #expect(outcome2 == .old)
        let outcome3 = replica.apply(second)
        #expect(outcome3 == .applied)
        #expect(texts(replica) == ["Um", "Dois"])
    }

    @Test func `what was lost asks for the whole state`() {
        var replica = ChatReplica(service.snapshot)
        _ = service.update(.storage(isFailing: true))
        let outcome4 = replica.apply(service.update(.storage(isFailing: false)))
        #expect(outcome4 == .lost)
        let outcome5 = replica.apply(.init(chat: service.chat.id, epoch: UUID(), revision: 11, change: .storage(isFailing: true)))
        #expect(outcome5 == .lost)
        let outcome6 = replica.apply(.init(chat: service.chat.id, epoch: service.epoch, revision: 900, change: .resync))
        #expect(outcome6 == .lost)
        #expect(!replica.isStorageFailing)
    }

    @Test func `another chat changes nothing here`() {
        var replica = ChatReplica(service.snapshot)
        let outcome7 = replica.apply(.init(chat: UUID(), epoch: service.epoch, revision: 11, change: .storage(isFailing: true)))
        #expect(outcome7 == .old)
        #expect(!replica.isStorageFailing && replica.revision == 10)
    }

    @Test func `a text on its way leaves when the message is whole`() {
        var replica = ChatReplica(service.snapshot)
        let id = UUID(), structure = replica.structure
        for piece in ["Vou ", "ver."] { _ = replica.apply(service.update(.text(.init(messageID: id, turnID: turn, parentID: nil, text: piece)))) }
        #expect(replica.live.map(\.text) == ["Vou ver."])
        #expect(replica.structure == structure)
        _ = replica.apply(service.update(.entry(ChatPieces.message("Vou ver.", .assistant, id: id, turn: turn, at: 3), replacing: nil)))
        #expect(replica.live.isEmpty && texts(replica) == ["Vou ver."])
        _ = replica.apply(service.update(.text(.init(messageID: id, turnID: turn, parentID: nil, text: "tarde"))))
        #expect(replica.live.isEmpty)
    }

    @Test func `an entry that changes keeps its place and one that replaces takes the other away`() {
        let id = UUID(), old = UUID()
        service.entries = [
            ChatPieces.activity(.command, .running, id: id, turn: turn, at: 1), ChatPieces.message("Antes", .assistant, id: old, turn: turn, at: 2),
        ]
        var replica = ChatReplica(service.snapshot)
        _ = replica.apply(service.update(.entry(ChatPieces.activity(.command, id: id, turn: turn, at: 1, changedAt: 9), replacing: nil)))
        #expect(replica.main.entries.map(\.itemID) == [id, old])
        #expect(replica.main.entry(id)?.changedAt == 9)
        _ = replica.apply(service.update(.entry(ChatPieces.message("Depois", .assistant, turn: turn, at: 4), replacing: old)))
        #expect(texts(replica) == ["Depois"])
    }

    @Test func `older pages come before, with what changed meanwhile`() {
        let old = UUID(), middle = ChatPieces.message("Meio", turn: turn, at: 5)
        service.entries = [middle]
        service.hasMore = true
        var replica = ChatReplica(service.snapshot)
        _ = replica.apply(service.update(.entry(ChatPieces.activity(.command, id: old, turn: turn, at: 2, changedAt: 20), replacing: nil)))
        #expect(replica.main.entries.count == 1)
        let page = ChatDTO.Page(
            entries: [ChatPieces.message("Início", turn: turn, at: 1), ChatPieces.activity(.command, .running, id: old, turn: turn, at: 2)],
            turns: [], hasMore: false, revision: 10
        )
        let outcome8 = replica.prepend(page, before: 9, of: nil)
        #expect(!outcome8)
        let outcome9 = replica.prepend(page, before: 5, of: nil)
        #expect(outcome9)
        #expect(replica.main.entries.map(\.sequence) == [1, 2, 5])
        #expect(replica.main.entry(old)?.changedAt == 20)
        let outcome10 = replica.prepend(page, before: 1, of: nil)
        #expect(!outcome10)
    }

    @Test func `another state keeps what is before it only when nothing was lost`() {
        service.entries = [ChatPieces.message("Um", turn: turn, at: 1), ChatPieces.message("Dois", turn: turn, at: 2)]
        let old = ChatReplica(service.snapshot)
        service.entries.removeFirst()
        service.hasMore = true
        var whole = ChatReplica(service.snapshot), partial = whole
        whole.keep(from: old, isWhole: true)
        partial.keep(from: old, isWhole: false)
        #expect(texts(whole) == ["Um", "Dois"] && !whole.main.hasMore)
        #expect(texts(partial) == ["Dois"] && partial.main.hasMore)
    }

    @Test func `a question that is over stays to be read`() {
        let question = ChatPieces.question(turn: turn, command: "npm test", answer: "allow")
        service.questions = [question]
        var replica = ChatReplica(service.snapshot)
        _ = replica.apply(service.update(.questionSettled(question.id, .confirmed)))
        #expect(replica.questions.isEmpty && replica.settled.map(\.outcome) == [.confirmed])
        service.questions = []
        var next = ChatReplica(service.snapshot)
        next.keep(from: replica, isWhole: false)
        #expect(next.settled.count == 1)
    }
}
