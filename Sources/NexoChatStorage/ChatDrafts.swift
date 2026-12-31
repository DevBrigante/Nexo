import Foundation
import NexoChat
import NexoStorage

/// What a draft has on the disk. A bad mention or attachment takes only itself away: the text is what the person would miss.
struct DraftBody: Codable, Sendable {
    private(set) var draft: ChatDraft
    private(set) var isPartial = false

    init(_ draft: ChatDraft) { self.draft = draft }

    private enum CodingKeys: String, CodingKey { case id, chatID, text, mentions, attachments, updatedAt }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let text = try fields.decode(String.self, forKey: .text)
        let mentions = (try? fields.decode([Lenient<ChatDraft.Mention>].self, forKey: .mentions)) ?? []
        let attachments = (try? fields.decode([Lenient<ChatAttachment>].self, forKey: .attachments)) ?? []
        draft = ChatDraft(
            id: try fields.decode(UUID.self, forKey: .id), chatID: try fields.decode(UUID.self, forKey: .chatID), text: text,
            mentions: mentions.compactMap(\.value).filter { $0.isValid(in: text) },
            attachments: attachments.compactMap(\.value).filter(\.isValid),
            updatedAt: try fields.decode(Date.self, forKey: .updatedAt)
        )
        let hasLists = (try? fields.decode([Lenient<ChatDraft.Mention>].self, forKey: .mentions)) != nil
            && (try? fields.decode([Lenient<ChatAttachment>].self, forKey: .attachments)) != nil
        isPartial = !hasLists || draft.mentions.count != mentions.count || draft.attachments.count != attachments.count
    }

    func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(draft.id, forKey: .id)
        try fields.encode(draft.chatID, forKey: .chatID)
        try fields.encode(draft.text, forKey: .text)
        try fields.encode(draft.mentions, forKey: .mentions)
        try fields.encode(draft.attachments, forKey: .attachments)
        try fields.encode(draft.updatedAt, forKey: .updatedAt)
    }
}

/// The draft of each chat, in a file of its own: writing it never touches the conversation.
extension ChatStore {
    func draft(of chat: UUID, in workspace: UUID) -> SavedFile<DraftBody> {
        // Without the copy of before: text that the person deleted, or already sent, must not come back.
        SavedFile(
            folder: chatFolder(chat, in: workspace), name: "draft.json", version: StorageFileVersion.chats, keepsPrevious: false
        ) { $0.draft.chatID == chat && $0.draft.isValid ? ($0.isPartial ? .partial : .good) : .bad }
    }

    /// A draft that is already a message of `conversation` was left by a service that ended between the two writes, and is not
    /// told.
    public func readDraft(of conversation: ChatConversation) -> ChatFileResult<ChatDraft> {
        switch draft(of: conversation.id, in: conversation.record.workspaceID).read() {
        case .current(let body), .partial(let body), .recovered(let body):
            if conversation.hasMessage(body.draft.id) { return .missing }
            return body.isPartial ? .partial(body.draft) : .current(body.draft)
        case .missing: return .missing
        case .damaged: return .damaged
        case .unreadable: return .unreadable
        case .newerVersion: return .newerVersion
        }
    }

    /// The chat has to be saved before. The attachments that left the draft go away with this.
    public func save(_ draft: ChatDraft, of conversation: ChatConversation) throws(ChatStorageError) {
        let record = conversation.record, file = self.draft(of: record.id, in: record.workspaceID)
        guard draft.chatID == record.id, draft.isValid else { throw .invalid }
        // With this id it would be taken for the message, and lost.
        guard !conversation.hasMessage(draft.id) else { throw .alreadySent }
        try requireChat(record)
        guard draft.attachments.allSatisfy({ location(of: $0, in: record) != nil }) else { throw .invalid }
        let old = file.read().value?.draft
        try file.write(DraftBody(draft))
        removeAttachments(old, besides: draft.attachments, conversation)
    }

    /// The person sent it or does not want it. After sending, call it only once the conversation is saved. False when the draft
    /// may still come back.
    @discardableResult
    public func removeDraft(of conversation: ChatConversation) -> Bool {
        let record = conversation.record, file = draft(of: record.id, in: record.workspaceID)
        let old = file.read().value?.draft
        guard file.remove() else { return false }
        removeAttachments(old, besides: [], conversation)
        return true
    }

    private func removeAttachments(_ old: ChatDraft?, besides kept: [ChatAttachment], _ conversation: ChatConversation) {
        let used = Set((kept + conversation.attachments).map(\.id))
        for attachment in old?.attachments ?? [] where !used.contains(attachment.id) { remove(attachment, of: conversation.record) }
    }

    /// Nothing is written for a chat that is gone: it would leave a folder behind.
    func requireChat(_ record: ChatRecord) throws(ChatStorageError) {
        switch head(record.id, in: record.workspaceID).read() {
        case .current, .partial, .recovered: break
        case .missing, .damaged: throw .missing
        case .unreadable: throw .noPermissionOrSpace
        case .newerVersion: throw .newerVersion
        }
    }
}
