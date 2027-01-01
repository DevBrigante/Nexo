import Foundation

/// How far a conversation goes on the disk at some moment. Its sequence is what a mention made then can read up to. Only
/// `ChatConversation.point` makes one: a number that was not saved is used again after a crash, for something the person never
/// mentioned.
public struct ChatPoint: Equatable, Sendable {
    public let chatID: UUID
    public let workspaceID: UUID
    public let title: String
    public let sequence: UInt64
}

/// What is kept of a chat. The output of commands, the questions of permission and the text still arriving have no place here,
/// so none of them can reach the disk or a mention.
public struct ChatConversation: Equatable, Identifiable, Sendable {
    public struct Entry: Equatable, Sendable {
        public enum Item: Equatable, Sendable {
            case message(ChatMessage)
            case activity(ChatActivity)
            case subagent(ChatSubagent)
        }

        /// Its place in the conversation, which never changes and is never used again.
        public let sequence: UInt64
        /// The sequence of its last change.
        public fileprivate(set) var changedAt: UInt64
        public fileprivate(set) var item: Item
    }

    public struct Turn: Equatable, Identifiable, Sendable {
        public fileprivate(set) var turn: ChatTurn
        public let startedAt: Date
        public fileprivate(set) var entries: [Entry]
        public var id: UUID { turn.id }
    }

    /// Where the CLI compacted what it knows. It is apart from the turns, which stay as they were said.
    public struct CompactionMark: Codable, Equatable, Identifiable, Sendable {
        public let sequence: UInt64
        public let at: Date
        public let compaction: ChatCompaction
        public var id: UUID { compaction.id }
    }

    public private(set) var record: ChatRecord
    public private(set) var turns: [Turn]
    /// Only the ones that the CLI confirmed, the oldest first.
    public private(set) var compactions: [CompactionMark]
    /// Only grows, also when what had the last one is lost.
    public private(set) var lastSequence: UInt64

    /// What this conversation knows of the disk. Every write has a mark of its own, and only who has the last one may write.
    package enum Origin: Equatable, Sendable {
        case new
        case saved(UUID)
        /// The file was damaged or gone, and this is from the copy of before, which has this mark.
        case recovered(UUID)
    }

    package var origin = Origin.new
    /// How far the disk goes.
    package var savedSequence: UInt64 = 0
    /// Some turn is gone, or may be. It never becomes false again, because what that turn had was never seen.
    package let mayLackTurns: Bool
    /// The turns with something the disk does not have.
    package var unsavedTurns: Set<UUID> = []
    private var childMessageSequences: [UUID: UInt64] = [:]

    public var id: UUID { record.id }

    public init(record: ChatRecord) {
        self.record = record
        turns = []
        compactions = []
        lastSequence = 0
        mayLackTurns = false
    }

    /// From the disk. The turns come in the order they started.
    package init(record: ChatRecord, turns: [Turn], lastSequence: UInt64, origin: Origin, mayLackTurns: Bool = false,
                 compactions: [CompactionMark] = []) {
        self.record = record
        self.turns = turns.sorted { ($0.entries.first?.sequence ?? 0, $0.startedAt) < ($1.entries.first?.sequence ?? 0, $1.startedAt) }
        self.compactions = compactions
        self.lastSequence = max(lastSequence, turns.flatMap(\.entries).map(\.changedAt).max() ?? 0, compactions.last?.sequence ?? 0)
        self.origin = origin
        self.mayLackTurns = mayLackTurns
        savedSequence = self.lastSequence
    }

    // MARK: Reading

    /// For whoever mentions this chat now: what is on the disk, and not yet what came after the last save. `nil` for a chat that
    /// was never saved.
    public var point: ChatPoint? {
        guard origin != .new else { return nil }
        return ChatPoint(chatID: id, workspaceID: record.workspaceID, title: record.title, sequence: savedSequence)
    }

