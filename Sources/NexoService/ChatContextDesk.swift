import Foundation
import NexoChat
import NexoProtocol

/// A message that waits for a compaction, as the disk has it. It has no attachments: none may be sent yet.
struct ChatWaitingMessage: Codable, Equatable, Sendable {
    /// Another one each time that something waits.
    let revision: UUID
    let id: UUID
    let text: String
    let mentions: [ChatDraft.Mention]
    let date: Date

    init(_ message: ChatDraft, revision: UUID = UUID()) {
        self.revision = revision
        id = message.id
        text = message.text
        mentions = message.mentions
        date = message.updatedAt
    }

    func draft(of chat: UUID) -> ChatDraft { ChatDraft(id: id, chatID: chat, text: text, mentions: mentions, updatedAt: date) }

    /// From the disk, where somebody may have changed it. A bad mention takes only the mentions away: the text is what the person
    /// would miss.
    func recovered(of chat: UUID) -> ChatDraft {
        var draft = draft(of: chat)
        if !draft.isValid { draft.mentions = [] }
        return draft
    }
}

/// What a chat knows of the window of its model: the last measure, the compaction that goes on or was the last one, and the message
/// that waits for it. It decides, and does nothing by itself: the chat writes it, tells it and talks to the CLI.
struct ChatContextDesk: Equatable, Sendable {
    /// What the person asked for. Without an `outcome` after the service comes back, nobody saw how it ended.
    struct Request: Codable, Equatable, Sendable {
        let id: UUID
        /// Written before the first byte goes out. It says that the CLI may have it, and never that it does.
        var isAttempted = false
        var outcome: ChatCompaction.State?
        var failure: ChatTurn.FailureReason?
        /// When it started, and then when it ended.
        var at: Date
    }

    /// The part that is in the file of the session.
    struct Saved: Codable, Equatable, Sendable {
        var request: Request?
        /// The ones before. A request that is repeated late compacts nothing.
        var past: [UUID] = []
        var waiting: ChatWaitingMessage?
        /// `nil` as the CLI is configured, and false to keep everything.
        var autoCompact: Bool?
    }

    private struct Measure: Equatable {
        let usage: ChatContextUsage
        let at: Date
    }

    private struct Seen: Equatable {
        let compaction: ChatCompaction
        let at: Date
    }

    private static let kept = 32

    private(set) var saved: Saved
    private var measure: Measure?
    private var last: Seen?
    /// The message that waited is on its way. One that could not come back to the draft also waits, and nothing goes on with it.
    private var isSending = false

    /// From the disk, where nothing goes on anymore. What had no end gets one here, and it is never asked for again.
    init(_ saved: Saved?, marks: [ChatConversation.CompactionMark], at now: Date) {
        self.saved = saved ?? Saved()
        if let mark = marks.last { last = Seen(compaction: mark.compaction, at: mark.at) }
        guard var request = self.saved.request else { return }
        if request.outcome == nil {
            request.outcome = marks.contains { $0.id == request.id } ? .completed : request.isAttempted ? .unknown : .failed
            if request.outcome == .failed { request.failure = .processExited }
            request.at = now
            self.saved.request = request
        }
        guard last?.compaction.id != request.id, request.at >= last?.at ?? .distantPast, let outcome = request.outcome else { return }
        last = Seen(compaction: ChatCompaction(
            id: request.id, origin: .manual, state: outcome, failureReason: outcome == .failed ? request.failure : nil
        ), at: request.at)
    }

    /// The one that the person asked for and did not end.
    var running: UUID? { saved.request.flatMap { $0.outcome == nil ? $0.id : nil } }
    var waiting: ChatWaitingMessage? { saved.waiting }
    /// Something goes on in the chat, or is about to.
    var isActive: Bool { running != nil || isSending }
    /// Of the work that is going on.
    var activeID: UUID? { isActive ? saved.request?.id ?? waiting?.id : nil }
    var autoCompact: Bool { saved.autoCompact ?? true }

    func knows(_ operation: UUID) -> Bool { saved.request?.id == operation || saved.past.contains(operation) }

    // MARK: Changing

