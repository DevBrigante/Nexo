import Foundation
@testable import NexoChat
import Testing

private let workspace = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

private func conversation(_ id: UUID = sampleChat, title: String = "Blue sample") -> ChatConversation {
    ChatConversation(record: ChatRecord(
        id: id, workspaceID: workspace, worktreePath: sampleFolder, provider: .codex, title: title, createdAt: at(0)
    ))
}

private func draft(_ text: String = "Hello", in chat: UUID = sampleChat, mentions: [ChatDraft.Mention] = []) -> ChatDraft {
    ChatDraft(chatID: chat, text: text, mentions: mentions, updatedAt: at(1))
}

private func chatMention(_ chat: UUID, title: String, at offset: Int) -> ChatDraft.Mention {
    let target = ChatDraft.Mention.Chat(targetChatID: chat, targetWorkspaceID: workspace, snapshotTitle: title)
    return ChatDraft.Mention(target: .chat(target), utf16Offset: offset)
}

extension ChatConversation {
    /// One whole turn, as an adapter tells it.
    fileprivate mutating func exchange(_ question: String, _ answer: String) throws {
        var turn = try send(draft(question, in: id), at: at(2)) { _ in nil }
        try turn.transition(to: .accepted)
        try apply(.turnChanged(turn), at: at(3))
        try apply(.messageCompleted(ChatMessage(turnID: turn.id, role: .assistant, text: answer)), at: at(4))
        try turn.transition(to: .completed)
        try apply(.turnChanged(turn), at: at(5))
    }

    /// As the store does once everything is on the disk.
    fileprivate mutating func save() {
        origin = .saved(UUID())
        savedSequence = lastSequence
    }

    fileprivate var texts: [String] { texts(through: .max) }
    fileprivate func texts(through sequence: UInt64) -> [String] {
        entries(through: sequence).compactMap { if case .message(let message) = $0.item { message.text } else { nil } }
    }
}

@Suite struct ChatConversationTests {
    @Test func sequencesOnlyGrowAcrossTurns() throws {
        var chat = conversation()
        try chat.exchange("One", "Two")
        try chat.exchange("Three", "Four")
        #expect(chat.entries().map(\.sequence) == [1, 2, 3, 4])
        #expect(chat.lastSequence == 4)
        #expect(chat.texts == ["One", "Two", "Three", "Four"])
        #expect(chat.record.updatedAt == at(5))
        // A lost turn takes its numbers along.
        let loaded = ChatConversation(record: chat.record, turns: Array(chat.turns.prefix(1)), lastSequence: 4, origin: .saved(UUID()))
        #expect(loaded.lastSequence == 4)
        // The turns say more than a chat file that was left behind.
        #expect(ChatConversation(record: chat.record, turns: chat.turns.reversed(), lastSequence: 1, origin: .saved(UUID())).lastSequence == 4)
        #expect(ChatConversation(record: chat.record, turns: chat.turns.reversed(), lastSequence: 1, origin: .saved(UUID())).turns == chat.turns)
    }

    @Test func aMentionGoesAsFarAsTheOtherChatWasWhenSending() throws {
        var other = conversation(UUID(), title: "Other sample")
        try other.exchange("One", "Two")
        let mention = chatMention(other.id, title: "Old title", at: 3)
        let pending = draft("See ", mentions: [mention])
        // It went on after the person wrote the mention, and before they sent it.
        try other.exchange("Three", "Four")
        other.save()
        // What is not on the disk yet may be lost, and its numbers used again.
        try other.exchange("Not saved", "Not saved")
        var chat = conversation()
        let turn = try chat.send(pending, at: at(6)) { $0.targetChatID == other.id ? other.point : nil }
        try other.exchange("Five", "Six")

        guard case .message(let message) = try #require(chat.entries().first).item else { return #expect(Bool(false)) }
        #expect(message.id == pending.id && message.id == turn.userMessageID)
        guard case .chat(let sent) = try #require(message.mentions.first).target else { return #expect(Bool(false)) }
        #expect(sent.throughSequence == 4)
        #expect(sent.snapshotTitle == "Other sample")
        #expect(other.texts(through: sent.throughSequence) == ["One", "Two", "Three", "Four"])
        #expect(other.entries().last?.sequence == 8)
        #expect(other.point?.sequence == 4)
        #expect(conversation(UUID()).point == nil)
    }

    @Test func aMentionDoesNotShowHowLaterWorkEnded() throws {
        var chat = conversation()
        let turn = try chat.send(draft(), at: at(1)) { _ in nil }
        let running = ChatActivity(turnID: turn.id, kind: .command, state: .running)
        try chat.apply(.activityUpdated(running), at: at(2))
        chat.save()
        let point = try #require(chat.point)
        let ended = ChatActivity(id: running.id, turnID: turn.id, kind: .command, state: .failed)
        #expect(try chat.apply(.activityUpdated(ended), at: at(3)))
        #expect(chat.lastSequence == point.sequence + 1)
        #expect(chat.entries(through: point.sequence).map(\.item).last == .activity(running))
        #expect(chat.entries().map(\.item).last == .activity(ended))
        #expect(chat.entries().map(\.sequence) == [1, 2])
        // What ended does not start again.
        #expect(try !chat.apply(.activityUpdated(running), at: at(4)))
    }

    @Test func aMentionNeverGoesPastTheLastNumber() throws {
        let target = UUID(), gone = chatMention(target, title: "Other", at: 0)
        for (last, isValid) in [(ChatLimits.lastNumber, true), (ChatLimits.lastNumber + 1, false), (.max, false)] {
            let other = ChatConversation(
                record: conversation(target).record, turns: [], lastSequence: last, origin: .saved(UUID())
            )
            var chat = conversation()
            _ = try chat.send(draft(mentions: [gone]), at: at(1)) { _ in other.point }
            #expect(chat.turns[0].isValid(in: chat.id) == isValid)
        }
    }