    public var activeTurn: ChatTurn? { turns.last { $0.turn.state.isActive }?.turn }

    /// The conversation as it was at that point: nothing that came later, not even the end of what was still running.
    public func entries(through sequence: UInt64 = .max) -> [Entry] {
        turns.flatMap(\.entries).filter {
            guard $0.sequence <= sequence else { return false }
            switch $0.item {
            case .message(let message): return message.parentActivityID == nil
            case .activity(let activity): return activity.parentID == nil
            case .subagent: return false
            }
        }.sorted { $0.sequence < $1.sequence }.map { entry in
            guard entry.changedAt > sequence, case .activity(let activity) = entry.item else { return entry }
            return Entry(sequence: entry.sequence, changedAt: entry.sequence, item: .activity(activity.with(.running)))
        }
    }

    public var subagentConversations: [ChatSubagentConversation] {
        let all = turns.flatMap(\.entries)
        let activity = Dictionary(grouping: all) { entry -> UUID? in
            switch entry.item {
            case .message(let message): message.parentActivityID
            case .activity(let item): item.parentID
            case .subagent(let child): child.parentID
            }
        }
        return all.compactMap { entry in
            guard case .subagent(let child) = entry.item else { return nil }
            let entries = (activity[child.id] ?? []).sorted { $0.sequence < $1.sequence }.map { entry in
                guard !child.state.isActive, case .activity(let item) = entry.item, item.isUnfinished else { return entry }
                return Entry(sequence: entry.sequence, changedAt: entry.changedAt, item: .activity(item.with(.unknown)))
            }
            return ChatSubagentConversation(
                subagent: child, entries: entries, lastActivity: max(entry.changedAt, entries.map(\.changedAt).max() ?? 0)
            )
        }
    }

    public var attachments: [ChatAttachment] { messages.flatMap(\.attachments) }

    public func hasMessage(_ id: UUID) -> Bool { messages.contains { $0.id == id } }

    private var messages: some Sequence<ChatMessage> { turns.lazy.flatMap(\.messages) }

    /// What the store takes, and gives back.
    package static func areValid(_ compactions: [CompactionMark], through lastSequence: UInt64) -> Bool {
        compactions.count <= ChatLimits.compactionsPerChat
            && compactions.allSatisfy { $0.compaction.isMark && $0.sequence > 0 && $0.sequence <= lastSequence }
            && zip(compactions, compactions.dropFirst()).allSatisfy { $0.sequence < $1.sequence }
            && Set(compactions.map(\.id)).count == compactions.count
    }

    // MARK: Changing

    /// The identity of the chat stays the same, whatever `change` does.
    public mutating func update(_ change: (inout ChatRecord) -> Void) {
        var changed = record
        change(&changed)
        guard changed.id == id, changed.workspaceID == record.workspaceID, changed.provider == record.provider else { return }
        record = changed
    }