    mutating func start(_ operation: UUID, at now: Date) {
        if let old = saved.request { saved.past = Array((saved.past + [old.id]).suffix(Self.kept)) }
        saved.request = Request(id: operation, at: now)
        last = Seen(compaction: ChatCompaction(id: operation, origin: .manual), at: now)
    }

    /// Before the first byte.
    mutating func attempt() { saved.request?.isAttempted = true }

    /// What the CLI said of one, also of one that nobody asked for.
    mutating func update(_ compaction: ChatCompaction, at now: Date) {
        last = Seen(compaction: compaction, at: now)
        // What was measured before it is not how it is now. One that failed changed nothing.
        if compaction.state == .completed || compaction.state == .unknown { measure = nil }
        guard running == compaction.id, compaction.state != .running else { return }
        saved.request?.outcome = compaction.state
        saved.request?.failure = compaction.failureReason
        saved.request?.at = now
        isSending = compaction.state == .completed && waiting != nil
    }

    mutating func read(_ usage: ChatContextUsage, at now: Date) { measure = Measure(usage: usage, at: now) }
    mutating func forgetUsage() { measure = nil }

    /// False when one waits already, or when there is nothing to wait for.
    mutating func hold(_ message: ChatDraft) -> Bool {
        guard running != nil, waiting == nil else { return false }
        saved.waiting = ChatWaitingMessage(message)
        return true
    }

    mutating func takeWaiting() {
        saved.waiting = nil
        isSending = false
    }

    /// It did not go, and there is no room for it in the draft.
    mutating func stopSending() { isSending = false }

    mutating func choose(autoCompact isOn: Bool) { saved.autoCompact = isOn ? nil : false }

    // MARK: The window

    /// The measure is only of the session that the chat has now.
    func dto(session: String?, choosesAutoCompact: Bool, chat: UUID) -> ChatDTO.Context {
        ChatDTO.Context(
            usage: measure.flatMap { measure in
                guard let session, measure.usage.sessionID == session else { return nil }
                return .init(used: measure.usage.used, total: measure.usage.total, threshold: measure.usage.threshold, readAt: measure.at)
            },
            compaction: last.map { $0.compaction.dto(at: $0.at) }, waiting: waiting?.dto(of: chat),
            autoCompact: choosesAutoCompact ? autoCompact : nil
        )
    }
}

extension ChatWaitingMessage {
    func dto(of chat: UUID) -> ChatDTO.Waiting { ChatDTO.Waiting(revision: revision, message: draft(of: chat).dto) }
}

extension ChatCompaction {
    func dto(at date: Date) -> ChatDTO.Compaction {
        ChatDTO.Compaction(
            id: id, turnID: turnID, origin: .init(rawValue: origin.rawValue) ?? .unknown, state: .init(rawValue: state.rawValue) ?? .unknown,
            before: before, after: after, failure: failureReason.map { .init(rawValue: $0.rawValue) ?? .other }, at: date
        )
    }
}

extension ChatConversation.CompactionMark {
    var dto: ChatDTO.Entry { ChatDTO.Entry(sequence: sequence, changedAt: sequence, item: .compaction(compaction.dto(at: at))) }
}

extension ChatDraft {
    /// To write again what is already a message, in a draft of its own. The attachments stay with the message.
    init(again message: ChatMessage, chat: UUID, at now: Date) {
        self.init(chatID: chat, text: message.text, mentions: message.mentions.map { mention in
            let target: Mention.Target = switch mention.target {
            case .chat(let chat): .chat(.init(
                targetChatID: chat.targetChatID, targetWorkspaceID: chat.targetWorkspaceID, snapshotTitle: chat.snapshotTitle
            ))
            case .path(let path): .path(path)
            }
            return Mention(target: target, utf16Offset: mention.utf16Offset)
        }, updatedAt: now)
    }

    /// Whether it is the same request again, as for a message that is in the chat.
    func isSame(as waiting: ChatWaitingMessage) -> Bool {
        attachments.isEmpty && text.utf8.elementsEqual(waiting.text.utf8) && mentions == waiting.mentions
    }
}
