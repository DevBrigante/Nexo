import Foundation
@testable import NexoHandoff
import Testing

/// Whose the words are, in a conversation that got a question through a wire.
@Suite struct WireAuthorTests {
    private let id = "abcdefab-2222-3333-4444-555555555555"
    private var message: String {
        "Pergunta do Claude Code pelo Nexo (filtros, main):\nQual filtro?\n\n[Fim da pergunta \(id). Quem escreveu foi o Claude Code. Responda.]"
    }
    private var reminder: String {
        "Pergunta do Codex pelo Nexo (filtros, main).\n\nO plugin entrega aqui.\n\nPergunta \(id):\nQual filtro?\nFim da pergunta \(id).\n\nResponda.\n"
    }

    private func codex(_ text: String, clientId: String?) throws -> ConversationEntry {
        var item: [String: Any] = ["type": "userMessage", "id": "u1", "clientId": NSNull(), "content": [["type": "text", "text": text]]]
        if let clientId { item["clientId"] = clientId }
        let turn: [String: Any] = ["id": "t1", "status": "completed", "itemsView": "full", "items": [item]]
        let page = try JSONSerialization.data(withJSONObject: ["data": [turn], "nextCursor": NSNull()] as [String: Any])
        return try #require(try ConversationReader.codex(fetchPage: { _ in page }).entries.first)
    }

    private func claude(_ records: [[String: Any]]) throws -> Conversation {
        let fixture = try TempFixture()
        defer { fixture.cleanUp() }
        var parent: String?
        let lines = try records.enumerated().map { index, one in
            var line = one
            line["uuid"] = "u\(index)"
            line["parentUuid"] = parent.map { $0 as Any } ?? NSNull()
            line["isSidechain"] = false
            parent = "u\(index)"
            return String(decoding: try JSONSerialization.data(withJSONObject: line), as: UTF8.self)
        }
        return try ConversationReader.claude(try fixture.writeJSONLines("wire.jsonl", lines: lines))
    }

    private func user(_ text: String, _ others: [String: Any] = [:]) -> [String: Any] {
        ["type": "user", "message": ["content": text]].merging(others) { $1 }
    }

    private func header(_ entry: ConversationEntry) -> String {
        PreparedHandoff.entryHeader(for: .init(agentName: "Codex", kind: entry.kind, text: entry.text), isContinuation: false)
    }

    @Test func `Codex gives the question to the agent that sent it, without what the service wrote around it`() throws {
        let entry = try codex(message, clientId: id)
        #expect(entry == .init(kind: .speech(.otherAgent("Claude Code")), text: "Qual filtro?"))
        let header = header(entry)
        #expect(header.contains("Claude Code") && !header.contains("pessoa"))
    }

    /// The screen of Codex gives an id of its own to each message of the person.
    @Test func `what a person pastes in Codex stays theirs`() throws {
        #expect(try codex(message, clientId: UUID().uuidString.lowercased()) == .init(kind: .speech(.person), text: message))
        // Not whole, and then there is no doubt.
        #expect(try codex("Veja: \(message)", clientId: nil).kind == .speech(.person))
        #expect(try codex("Qual filtro?", clientId: nil).kind == .speech(.person))
        // The id of another question does not make it one.
        #expect(try codex("Qual filtro?", clientId: id).kind == .speech(.person))
    }

    @Test func `without an id nobody says whose it is`() throws {
        let entry = try codex(message, clientId: nil)
        #expect(entry == .init(kind: .speech(.unclear), text: message))
        #expect(header(entry).contains("Texto recebido pelo Nexo ou colado"))
    }

    @Test func `Claude Code gives what its hook said to the agent that asked`() throws {
        let shown = "<system-reminder>\nStop hook feedback: \(reminder)</system-reminder>"
        let conversation = try claude([
            user(shown, ["origin": ["kind": "task-notification"]]),
            user(shown, ["promptSource": "system"]),
            user(shown, ["isMeta": true]),
            ["type": "attachment", "attachment": ["type": "queued_command", "commandMode": "task-notification", "prompt": shown] as [String: Any]],
            // Another hook, and a summary with the words of everyone.
            user("Stop hook feedback: 3 erros", ["origin": ["kind": "task-notification"]]),
            user(shown, ["isCompactSummary": true]),
        ])
        #expect(conversation.entries == Array(repeating: .init(kind: .speech(.otherAgent("Codex")), text: "Qual filtro?"), count: 4))
        #expect(conversation.omittedUncertainCount == 0)
    }

    @Test func `what a person pastes in Claude Code stays theirs, and without an origin nobody says`() throws {
        let conversation = try claude([user(reminder, ["origin": ["kind": "human"], "promptSource": "typed"]), user(reminder), user("Qual?")])
        #expect(conversation.entries.map(\.kind) == [.speech(.person), .speech(.unclear)])
        #expect(conversation.entries.allSatisfy { $0.text.contains("Qual filtro?") && $0.text.contains("Pergunta do Codex") })
        #expect(conversation.omittedUncertainCount == 1)
    }
}