    @Test func aTitleIsCleanFromTheStart() {
        let long = String(repeating: "x", count: 199) + "é"
        #expect(conversation(title: long).record.title == String(repeating: "x", count: 199))
        #expect(conversation(title: " Two\nlines\u{202E} ").record.title == "Two lines")
        #expect(conversation(title: long).record.isValid)
    }

    @Test func refusesToSendWithoutLosingAnything() throws {
        var chat = conversation()
        let gone = chatMention(UUID(), title: "Gone", at: 0)
        let own = chatMention(chat.id, title: "Own", at: 0)
        chat.save()
        let before = chat, point = chat.point
        #expect(throws: ChatError.invalidMention) { try chat.send(draft(mentions: [gone]), at: at(1)) { _ in nil } }
        #expect(throws: ChatError.invalidMention) { try chat.send(draft(mentions: [gone]), at: at(1)) { _ in point } }
        #expect(throws: ChatError.invalidMention) { try chat.send(draft(mentions: [own]), at: at(1)) { _ in point } }
        #expect(throws: ChatError.invalidAction) { try chat.send(draft(""), at: at(1)) { _ in nil } }
        #expect(throws: ChatError.invalidAction) { try chat.send(draft(in: UUID()), at: at(1)) { _ in nil } }
        let long = String(repeating: "x", count: ChatLimits.messageBytes + 1)
        #expect(throws: ChatError.limitExceeded) { try chat.send(draft(long), at: at(1)) { _ in nil } }
        #expect(chat == before)
        let first = draft()
        _ = try chat.send(first, at: at(1)) { _ in nil }
        #expect(throws: ChatError.invalidAction) { try chat.send(draft(), at: at(2)) { _ in nil } }
        try chat.endAbandonedTurns(at: at(3))
        #expect(throws: ChatError.invalidAction) { try chat.send(first, at: at(4)) { _ in nil } }
        _ = try chat.send(draft(), at: at(4)) { _ in nil }
    }

    @Test func keepsNothingOfPermissionsAndTextStillArriving() throws {
        var chat = conversation()
        let turn = try chat.send(draft(), at: at(1)) { _ in nil }
        let before = chat
        let request = ChatPermissionRequest(turnID: turn.id, kind: .command, details: .init(command: "print private"))
        for event: ChatEvent in [
            .permissionRequested(request), .permissionResponseSent(id: request.id), .permissionResolved(id: request.id, outcome: .confirmed),
            .messageDelta(turnID: turn.id, messageID: UUID(), parentActivityID: nil, text: "Part"), .oversizedLineDiscarded,
        ] { #expect(try !chat.apply(event, at: at(9))) }
        #expect(chat == before)
    }

    @Test func refusesEventsThatAreNotOfThisChat() throws {
        var chat = conversation()
        let turn = try chat.send(draft(), at: at(1)) { _ in nil }
        let before = chat
        #expect(try !chat.apply(.turnChanged(turn), at: at(9)))
        #expect(throws: ChatError.invalidAction) { try chat.apply(.turnChanged(sampleTurn()), at: at(2)) }
        #expect(throws: ChatError.invalidAction) {
            try chat.apply(.messageCompleted(ChatMessage(turnID: turn.id, role: .user, text: "Forged")), at: at(2))
        }
        #expect(throws: ChatError.invalidAction) {
            try chat.apply(.activityUpdated(ChatActivity(turnID: UUID(), kind: .tool, state: .running)), at: at(2))
        }
        #expect(chat == before)
        let answer = ChatMessage(turnID: turn.id, role: .assistant, text: "Once")
        #expect(try chat.apply(.messageCompleted(answer), at: at(2)))
        #expect(try !chat.apply(.messageCompleted(answer), at: at(3)))
        let long = ChatMessage(turnID: turn.id, role: .assistant, text: String(repeating: "x", count: ChatLimits.turnBytes))
        #expect(throws: ChatError.limitExceeded) { try chat.apply(.messageCompleted(long), at: at(3)) }
    }

    @Test func aTurnLeftByACrashIsUncertain() throws {
        var chat = conversation()
        let turn = try chat.send(draft(), at: at(1)) { _ in nil }
        try chat.apply(.activityUpdated(ChatActivity(turnID: turn.id, kind: .tool, state: .running)), at: at(2))
        try chat.endAbandonedTurns(at: at(3))
        #expect(chat.turns.first?.turn.state == .unknown)
        #expect(chat.turns.first?.turn.failureReason == .processExited)
        guard case .activity(let activity)? = chat.entries().last?.item else { return #expect(Bool(false)) }
        #expect(activity.state == .unknown)
        #expect(chat.activeTurn == nil)
    }

    @Test func theTitleOfThePersonStays() {
        var record = conversation().record
        var changed = record.suggest(title: "From a\nmodel \u{202E}\u{1B} here ")
        #expect(changed && record.title == "From a model here" && !record.isTitleManual)
        changed = record.rename(" \n ")
        #expect(!changed && !record.isTitleManual)
        changed = record.rename("Mine")
        #expect(changed)
        changed = record.suggest(title: "Late")
        #expect(!changed && record.title == "Mine" && record.isTitleManual)
        record.rename(String(repeating: "é", count: 200))
        #expect(record.title.utf8.count == ChatLimits.titleBytes)
        #expect(record.isValid)
    }

    @Test func anotherAccountAsksForPermissionAgain() {
        var record = conversation().record
        record.use(account: "one")
        record.permissionMode = .fullAccess
        record.use(account: "one")
        #expect(record.permissionMode == .fullAccess)
        record.use(account: "two")
        #expect(record.permissionMode == .ask)
    }
}