    /// Starts a turn with the message of the person. `point` finds each mentioned chat as it is now, and the mention goes that
    /// far. `kind` tells what the disk has now at each mentioned path of the worktree, and is `nil` when nothing is there, when the
    /// path itself or any folder on the way is a link, and for what Nexo does not offer, such as a secret. The answer has to
    /// come from the disk, inside the worktree of this chat, and never from the kind that the path says. Without one of them nothing
    /// is sent: the person has to know before.
    public mutating func send(
        _ draft: ChatDraft, turnID: UUID = UUID(), at date: Date, point: (ChatDraft.Mention.Chat) -> ChatPoint?,
        kind: (ChatPath) -> ChatPath.Kind? = { _ in nil }
    ) throws(ChatError) -> ChatTurn {
        guard draft.chatID == id, draft.isValid, !draft.text.isEmpty || !draft.attachments.isEmpty, !draft.text.utf8.contains(0),
              activeTurn == nil, !hasMessage(draft.id), !turns.contains(where: { $0.id == turnID }) else { throw .invalidAction }
        guard draft.text.utf8.count <= ChatLimits.messageBytes, turns.count < ChatLimits.turnsPerChat else { throw .limitExceeded }
        var mentions: [ChatMention] = []
        for mention in draft.mentions {
            let target: ChatMention.Target
            switch mention.target {
            case .chat(let chat):
                guard chat.targetChatID != id, let point = point(chat), point.chatID == chat.targetChatID,
                      point.workspaceID == chat.targetWorkspaceID else { throw .invalidMention }
                target = .chat(ChatMention.Chat(
                    targetChatID: point.chatID, targetWorkspaceID: point.workspaceID, throughSequence: point.sequence,
                    snapshotTitle: point.title
                ))
            case .path(let path):
                guard kind(path) == path.kind else { throw .invalidMention }
                target = .path(path)
            }
            mentions.append(try ChatMention(id: mention.id, target: target, utf16Offset: mention.utf16Offset))
        }
        let message = ChatMessage(
            id: draft.id, turnID: turnID, role: .user, text: draft.text, attachments: draft.attachments, mentions: mentions
        )
        let turn = ChatTurn(id: turnID, chatID: id, userMessageID: message.id)
        let sequence = try advance()
        turns.append(Turn(turn: turn, startedAt: date, entries: [Entry(sequence: sequence, changedAt: sequence, item: .message(message))]))
        changed(turnID, at: date)
        return turn
    }

