import Foundation

/// What the person is writing in a chat, and did not send.
public struct ChatDraft: Equatable, Identifiable, Sendable {
    /// Gives access to nothing yet. Only sending ties it to a point of the other chat.
    public struct Mention: Codable, Equatable, Identifiable, Sendable {
        public let id: UUID
        public let targetChatID: UUID
        public let targetWorkspaceID: UUID
        /// The last known title, for when the chat is gone.
        public var snapshotTitle: String
        public var utf16Offset: Int

        public init(id: UUID = UUID(), targetChatID: UUID, targetWorkspaceID: UUID, snapshotTitle: String, utf16Offset: Int) {
            self.id = id
            self.targetChatID = targetChatID
            self.targetWorkspaceID = targetWorkspaceID
            self.snapshotTitle = snapshotTitle
            self.utf16Offset = utf16Offset
        }

        package func isValid(in text: String) -> Bool {
            snapshotTitle.utf8.count <= ChatLimits.titleBytes && ChatMention.isPlace(utf16Offset, in: text)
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

    package var isValid: Bool {
        text.utf8.count <= ChatLimits.draftBytes
            && mentions.count <= ChatLimits.mentionsPerMessage && mentions.allSatisfy { $0.isValid(in: text) }
            && Set(mentions.map(\.id)).count == mentions.count
            && attachments.count <= ChatLimits.attachmentsPerMessage && attachments.allSatisfy(\.isValid)
            && Set(attachments.map(\.id)).count == attachments.count
    }
}
