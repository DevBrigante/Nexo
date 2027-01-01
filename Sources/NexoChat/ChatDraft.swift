import Foundation

/// What the person is writing in a chat, and did not send.
public struct ChatDraft: Equatable, Identifiable, Sendable {
    /// Gives access to nothing yet. Only sending ties it to a point of the other chat, or finds the file.
    public struct Mention: Codable, Equatable, Identifiable, Sendable {
        public struct Chat: Codable, Equatable, Sendable {
            public let targetChatID: UUID
            public let targetWorkspaceID: UUID
            /// The last known title, for when the chat is gone.
            public var snapshotTitle: String

            public init(targetChatID: UUID, targetWorkspaceID: UUID, snapshotTitle: String) {
                self.targetChatID = targetChatID
                self.targetWorkspaceID = targetWorkspaceID
                self.snapshotTitle = snapshotTitle
            }
        }

        public enum Target: Equatable, Sendable {
            case chat(Chat)
            /// Inside the worktree of the chat that has the draft.
            case path(ChatPath)
        }

        public let id: UUID
        public var target: Target
        public var utf16Offset: Int

        private enum CodingKeys: String, CodingKey { case id, utf16Offset }

        public init(id: UUID = UUID(), target: Target, utf16Offset: Int) {
            self.id = id
            self.target = target
            self.utf16Offset = utf16Offset
        }

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(UUID.self, forKey: .id)
            utf16Offset = try fields.decode(Int.self, forKey: .utf16Offset)
            target = try ChatPath.inMention(decoder).map(Target.path) ?? .chat(Chat(from: decoder))
        }

        /// The target goes next to the other fields, where a chat always was.
        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(id, forKey: .id)
            try fields.encode(utf16Offset, forKey: .utf16Offset)
            switch target {
            case .chat(let chat): try chat.encode(to: encoder)
            case .path(let path): try path.encode(to: encoder)
            }
        }

        package func isValid(in text: String) -> Bool {
            if case .chat(let chat) = target, chat.snapshotTitle.utf8.count > ChatLimits.titleBytes { return false }
            return ChatMention.isPlace(utf16Offset, in: text)
        }
    }

    /// The message has this same id once it is sent, which tells a draft that was left behind from one still to send.
    public let id: UUID
    public let chatID: UUID
    public var text: String
    public var mentions: [Mention]
    public var attachments: [ChatAttachment]
    public var updatedAt: Date

    public init(
        id: UUID = UUID(), chatID: UUID, text: String, mentions: [Mention] = [], attachments: [ChatAttachment] = [], updatedAt: Date
    ) {
        self.id = id
        self.chatID = chatID
        self.text = text
        self.mentions = mentions
        self.attachments = attachments
        self.updatedAt = updatedAt
    }

    /// What comes back to the field, before what the person wrote there meanwhile. Keeps this id.
    package func followed(by other: ChatDraft?) -> ChatDraft {
        guard let other, !other.text.isEmpty || !other.attachments.isEmpty else { return self }
        var joined = self
        joined.text += "\n\n"
        let start = joined.text.utf16.count
        joined.text += other.text
        // Two messages may have the same mention, and a draft has each one once.
        joined.mentions += other.mentions.map { Mention(target: $0.target, utf16Offset: start + $0.utf16Offset) }
        joined.attachments += other.attachments
        joined.updatedAt = max(updatedAt, other.updatedAt)
        return joined
    }

    package var isValid: Bool {
        text.utf8.count <= ChatLimits.draftBytes
            && mentions.count <= ChatLimits.mentionsPerMessage && mentions.allSatisfy { $0.isValid(in: text) }
            && Set(mentions.map(\.id)).count == mentions.count
            && attachments.count <= ChatLimits.attachmentsPerMessage && attachments.allSatisfy(\.isValid)
            && Set(attachments.map(\.id)).count == attachments.count
    }
}