    /// Keeps what stays of an event. False when there is nothing new to save.
    @discardableResult
    public mutating func apply(_ event: ChatEvent, at date: Date) throws(ChatError) -> Bool {
        switch event {
        case .sessionOpened(let nativeID):
            guard record.nativeSessionID != nativeID else { return false }
            record.nativeSessionID = nativeID
            record.updatedAt = max(record.updatedAt, date)
            return true
        case .turnChanged(let turn):
            let index = try index(of: turn.id)
            guard turns[index].turn != turn else { return false }
            guard turn.chatID == id, turn.userMessageID == turns[index].turn.userMessageID else { throw .invalidAction }
            try turns[index].turn.transition(to: turn.state, reason: turn.failureReason)
            changed(turn.id, at: date)
            return true
        case .subagentUpdated(var child):
            let index = try index(of: child.turnID)
            guard child.isValid, child.provider == record.provider else { throw .invalidAction }
            let place = turns[index].entries.firstIndex {
                if case .subagent(let old) = $0.item { old.id == child.id } else { false }
            }
            if let place, case .subagent(let old) = turns[index].entries[place].item {
                guard old.parentID == child.parentID, old.nativeID == child.nativeID, old.origin == child.origin else { return false }
                let bindsFirstCodexRun = child.provider == .codex && old.nativeRunID == nil
                let startsAgain = child.state == .running && (old.state.isTerminal || old.state == .idle)
                let sameRun = (old.nativeRunID == child.nativeRunID || bindsFirstCodexRun) && !startsAgain
                if sameRun {
                    child.startedAt = child.startedAt ?? old.startedAt
                    child.endedAt = child.endedAt ?? old.endedAt
                }
                child.recordObservation(at: date)
                guard old != child else { return false }
                guard child.bytes - old.bytes <= turns[index].remainingBytes(forChild: true) else { throw .limitExceeded }
                turns[index].entries[place].changedAt = try advance()
                turns[index].entries[place].item = .subagent(child)
            } else {
                var parentKnown = child.parentID == nil
                for entry in turns[index].entries {
                    guard case .subagent(let old) = entry.item else { continue }
                    guard old.nativeID != child.nativeID else { return false }
                    if old.id == child.parentID { parentKnown = true }
                }
                guard parentKnown else { throw .invalidAction }
                child.recordObservation(at: date)
                guard child.bytes <= turns[index].remainingBytes(forChild: true) else { throw .limitExceeded }
                try append(.subagent(child), to: index)
            }
            changed(child.turnID, at: date)
            return true
        case .messageCompleted(let message):
            let index = try index(of: message.turnID)
            guard message.role == .assistant || (message.role == .delegator && message.parentActivityID != nil),
                  message.mentions.isEmpty, message.attachments.isEmpty else { throw .invalidAction }
            guard !hasMessage(message.id) else { return false }
            guard message.text.utf8.count <= turns[index].remainingBytes(forChild: message.parentActivityID != nil) else { throw .limitExceeded }
            try appendMessage(message, to: index)
            changed(message.turnID, at: date)
            return true
        case .subagentTail(let message, let previousID):
            let index = try index(of: message.turnID)
            guard let parent = message.parentActivityID, message.role != .user,
                  message.attachments.isEmpty, message.mentions.isEmpty, !message.text.isEmpty,
                  !hasMessage(message.id), message.text.utf8.count <= ChatLimits.subagentTailBytes,
                  turns[index].entries.contains(where: {
                      if case .subagent(let child) = $0.item { child.id == parent } else { false }
                  })
            else { throw .invalidAction }
            if let place = turns[index].entries.firstIndex(where: {
                if case .message(let old) = $0.item { old.id == previousID } else { false }
            }), case .message(let old) = turns[index].entries[place].item {
                guard old.parentActivityID == parent, old != message else { return false }
                guard message.text.utf8.count - old.text.utf8.count <= turns[index].remainingBytes(forChild: true)
                else { throw .limitExceeded }
                try appendMessage(message, to: index, replacing: place)
            } else {
                guard message.text.utf8.count <= turns[index].remainingBytes(forChild: true) else { throw .limitExceeded }
                try appendMessage(message, to: index)
            }
            changed(message.turnID, at: date)
            return true
        case .activityUpdated(let activity):
            return try update(activity, at: date)
        case .messageDelta(let turnID, let messageID, let parent, _):
            if parent != nil, childMessageSequences[messageID] == nil, childMessageSequences.count < ChatLimits.entriesPerTurn,
               turns.contains(where: { $0.id == turnID }) {
                childMessageSequences[messageID] = try advance()
            }
            return false
        case .compactionUpdated(let compaction):
            guard compaction.state == .completed, !compactions.contains(where: { $0.id == compaction.id }) else { return false }
            guard compaction.isMark else { throw .invalidAction }
            if let turn = compaction.turnID { _ = try index(of: turn) }
            if compactions.count >= ChatLimits.compactionsPerChat { compactions.removeFirst() }
            compactions.append(CompactionMark(sequence: try advance(), at: date, compaction: compaction))
            record.updatedAt = max(record.updatedAt, date)
            return true
        case .sessionRejected, .capabilitiesChanged, .selectionConfirmed, .selectionRejected,
             .unattributedSubagentActivity, .permissionRequested, .permissionResponseSent, .permissionResolved,
             .oversizedLineDiscarded, .interruptionRejected, .historyMatch, .contextUsageUpdated, .usageObserved,
             .skillsAnnounced:
            return false
        }
    }

    private mutating func update(_ activity: ChatActivity, at date: Date) throws(ChatError) -> Bool {
        let index = try index(of: activity.turnID)
        if let label = activity.label {
            guard label.utf8.count <= 256, Wire.withoutControls(label) == label else { throw .invalidAction }
            guard label.utf8.count <= turns[index].remainingBytes(forChild: activity.parentID != nil) else { throw .limitExceeded }
        }
        let known = turns[index].entries.lastIndex { if case .activity(let old) = $0.item { old.id == activity.id } else { false } }
        if let known, case .activity(let old) = turns[index].entries[known].item {
            guard old.isUnfinished, old.state != activity.state, old.kind == activity.kind, old.parentID == activity.parentID
            else { return false }
            turns[index].entries[known].changedAt = try advance()
            turns[index].entries[known].item = .activity(activity)
        } else {
            try append(.activity(activity), to: index)
        }
        changed(activity.turnID, at: date)
        return true
    }

