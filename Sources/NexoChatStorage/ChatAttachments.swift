import Foundation
import NexoChat
import NexoStorage

public struct ChatAttachmentLimits: Equatable, Sendable {
    public var fileBytes: UInt64
    public var chatBytes: UInt64
    public var workspaceBytes: UInt64
    /// In a chat. An empty file takes none of the room above.
    public var files: Int

    public init(fileBytes: UInt64 = 32 << 20, chatBytes: UInt64 = 256 << 20, workspaceBytes: UInt64 = 2 << 30, files: Int = 1000) {
        self.fileBytes = fileBytes
        self.chatBytes = chatBytes
        self.workspaceBytes = workspaceBytes
        self.files = files
    }
}

/// No path or name inside: the error may end up in a log or on the screen.
public enum ChatAttachmentError: Error, Equatable, Sendable {
    case missing
    /// A link, a folder or something else that is not a file.
    case notAFile
    case denied
    /// The path, the name or the type says nothing that Nexo takes.
    case invalid
    case fileTooLarge
    /// The attachments of this chat, or of its project, take all the room they may.
    case noRoom
    case noChat
    case noPermissionOrSpace
}

/// Copies of what the person attached, one file for each, with a name made from the id. The name they had is only text.
extension ChatFiles {
    func attachmentsFolder(_ chat: UUID, in workspace: UUID) -> PrivateFolder {
        chatFolder(chat, in: workspace).subfolder("attachments")
    }

    /// The ending stays when it is a plain one: some programs only know what a file is by it.
    static func fileName(of attachment: ChatAttachment) -> String {
        let parts = attachment.name.split(separator: ".", omittingEmptySubsequences: false)
        let ending = parts.count > 1 ? parts.last?.lowercased() ?? "" : ""
        let isPlain = (1...10).contains(ending.utf8.count) && ending.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
        return name(attachment.id) + (isPlain ? "." + ending : "")
    }

    func attach(path: String, mediaType: String, to record: ChatRecord) throws(ChatAttachmentError) -> ChatAttachment {
        let parts = path.split(separator: "/")
        guard path.hasPrefix("/"), !path.hasSuffix("/"), path.utf8.count <= 4096, !path.utf8.contains(0),
              !parts.contains(".."), !parts.contains("."), let name = parts.last.flatMap({ ChatAttachment.cleanName(String($0)) }),
              ChatAttachment.isMediaType(mediaType) else { throw .invalid }
        do {
            try requireChat(record)
        } catch {
            throw error == .missing ? .noChat : .noPermissionOrSpace
        }
        let room = try room(for: record)
        let id = UUID(), kind = ChatAttachment.kind(of: mediaType)
        let new = ChatAttachment(id: id, name: name, mediaType: mediaType, sizeBytes: 0, kind: kind)
        let size: UInt64
        do {
            size = try attachmentsFolder(record.id, in: record.workspaceID).write(
                Self.fileName(of: new), copyOf: path, limit: min(limits.fileBytes, room)
            )
        } catch {
            switch error {
            case .missing: throw .missing
            case .notAFile: throw .notAFile
            case .denied: throw .denied
            case .tooLarge: throw room < limits.fileBytes ? .noRoom : .fileTooLarge
            case .failed: throw .noPermissionOrSpace
            }
        }
        return ChatAttachment(id: id, name: name, mediaType: mediaType, sizeBytes: size, kind: kind)
    }

    func location(of attachment: ChatAttachment, in record: ChatRecord) -> URL? {
        let folder = attachmentsFolder(record.id, in: record.workspaceID), name = Self.fileName(of: attachment)
        guard folder.readSize(of: name) == attachment.sizeBytes else { return nil }
        return folder.location(of: name)
    }

    func contents(of attachment: ChatAttachment, in record: ChatRecord, limit: Int) -> Data? {
        guard case .data(let data) = attachmentsFolder(record.id, in: record.workspaceID).read(Self.fileName(of: attachment), limit: limit),
              UInt64(data.count) == attachment.sizeBytes else { return nil }
        return data
    }

    /// Counts what is on the disk, so that a copy nobody refers to also counts. Another chat that cannot be read counts as
    /// empty: it does not stop this one.
    private func room(for record: ChatRecord) throws(ChatAttachmentError) -> UInt64 {
        guard let chats = Self.ids(in: workspaceFolder(record.workspaceID)) else { throw .noPermissionOrSpace }
        var inChat: UInt64 = 0, inWorkspace: UInt64 = 0
        for chat in chats {
            guard let sizes = attachmentsFolder(chat, in: record.workspaceID).readSizes() else {
                if chat == record.id { throw .noPermissionOrSpace }
                continue
            }
            let total = sizes.values.reduce(0, +)
            inWorkspace += total
            guard chat == record.id else { continue }
            guard sizes.count < limits.files else { throw .noRoom }
            inChat = total
        }
        guard inChat < limits.chatBytes, inWorkspace < limits.workspaceBytes else { throw .noRoom }
        return min(limits.chatBytes - inChat, limits.workspaceBytes - inWorkspace)
    }

    /// The names that a message or the draft has. `nil` when something that could have another was damaged, is gone or was not
    /// read: then no attachment of the chat may go away.
    func usedFiles(of chat: UUID, in workspace: UUID) -> Set<String>? {
        let folder = chatFolder(chat, in: workspace)
        for folder in [folder, folder.subfolder(ChatPlace.turns)] {
            guard let names = folder.readNames(), !names.contains(where: { $0.contains(Self.aside) }) else { return nil }
        }
        guard case .loaded(let conversation, let recovery) = read(chat, in: workspace), recovery.isComplete,
              !conversation.mayLackTurns else { return nil }
        var used = conversation.attachments
        switch draft(of: chat, in: workspace).read() {
        case .missing: break
        case .current(let body): used += body.draft.attachments
        case .partial, .recovered, .damaged, .unreadable, .newerVersion: return nil
        }
        return Set(used.map(Self.fileName))
    }

    func removeOrphans(of chat: UUID, in workspace: UUID) {
        let folder = attachmentsFolder(chat, in: workspace), names = folder.names()
        guard !names.isEmpty, let used = usedFiles(of: chat, in: workspace) else { return }
        for name in names where !used.contains(name) && UUID(uuidString: String(name.prefix(36))) != nil { folder.remove(name) }
    }
}
