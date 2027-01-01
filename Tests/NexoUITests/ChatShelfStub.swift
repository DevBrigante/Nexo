import Foundation
import NexoProtocol
@testable import NexoUI

/// Stands for the service, with any number of chats that say nothing.
@MainActor
final class ChatShelfStub {
    let account = UUID()
    var chats: [ChatDTO.Summary] = []
    var drafts: [UUID: ChatDTO.DraftState] = [:]
    var entries: [UUID: [ChatDTO.Entry]] = [:]
    /// Instead of the usual answer.
    var answers: [(matches: (ChatRequest) -> Bool, reply: ChatReply)] = []
    private(set) var requests: [ChatRequest] = []
    private var gates: [(matches: (ChatRequest) -> Bool, gate: CheckedContinuation<Void, Never>?)] = []
    private var clock: Double = 1000

    @discardableResult
    func add(
        _ title: String, in project: UUID?, _ provider: ChatDTO.Provider = .claudeCode, isActive: Bool = false, isArchived: Bool = false,
        id: UUID = UUID()
    ) -> ChatDTO.Summary {
        clock += 1
        let date = Date(timeIntervalSince1970: clock)
        let chat = ChatDTO.Summary(
            chat: .init(id: id, project: project), provider: provider, title: title, isTitleManual: false, createdAt: date, updatedAt: date,
            isActive: isActive, isArchived: isArchived
        )
        chats.append(chat)
        return chat
    }

    /// The next one like this waits for `release`.
    func hold(_ matches: @escaping (ChatRequest) -> Bool) { gates.append((matches, nil)) }

    func release() {
        let waiting = gates
        gates = []
        waiting.forEach { $0.gate?.resume() }
    }

    func count(_ matches: (ChatRequest) -> Bool) -> Int { requests.count(where: matches) }
    var opened: [ChatDTO.Provider] { requests.compactMap { if case .open(_, _, let provider) = $0 { provider } else { nil } } }
    var deleted: [UUID] { requests.compactMap { if case .delete(let chat, _) = $0 { chat.id } else { nil } } }

    private func snapshot(_ chat: ChatDTO.Summary) -> ChatDTO.Snapshot {
        ChatDTO.Snapshot(
            epoch: UUID(), revision: 1, summary: chat, page: .init(entries: entries[chat.id] ?? [], turns: [], hasMore: false, revision: 1),
            turn: nil, live: [], questions: [], draft: drafts[chat.id] ?? .init(revision: UUID(), draft: nil),
            selection: .init(revision: UUID(), desired: .init(accountID: account), confirmedPermission: .ask, status: .confirmed),
            capabilities: .init(permissions: [.ask]), connection: .closed, continuity: .new, isStorageFailing: false, recovery: nil, context: .init()
        )
    }

    func ask(_ request: ChatRequest) async throws -> ChatReply {
        requests.append(request)
        if let place = gates.firstIndex(where: { $0.gate == nil && $0.matches(request) }) {
            await withCheckedContinuation { gates[place].gate = $0 }
        }
        if let place = answers.firstIndex(where: { $0.matches(request) }) { return answers.remove(at: place).reply }
        func known(_ chat: ChatDTO.Reference) -> Int? { chats.firstIndex { $0.chat == chat } }
        switch request {
        case .list(let project, _): return .list(.init(chats: chats.filter { $0.chat.project == project }))
        case .open(let id, let place, let provider):
            let project: UUID? = if case .project(let project, _) = place { project } else { nil }
            return .chat(add("", in: project, provider, id: id))
        case .attach(let chat): return known(chat).map { .snapshot(snapshot(chats[$0])) } ?? .refused(.unknownChat)
        case .saveDraft(let chat, let draft, _):
            let state = ChatDTO.DraftState(revision: UUID(), draft: draft)
            drafts[chat.id] = state
            return .draftSaved(revision: state.revision)
        case .rename(let chat, let title):
            guard let place = known(chat) else { return .refused(.unknownChat) }
            chats[place].title = title
            return .done
        case .archive(let chat, let isArchived, _):
            guard let place = known(chat) else { return .refused(.unknownChat) }
            chats[place].isArchived = isArchived
            return .done
        case .delete(let chat, _):
            chats.removeAll { $0.chat == chat }
            return .deleted(.init(isComplete: true, session: .none))
        case .accounts:
            return .accounts(.init(
                revision: .init(source: "file", stamp: nil),
                accounts: [.init(id: account, provider: .claudeCode, name: "Trabalho", isEnabled: true)], favorites: [], defaultPermission: .ask
            ))
        case .catalog: return .catalog(.init(models: nil, defaultModel: nil, permissions: [.ask]))
        case .accountUsage: return .refused(.unsupported)
        default: return .done
        }
    }
}