    /// For a conversation that comes from the disk, when the process that had its turn is gone. Nobody knows how that turn
    /// ended, and only the person decides whether to send it again.
    public mutating func endAbandonedTurns(at date: Date) throws(ChatError) {
        for index in turns.indices {
            let abandoned = turns[index].turn.state.isActive
            if abandoned {
                try turns[index].turn.transition(to: .unknown, reason: .processExited)
                changed(turns[index].id, at: date)
            }
            for place in turns[index].entries.indices {
                let item: Entry.Item
                switch turns[index].entries[place].item {
                case .activity(let activity) where activity.isUnfinished && (abandoned || activity.parentID != nil):
                    item = .activity(activity.with(.unknown))
                case .subagent(var child) where child.state.isActive || child.state == .idle:
                    child.state = .unknown
                    child.observationLoss = .connectionEnded
                    item = .subagent(child)
                default:
                    continue
                }
                turns[index].entries[place].changedAt = try advance()
                turns[index].entries[place].item = item
                changed(turns[index].id, at: date)
            }
        }
    }

    private func index(of turn: UUID) throws(ChatError) -> Int {
        guard let index = turns.lastIndex(where: { $0.id == turn }) else { throw .invalidAction }
        return index
    }

    private mutating func appendMessage(_ message: ChatMessage, to index: Int, replacing: Int? = nil) throws(ChatError) {
        let reserved = childMessageSequences[message.id]
        if reserved == nil, replacing == nil {
            try append(.message(message), to: index)
            return
        }
        if replacing == nil {
            guard turns[index].entries.lazy.filter({ $0.item.isChild }).prefix(ChatLimits.subagentTurnEntries).count
                < ChatLimits.subagentTurnEntries else { throw .limitExceeded }
        }
        let changedAt = try advance()
        childMessageSequences.removeValue(forKey: message.id)
        if let replacing { turns[index].entries.remove(at: replacing) }
        let sequence = reserved ?? changedAt
        let place = turns[index].entries.firstIndex { $0.sequence > sequence } ?? turns[index].entries.endIndex
        turns[index].entries.insert(Entry(sequence: sequence, changedAt: changedAt, item: .message(message)), at: place)
    }

    private mutating func append(_ item: Entry.Item, to index: Int) throws(ChatError) {
        let limit = item.isChild ? ChatLimits.subagentTurnEntries : ChatLimits.entriesPerTurn
        guard turns[index].entries.lazy.filter({ $0.item.isChild == item.isChild }).prefix(limit).count < limit
        else { throw .limitExceeded }
        let sequence = try advance()
        turns[index].entries.append(Entry(sequence: sequence, changedAt: sequence, item: item))
    }

    private mutating func advance() throws(ChatError) -> UInt64 {
        guard lastSequence < ChatLimits.lastNumber else { throw .limitExceeded }
        lastSequence += 1
        return lastSequence
    }

    private mutating func changed(_ turn: UUID, at date: Date) {
        unsavedTurns.insert(turn)
        record.updatedAt = max(record.updatedAt, date)
    }
}

extension ChatActivity {
    fileprivate var isUnfinished: Bool { state == .pending || state == .running }

    fileprivate func with(_ state: State) -> ChatActivity {
        ChatActivity(id: id, turnID: turnID, parentID: parentID, kind: kind, state: state, label: label)
    }
}

