import Foundation
import NexoChat
import NexoStorage

/// The chats of a project, from the files of each one. There is no list apart from them that could tell something else.
public struct ChatIndex: Equatable, Sendable {
    /// The most recent first.
    public internal(set) var records: [ChatRecord] = []
    /// Their files say nothing to this Nexo, and stay where they are.
    public internal(set) var damaged: Set<UUID> = []
    public internal(set) var unreadable: Set<UUID> = []
    public internal(set) var newer: Set<UUID> = []

    public init() {}
}

/// What a conversation lost on the disk.
public struct ChatRecovery: Equatable, Sendable {
    /// Something came from the copy of before the last write.
    public internal(set) var usedPrevious = false
    /// These are not in the conversation. Their files stay where they are.
    public internal(set) var lostTurns: Set<UUID> = []

    public var isComplete: Bool { self == ChatRecovery() }
}

public enum ChatReadResult: Equatable, Sendable {
    case missing
    case loaded(ChatConversation, ChatRecovery)
    case damaged
    case unreadable
    case newerVersion
}

/// Every chat, in `service/chats/<project>/<chat>`: the chat, a file for each turn, the draft and the attachments. A damaged file
/// takes only itself away.
///
/// Only the service writes here, one call at a time.
public struct ChatStore: Sendable {
    let folder: PrivateFolder
    let limits: ChatAttachmentLimits

    /// `service` is the folder of the service, as for the terminals.
    public init(service: URL, limits: ChatAttachmentLimits = ChatAttachmentLimits()) {
        folder = PrivateFolder(service).subfolder(ChatPlace.chats)
        self.limits = limits
    }

    static func name(_ id: UUID) -> String { id.uuidString.lowercased() }

    func workspaceFolder(_ workspace: UUID) -> PrivateFolder { folder.subfolder(Self.name(workspace)) }
    func chatFolder(_ chat: UUID, in workspace: UUID) -> PrivateFolder { workspaceFolder(workspace).subfolder(Self.name(chat)) }
    func chatFolder(_ record: ChatRecord) -> PrivateFolder { chatFolder(record.id, in: record.workspaceID) }

    static func ids(in folder: PrivateFolder) -> Set<UUID>? {
        folder.readNames().map { Set($0.compactMap(UUID.init(uuidString:))) }
    }

    // MARK: Files

    struct Head: Codable, Sendable {
        var revision: UInt64
        var lastSequence: UInt64
        var record: ChatRecord
    }

    func head(_ chat: UUID, in workspace: UUID) -> SavedFile<Head> {
        SavedFile(folder: chatFolder(chat, in: workspace), name: "chat.json", version: StorageFileVersion.chats, limit: 1 << 20) {
            $0.record.id == chat && $0.record.workspaceID == workspace && $0.record.isValid && $0.revision > 0
                && $0.revision <= ChatLimits.lastNumber && $0.lastSequence <= ChatLimits.lastNumber ? .good : .bad
        }
    }

    private func turn(_ id: UUID, of chat: UUID, in workspace: UUID) -> SavedFile<ChatConversation.Turn> {
        SavedFile(
            folder: chatFolder(chat, in: workspace).subfolder(ChatPlace.turns), name: Self.name(id) + ".json",
            version: StorageFileVersion.chats, limit: ChatPlace.readLimit
        ) { $0.id == id && $0.isValid(in: chat) ? .good : .bad }
    }

    /// `nil` when the system refuses to tell.
    private func turnIDs(of chat: UUID, in workspace: UUID) -> Set<UUID>? {
        chatFolder(chat, in: workspace).subfolder(ChatPlace.turns).readNames().map { names in
            Set(names.compactMap { name in
                let ending = [".json", ".json.previous"].first(where: name.hasSuffix)
                return ending.flatMap { UUID(uuidString: String(name.dropLast($0.count))) }
            })
        }
    }

    // MARK: Reading

    /// The projects with some chat. `nil` when the system refuses to tell.
    public func workspaces() -> Set<UUID>? { Self.ids(in: folder) }

    /// `nil` when the system refuses to tell which ones there are.
    public func index(of workspace: UUID) -> ChatIndex? {
        guard let chats = Self.ids(in: workspaceFolder(workspace)) else { return nil }
        var index = ChatIndex()
        for chat in chats {
            switch readHead(chat, in: workspace) {
            // A chat whose first write did not finish.
            case .missing: break
            case .current(let head), .partial(let head), .recovered(let head): index.records.append(head.record)
            case .damaged: index.damaged.insert(chat)
            case .unreadable: index.unreadable.insert(chat)
            case .newerVersion: index.newer.insert(chat)
            }
        }
        index.records.sort { ($0.updatedAt, $0.id.uuidString) > ($1.updatedAt, $1.id.uuidString) }
        return index
    }

