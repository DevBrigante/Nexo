import Foundation
import NexoProtocol
@testable import NexoUI
import Testing

/// Stands for the service, with one chat. Each request is written down, and may be held until the test answers it.
@MainActor
final class ChatServiceStub {
    let chat = ChatDTO.Reference(id: UUID(), project: UUID())
    let account = UUID()
    let epoch = UUID()
    var revision: UInt64 = 10
    var entries: [ChatDTO.Entry] = []
    var turns: [ChatDTO.Turn] = []
    var draft = ChatDTO.DraftState(revision: UUID(), draft: nil)
    var selection: ChatDTO.SelectionState
    var questions: [ChatDTO.Question] = []
    var capabilities = ChatDTO.Capabilities(permissions: [.ask, .acceptEdits])
    var context = ChatDTO.Context()
    var hasMore = false
    var isActive = false
    var title = "Filtros salvos"
    private(set) var requests: [ChatRequest] = []
    /// Instead of the usual answer. `nil` is an answer that never came.
    var answers: [(matches: (ChatRequest) -> Bool, reply: ChatReply?)] = []
    private var held: [(matches: (ChatRequest) -> Bool, gate: CheckedContinuation<Void, Never>?)] = []

    struct Lost: Error {}

    init() {
        selection = ChatDTO.SelectionState(
            revision: UUID(), desired: .init(accountID: account), confirmedPermission: .ask, status: .confirmed
        )
    }

    var summary: ChatDTO.Summary {
        ChatDTO.Summary(
            chat: chat, provider: .claudeCode, title: title, isTitleManual: false, createdAt: .init(timeIntervalSince1970: 0),
            updatedAt: .init(timeIntervalSince1970: 1), isActive: isActive
        )
    }

    var snapshot: ChatDTO.Snapshot {
        ChatDTO.Snapshot(
            epoch: epoch, revision: revision, summary: summary,
            page: .init(entries: entries, turns: turns, hasMore: hasMore, revision: revision), turn: turns.last, live: [],
            questions: questions, draft: draft, selection: selection, capabilities: capabilities, connection: .closed, continuity: .new,
            isStorageFailing: false, recovery: nil, context: context
        )
    }

    /// The next one like this waits for `release`.
    func hold(_ matches: @escaping (ChatRequest) -> Bool) { held.append((matches, nil)) }

    func release() {
        let waiting = held
        held = []
        waiting.forEach { $0.gate?.resume() }
    }

    func ask(_ request: ChatRequest) async throws -> ChatReply {
        requests.append(request)
        if let place = held.firstIndex(where: { $0.gate == nil && $0.matches(request) }) {
            await withCheckedContinuation { held[place].gate = $0 }
        }
        if let place = answers.firstIndex(where: { $0.matches(request) }) {
            guard let reply = answers.remove(at: place).reply else { throw Lost() }
            return reply
        }
        switch request {
        case .attach: return .snapshot(snapshot)
        case .saveDraft(_, let new, let expecting):
            guard expecting == draft.revision else { return .refused(.outdated) }
            draft = .init(revision: UUID(), draft: new)
            return .draftSaved(revision: draft.revision)
        case .send(_, let message):
            return .sent(.init(messageID: message.id, turnID: UUID(), isRepeated: false))
        case .accounts:
            return .accounts(.init(
                revision: .init(source: "file", stamp: nil),
                accounts: [.init(id: account, provider: .claudeCode, name: "Trabalho", isEnabled: true)], favorites: [], defaultPermission: .ask
            ))
        case .catalog: return .catalog(.init(models: nil, defaultModel: nil, permissions: [.ask, .acceptEdits]))
        case .select(_, let wanted, _, let expecting, _):
            guard expecting == selection.revision else { return .refused(.outdated) }
            selection = .init(revision: UUID(), desired: wanted, confirmedPermission: selection.confirmedPermission, status: .pending)
            return .selection(selection)
        case .accountUsage: return .refused(.unsupported)
        case .permissionReply: return .answered(nil)
        default: return .done
        }
    }

    func update(_ change: ChatDTO.Update.Change) -> ChatDTO.Update {
        revision += 1
        return ChatDTO.Update(chat: chat.id, epoch: epoch, revision: revision, change: change)
    }

    var sent: [ChatDTO.Draft] { requests.compactMap { if case .send(_, let message) = $0 { message } else { nil } } }
    var attaches: Int { requests.count { if case .attach = $0 { true } else { false } } }
    var saves: [ChatDTO.Draft?] { requests.compactMap { if case .saveDraft(_, let draft, _) = $0 { .some(draft) } else { nil } } }
}

/// What a conversation has, for the tests to write less.
enum ChatPieces {
    static func message(
        _ text: String, _ role: ChatDTO.Message.Role = .user, id: UUID = UUID(), turn: UUID, parent: UUID? = nil, at sequence: UInt64
    ) -> ChatDTO.Entry {
        .init(sequence: sequence, changedAt: sequence, item: .message(.init(id: id, turnID: turn, parentID: parent, role: role, text: text)))
    }

    static func activity(
        _ kind: ChatDTO.Activity.Kind, _ state: ChatDTO.Activity.State = .completed, _ label: String? = nil, id: UUID = UUID(), turn: UUID,
        at sequence: UInt64, changedAt: UInt64? = nil
    ) -> ChatDTO.Entry {
        .init(sequence: sequence, changedAt: changedAt ?? sequence, item: .activity(.init(
            id: id, turnID: turn, parentID: nil, kind: kind, state: state, label: label
        )))
    }

    static func turn(
        _ id: UUID, _ state: ChatDTO.Turn.State, _ failure: ChatDTO.Turn.Failure? = nil, message: UUID = UUID(), at second: Double = 100,
        isStopping: Bool = false
    ) -> ChatDTO.Turn {
        .init(id: id, messageID: message, state: state, failure: failure, startedAt: .init(timeIntervalSince1970: second), isStopping: isStopping)
    }

    static func question(
        _ kind: ChatDTO.Question.Kind = .command, id: UUID = UUID(), turn: UUID, tool: String? = nil, command: String? = nil,
        change: String? = nil, folder: String? = nil, input: String? = nil, isIncomplete: Bool = false,
        options: [ChatDTO.Question.Option] = [.init(id: "deny", label: nil, kind: .rejectOnce), .init(id: "allow", label: nil, kind: .allowOnce)],
        answer: String? = nil
    ) -> ChatDTO.Question {
        .init(
            id: id, turnID: turn, activityID: nil, subagentID: nil, kind: kind, toolName: tool, command: command, changeSummary: change,
            workingDirectory: folder, input: input, isIncomplete: isIncomplete, options: options, answer: answer
        )
    }
}