extension ChatConversation.Entry: Codable {
    private enum CodingKeys: String, CodingKey { case sequence, changedAt, message, activity, subagent }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        sequence = try fields.decode(UInt64.self, forKey: .sequence)
        changedAt = try fields.decode(UInt64.self, forKey: .changedAt)
        if let message = try fields.decodeIfPresent(ChatMessage.self, forKey: .message) {
            item = .message(message)
        } else if let child = try fields.decodeIfPresent(ChatSubagent.self, forKey: .subagent) {
            var restored = child
            if restored.state.isActive || restored.state == .idle {
                restored.state = .unknown
                restored.observationLoss = .connectionEnded
            }
            item = .subagent(restored)
        } else {
            item = .activity(try fields.decode(ChatActivity.self, forKey: .activity))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(sequence, forKey: .sequence)
        try fields.encode(changedAt, forKey: .changedAt)
        switch item {
        case .message(let message): try fields.encode(message, forKey: .message)
        case .activity(let activity): try fields.encode(activity, forKey: .activity)
        case .subagent(var child):
            // The disk is a history snapshot. A fresh connection must confirm live work again.
            if child.state.isActive || child.state == .idle {
                child.state = .unknown
                child.observationLoss = .connectionEnded
            }
            try fields.encode(child, forKey: .subagent)
        }
    }
}

extension ChatConversation.Turn: Codable {
    fileprivate var messages: some Sequence<ChatMessage> {
        entries.lazy.compactMap { if case .message(let message) = $0.item { message } else { nil } }
    }

    fileprivate func remainingBytes(forChild child: Bool) -> Int {
        let limit = child ? ChatLimits.subagentTurnBytes : ChatLimits.turnBytes
        return limit - entries.lazy.filter { $0.item.isChild == child }.reduce(0) { $0 + $1.item.bytes }
    }

    /// What the store takes, and gives back.
    package func isValid(in chat: UUID) -> Bool {
        let childCount = entries.lazy.filter { $0.item.isChild }.count
        guard turn.chatID == chat, entries.count - childCount <= ChatLimits.entriesPerTurn,
              childCount <= ChatLimits.subagentTurnEntries, remainingBytes(forChild: false) >= 0, remainingBytes(forChild: true) >= 0,
              case .message(let first)? = entries.first?.item, first.id == turn.userMessageID, first.role == .user
        else { return false }
        var last: UInt64 = 0
        var ids: Set<UUID> = []
        var childIDs: Set<UUID> = []
        var nativeIDs: Set<String> = []
        for entry in entries {
            guard entry.sequence > last, entry.changedAt >= entry.sequence, entry.changedAt <= ChatLimits.lastNumber else { return false }
            last = entry.sequence
            switch entry.item {
            case .activity(let activity):
                guard activity.turnID == id, ids.insert(activity.id).inserted,
                      activity.label.map({ $0.utf8.count <= 256 && Wire.withoutControls($0) == $0 }) ?? true
                else { return false }
            case .subagent(let child):
                guard child.turnID == id, child.isValid, ids.insert(child.id).inserted,
                      nativeIDs.insert(child.nativeID).inserted, childIDs.count < ChatLimits.subagentsPerTurn,
                      child.parentID.map(childIDs.contains) != false else { return false }
                childIDs.insert(child.id)
            case .message(let message):
                guard message.turnID == id, ids.insert(message.id).inserted,
                      message.role != .delegator || message.parentActivityID != nil,
                      message.attachments.count <= ChatLimits.attachmentsPerMessage,
                      message.attachments.allSatisfy(\.isValid), message.mentions.count <= ChatLimits.mentionsPerMessage,
                      message.mentions.allSatisfy({ $0.isStorable && $0.isValid(in: message.text) })
                else { return false }
            }
        }
        return true
    }
}

private extension ChatConversation.Entry.Item {
    var isChild: Bool {
        switch self {
        case .subagent: true
        case .message(let message): message.parentActivityID != nil
        case .activity(let activity): activity.parentID != nil
        }
    }

    var bytes: Int {
        switch self {
        case .subagent(let child): child.bytes
        case .message(let message): message.text.utf8.count
        case .activity(let activity): activity.label?.utf8.count ?? 0
        }
    }
}