    /// An older copy may say more than the person allows now.
    private func readHead(_ chat: UUID, in workspace: UUID) -> ChatFileResult<Head> {
        let result = head(chat, in: workspace).read()
        guard case .recovered(var head) = result else { return result }
        head.record.permissionMode = .ask
        return .recovered(head)
    }

    /// Changes nothing on the disk.
    public func read(_ chat: UUID, in workspace: UUID) -> ChatReadResult {
        var recovery = ChatRecovery()
        let head: Head
        switch readHead(chat, in: workspace) {
        case .missing: return .missing
        case .damaged: return .damaged
        case .unreadable: return .unreadable
        case .newerVersion: return .newerVersion
        case .current(let current), .partial(let current): head = current
        case .recovered(let previous):
            head = previous
            recovery.usedPrevious = true
        }
        guard let ids = turnIDs(of: chat, in: workspace) else { return .unreadable }
        var turns: [ChatConversation.Turn] = []
        for id in ids {
            switch turn(id, of: chat, in: workspace).read() {
            case .missing: break
            case .current(let turn), .partial(let turn): turns.append(turn)
            case .recovered(let turn):
                turns.append(turn)
                recovery.usedPrevious = true
            case .damaged, .unreadable: recovery.lostTurns.insert(id)
            case .newerVersion: return .newerVersion
            }
        }
        let conversation = ChatConversation(
            record: head.record, turns: turns, lastSequence: head.lastSequence, revision: head.revision
        )
        return .loaded(conversation, recovery)
    }

    // MARK: Writing

    /// Writes what changed since the last time. After an error the same conversation can be saved again, and nothing that was on
    /// the disk is lost. A conversation that was read before somebody else saved the chat is refused, so an old copy never
    /// brings back a title, a permission or a chat that the person changed or deleted.
    public func save(_ conversation: inout ChatConversation) throws(ChatStorageError) {
        let record = conversation.record, file = head(record.id, in: record.workspaceID)
        try checkRevision(of: conversation, in: file)
        guard conversation.revision < ChatLimits.lastNumber else { throw .limitExceeded }
        // The last sequence goes first: if a turn is lost, what it had is never used again, and a mention made before stays
        // where it was.
        try file.write(Head(revision: conversation.revision + 1, lastSequence: conversation.lastSequence, record: record))
        conversation.revision += 1
        for turn in conversation.turns where conversation.unsavedTurns.contains(turn.id) {
            try self.turn(turn.id, of: record.id, in: record.workspaceID).write(turn)
            conversation.unsavedTurns.remove(turn.id)
        }
    }

    private func checkRevision(of conversation: ChatConversation, in file: SavedFile<Head>) throws(ChatStorageError) {
        let current = file.examine(), previous = file.examinePrevious()
        switch (current, previous) {
        case (.newer, _), (_, .newer): throw .newerVersion
        case (.unreadable, _), (_, .unreadable): throw .noPermissionOrSpace
        case (.valid(let head, _, _), _):
            guard head.revision == conversation.revision else { throw .outdated }
        case (.missing, .missing):
            guard conversation.revision == 0 else { throw .missing }
            let chats = Self.ids(in: workspaceFolder(conversation.record.workspaceID))
            guard let chats else { throw .noPermissionOrSpace }
            guard chats.count < ChatLimits.chatsPerWorkspace else { throw .limitExceeded }
        // The current one is gone. This conversation came from the older one, or had the current one before that.
        case (_, .valid(let head, _, _)):
            guard conversation.revision == head.revision || conversation.revision == head.revision + 1 else { throw .outdated }
        case (.damaged, _), (_, .damaged):
            guard conversation.revision > 0 else { throw .outdated }
        }
    }

    /// The person deleted the chat, with its draft and its attachments. False when it may still come back.
    @discardableResult
    public func remove(_ chat: UUID, in workspace: UUID) -> Bool {
        switch head(chat, in: workspace).read() {
        // Nobody saw what is in there.
        case .unreadable, .newerVersion: false
        case .missing, .current, .partial, .recovered, .damaged: workspaceFolder(workspace).removeSubfolder(Self.name(chat))
        }
    }

    /// What interrupted writes and removals left behind, and the attachments that nothing refers to. Call it only when the
    /// service starts, before it writes anything.
    public func removeLeftovers() {
        for workspace in workspaces() ?? [] {
            let chats = workspaceFolder(workspace)
            chats.removeRemovedSubfolders()
            for chat in Self.ids(in: chats) ?? [] {
                let folder = chatFolder(chat, in: workspace)
                for folder in [folder, folder.subfolder(ChatPlace.turns), attachmentsFolder(chat, in: workspace)] {
                    folder.removeLeftovers()
                }
                removeOrphans(of: chat, in: workspace)
            }
        }
    }
}
