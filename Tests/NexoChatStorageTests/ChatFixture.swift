import Foundation
import NexoChat
import NexoChatStorage
import NexoTestSupport

let sampleWorkspace = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!

func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

struct ChatFixture {
    let service = TestFolder.new("chats").appending(path: "service")
    var store: ChatStore { ChatStore(service: service) }

    func cleanUp() { try? FileManager.default.removeItem(at: service.deletingLastPathComponent()) }

    func folder(_ chat: UUID, in workspace: UUID = sampleWorkspace) -> URL {
        service.appending(path: "chats/\(workspace.uuidString.lowercased())/\(chat.uuidString.lowercased())")
    }

    func chatFile(_ chat: UUID) -> URL { folder(chat).appending(path: "chat.json") }
    func turnFile(_ turn: UUID, of chat: UUID) -> URL {
        folder(chat).appending(path: "turns/\(turn.uuidString.lowercased()).json")
    }

    func newChat(title: String = "Blue sample", in workspace: UUID = sampleWorkspace) throws -> ChatConversation {
        var chat = ChatConversation(record: ChatRecord(
            workspaceID: workspace, worktreePath: "/workspace/example", provider: .codex, title: title, createdAt: at(0)
        ))
        try store.save(&chat)
        return chat
    }

    /// One turn that ended, saved.
    @discardableResult
    func exchange(_ question: String, _ answer: String, in chat: inout ChatConversation, at date: Date = at(2)) throws -> UUID {
        var turn = try chat.send(ChatDraft(chatID: chat.id, text: question, updatedAt: date), at: date) { _ in nil }
        try turn.transition(to: .accepted)
        try chat.apply(.turnChanged(turn), at: date)
        try chat.apply(.messageCompleted(ChatMessage(turnID: turn.id, role: .assistant, text: answer)), at: date)
        try turn.transition(to: .completed)
        try chat.apply(.turnChanged(turn), at: date)
        try store.save(&chat)
        return turn.id
    }

    func load(_ chat: UUID, in workspace: UUID = sampleWorkspace) -> (chat: ChatConversation, recovery: ChatRecovery)? {
        guard case .loaded(let chat, let recovery) = store.read(chat, in: workspace) else { return nil }
        return (chat, recovery)
    }

    /// Everything on the disk, by path from the folder of the service.
    func files() -> [String: Data] {
        let names = FileManager.default.enumerator(atPath: service.path)?.compactMap { $0 as? String } ?? []
        return names.reduce(into: [:]) { files, name in
            if mode(service.appending(path: name)).kind == S_IFREG {
                files[name] = FileManager.default.contents(atPath: service.appending(path: name).path)
            }
        }
    }

    func modes() -> [(kind: mode_t, permissions: mode_t)] {
        (FileManager.default.enumerator(atPath: service.path)?.compactMap { $0 as? String } ?? []).map { mode(service.appending(path: $0)) }
    }
}

func mode(_ url: URL) -> (kind: mode_t, permissions: mode_t) {
    var info = stat()
    return lstat(url.path, &info) == 0 ? (info.st_mode & S_IFMT, info.st_mode & 0o7777) : (0, 0)
}

/// Changes the JSON inside a saved file, as somebody with an editor would.
func edit(_ url: URL, _ change: (inout [String: Any]) -> Void) throws {
    var file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
    var content = file["content"] as? [String: Any] ?? [:]
    change(&content)
    file["content"] = content
    try JSONSerialization.data(withJSONObject: file).write(to: url)
}
