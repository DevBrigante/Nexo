import Foundation
import NexoProtocol

/// The chats that the service has, as far as this window knows. It asks for nothing.
struct ChatLibrary: Equatable, Sendable {
    private var chats: [UUID: ChatDTO.Summary] = [:]
    /// The homes whose list was read to its end.
    private(set) var read: Set<UUID?> = []
    /// What could not be read, of each home. Its files stay where they are.
    private var lost: [UUID?: Int] = [:]

    subscript(_ id: UUID) -> ChatDTO.Summary? { chats[id] }

    var unreadable: Int { lost.values.reduce(0, +) }

    /// The whole list of one home. Something that came meanwhile, and is newer, stays. `since` is what was there when it was asked.
    mutating func take(_ new: [ChatDTO.Summary], of project: UUID?, since old: ChatLibrary, lost: Int) {
        let known = Dictionary(new.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (id, chat) in chats where chat.chat.project == project && known[id] == nil && old.chats[id] == chat { chats[id] = nil }
        for (id, chat) in known where old.chats[id] == chats[id] { chats[id] = chat }
        self.lost[project] = lost
        read.insert(project)
    }

    mutating func know(_ chat: ChatDTO.Summary) { chats[chat.id] = chat }
    mutating func remove(_ id: UUID) { chats[id] = nil }

    /// Only of projects that are still in the list.
    mutating func keep(_ homes: [UUID?]) {
        let homes = Set(homes)
        chats = chats.filter { homes.contains($0.value.chat.project) }
        read.formIntersection(homes)
        lost = lost.filter { homes.contains($0.key) }
    }

    /// The most recent first. One where nothing was said yet is in no list.
    func list(of project: UUID?, isArchived: Bool = false) -> [ChatDTO.Summary] {
        chats.values.filter { $0.chat.project == project && $0.isArchived == isArchived && !$0.isUntold }.sorted(by: Self.isBefore)
    }

    /// One that was opened and left as it was.
    func untold(in project: UUID?) -> ChatDTO.Summary? {
        chats.values.filter { $0.chat.project == project && $0.isUntold && !$0.isArchived }.min(by: Self.isBefore)
    }

    /// Who the person talked to last, in this project or else in any of them.
    func usualProvider(in project: UUID?) -> ChatDTO.Provider {
        func last(_ all: some Sequence<ChatDTO.Summary>) -> ChatDTO.Provider? { all.filter { !$0.isUntold }.min(by: Self.isBefore)?.provider }
        return last(chats.values.filter { $0.chat.project == project }) ?? last(chats.values) ?? .claudeCode
    }

    var hasActive: Bool { chats.values.contains(where: \.isActive) }

    private static func isBefore(_ one: ChatDTO.Summary, _ other: ChatDTO.Summary) -> Bool {
        one.updatedAt == other.updatedAt ? one.id.uuidString < other.id.uuidString : one.updatedAt > other.updatedAt
    }
}

extension ChatDTO.Summary {
    /// The first message gives it a name.
    var isUntold: Bool { title.isEmpty && !isActive }
}
