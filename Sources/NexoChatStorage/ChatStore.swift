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
    /// So many more were there, and not even their files are.
    public internal(set) var missingTurns = 0

    public var isComplete: Bool { self == ChatRecovery() }
}

public enum ChatReadResult: Equatable, Sendable {
    case missing
    case loaded(ChatConversation, ChatRecovery)
    case damaged
    case unreadable
    case newerVersion
}

public enum ChatRemoval: Equatable, Sendable {
    /// Nothing of it is on the disk. Also when it was not there.
    case done
    /// It does not come back, and the disk still has some of it. The next `removeLeftovers` tries again.
    case partial
    /// Nothing was touched, and nothing will be: nobody saw what is in there.
    case unreadable
    case newerVersion
    /// The disk did not take the intention, so nothing was deleted either.
    case failed
}

/// Every chat, in `service/chats/<project>/<chat>`: the chat, a file for each turn, the draft and the attachments. A damaged file
/// takes only itself away.
///
/// Only the service writes here, with a single `ChatStore`. Calls from anywhere wait for each other.
public final class ChatStore: Sendable {
    private let files: ChatFiles
    private let turnstile = Turnstile("nexo.chats")

    /// `service` is the folder of the service, as for the terminals.
    public init(service: URL, limits: ChatAttachmentLimits = ChatAttachmentLimits()) {
        let service = PrivateFolder(service)
        files = ChatFiles(
            folder: service.subfolder(ChatPlace.chats), ownFolders: service.subfolder(ChatPlace.folders), limits: limits
        )
    }

    /// The projects with some chat. `nil` when the system refuses to tell.
    public func workspaces() -> Set<UUID>? { turnstile.run { files.workspaces() } }

    /// `nil` when the system refuses to tell which ones there are.
    public func index(of workspace: UUID) -> ChatIndex? { turnstile.run { files.index(of: workspace) } }

    /// Changes nothing on the disk.
    public func read(_ chat: UUID, in workspace: UUID) -> ChatReadResult { turnstile.run { files.read(chat, in: workspace) } }

    /// Writes what changed since the last time. After an error the same conversation can be saved again, and nothing that was on
    /// the disk is lost. A conversation that was read before somebody else saved the chat is refused, so an old copy never
    /// brings back a title, a permission or a chat that the person changed or deleted. When the file of the chat is damaged,
    /// only a conversation that was read after that goes on.
    public func save(_ conversation: inout ChatConversation) throws(ChatStorageError) {
        try turnstile.run { () throws(ChatStorageError) in try files.save(&conversation) }
    }

    /// The person deleted the chat: with its draft, its attachments and, without a project, the folder that only it had. What is
    /// in a project or in a worktree is never looked at.
    @discardableResult
    public func remove(_ chat: UUID, in workspace: UUID) -> ChatRemoval { turnstile.run { files.remove(chat, in: workspace) } }

    /// What interrupted writes and removals left behind, and the attachments that nothing refers to. Call it only when the
    /// service starts, before it writes anything.
    public func removeLeftovers() { turnstile.run { files.removeLeftovers() } }

    // MARK: Session

    /// What the service keeps of the CLI of a chat, apart from the conversation: no mention or export ever has it. Without the
    /// copy of before, since an older one could tie the chat to an account that the person already left.
    package func readSession<Session: Codable & Sendable>(
        _ type: Session.Type, of chat: UUID, in workspace: UUID
    ) -> ChatFileResult<Session> {
        turnstile.run { files.session(type, of: chat, in: workspace).read() }
    }

    /// The chat has to be saved before.
    package func save<Session: Codable & Sendable>(session: Session, of record: ChatRecord) throws(ChatStorageError) {
        try turnstile.run { () throws(ChatStorageError) in
            try files.requireChat(record)
            try files.session(Session.self, of: record.id, in: record.workspaceID).write(session)
        }
    }

    // MARK: Draft

    /// A draft that is already a message of `conversation` was left by a service that ended between the two writes, and is not
    /// told.
    public func readDraft(of conversation: ChatConversation) -> ChatFileResult<ChatDraft> {
        turnstile.run { files.readDraft(of: conversation) }
    }

    /// The chat has to be saved before. The attachments that left the draft go away with this, unless something else has them.
    public func save(_ draft: ChatDraft, of conversation: ChatConversation) throws(ChatStorageError) {
        try turnstile.run { () throws(ChatStorageError) in try files.save(draft, of: conversation) }
    }

    /// The person sent it or does not want it. After sending, call it only once the conversation is saved. False when the draft
    /// may still come back.
    @discardableResult
    public func removeDraft(of conversation: ChatConversation) -> Bool { turnstile.run { files.removeDraft(of: conversation) } }

    // MARK: Attachments

    /// Copies the file at `path`, which the person chose. What is there later does not change the attachment. Save it in the
    /// draft next: what no draft or message refers to goes away the next time the service starts.
    public func attach(path: String, mediaType: String, to record: ChatRecord) throws(ChatAttachmentError) -> ChatAttachment {
        try turnstile.run { () throws(ChatAttachmentError) in try files.attach(path: path, mediaType: mediaType, to: record) }
    }

    /// The file of the attachment, for the CLI to open. `nil` when it is gone, or is not what was copied.
    public func location(of attachment: ChatAttachment, in record: ChatRecord) -> URL? {
        turnstile.run { files.location(of: attachment, in: record) }
    }

    /// The same, already read, when it has no more than `limit`.
    package func contents(of attachment: ChatAttachment, in record: ChatRecord, limit: Int) -> Data? {
        turnstile.run { files.contents(of: attachment, in: record, limit: limit) }
    }
}

/// What `ChatStore` does, without waiting for anybody. Only `ChatStore` has one.
struct ChatFiles: Sendable {
    let folder: PrivateFolder
    /// Of the chats without a project.
    let ownFolders: PrivateFolder
    let limits: ChatAttachmentLimits

    /// In the name of what was damaged, and stays only for somebody to look at.
    static let aside = ".corrupted"
    /// Inside the folder of a chat that the person deleted, before anything else of it goes away. From then on nobody reads it.
    private static let removal = "removed"

    static func name(_ id: UUID) -> String { id.uuidString.lowercased() }

    func workspaceFolder(_ workspace: UUID) -> PrivateFolder { folder.subfolder(Self.name(workspace)) }
    func chatFolder(_ chat: UUID, in workspace: UUID) -> PrivateFolder { workspaceFolder(workspace).subfolder(Self.name(chat)) }
    func chatFolder(_ record: ChatRecord) -> PrivateFolder { chatFolder(record.id, in: record.workspaceID) }

    static func ids(in folder: PrivateFolder) -> Set<UUID>? {
        folder.readNames().map { Set($0.compactMap(UUID.init(uuidString:))) }
    }

    // MARK: Files

    struct Head: Codable, Sendable {
        /// Another one in each write. A number could come again after damage, and an old copy would pass for the last one.
        var stamp: UUID
        var lastSequence: UInt64
        /// How many there are, to know when the file of one is gone.
        var turns: Int
        var mayLackTurns: Bool
        var record: ChatRecord
        /// `nil` in the files of before there were any.
        var compactions: [ChatConversation.CompactionMark]?
    }

    func head(_ chat: UUID, in workspace: UUID) -> SavedFile<Head> {
        SavedFile(folder: chatFolder(chat, in: workspace), name: "chat.json", version: StorageFileVersion.chats, limit: 1 << 20) {
            $0.record.id == chat && $0.record.workspaceID == workspace && $0.record.isValid
                && ChatConversation.areValid($0.compactions ?? [], through: $0.lastSequence)
                && $0.lastSequence <= ChatLimits.lastNumber && (0...ChatLimits.turnsPerChat).contains($0.turns) ? .good : .bad
        }
    }

    func session<Session: Codable & Sendable>(_: Session.Type, of chat: UUID, in workspace: UUID) -> SavedFile<Session> {
        SavedFile(
            folder: chatFolder(chat, in: workspace), name: "session.json", version: StorageFileVersion.chats, limit: 1 << 20,
            keepsPrevious: false
        )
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
                // Also of one that only left something behind.
                let parts = name.split(separator: ".", maxSplits: 1)
                return parts.count == 2 && parts[1].hasPrefix("json") ? UUID(uuidString: String(parts[0])) : nil
            })
        }
    }

    // MARK: Reading

    func workspaces() -> Set<UUID>? { Self.ids(in: folder) }

    func index(of workspace: UUID) -> ChatIndex? {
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
        guard !isRemoved(chat, in: workspace) else { return .missing }
        let result = head(chat, in: workspace).read()
        guard case .recovered(var head) = result else { return result }
        head.record.removeGrants()
        return .recovered(head)
    }

    func read(_ chat: UUID, in workspace: UUID) -> ChatReadResult {
        var recovery = ChatRecovery()
        let head: Head, origin: ChatConversation.Origin
        switch readHead(chat, in: workspace) {
        case .missing: return .missing
        case .damaged: return .damaged
        case .unreadable: return .unreadable
        case .newerVersion: return .newerVersion
        case .current(let current), .partial(let current):
            head = current
            origin = .saved(current.stamp)
        case .recovered(let previous):
            head = previous
            origin = .recovered(previous.stamp)
            recovery.usedPrevious = true
        }
        guard let ids = turnIDs(of: chat, in: workspace) else { return .unreadable }
        var turns: [ChatConversation.Turn] = []
        for id in ids {
            switch turn(id, of: chat, in: workspace).read() {
            case .current(let turn), .partial(let turn): turns.append(turn)
            case .recovered(let turn):
                turns.append(turn)
                recovery.usedPrevious = true
            case .missing, .damaged, .unreadable: recovery.lostTurns.insert(id)
            case .newerVersion: return .newerVersion
            }
        }
        recovery.missingTurns = max(0, head.turns - turns.count - recovery.lostTurns.count)
        let conversation = ChatConversation(
            record: head.record, turns: turns, lastSequence: head.lastSequence, origin: origin,
            mayLackTurns: head.mayLackTurns || !recovery.isComplete, compactions: head.compactions ?? []
        )
        return .loaded(conversation, recovery)
    }

    // MARK: Writing

    func save(_ conversation: inout ChatConversation) throws(ChatStorageError) {
        let record = conversation.record, file = head(record.id, in: record.workspaceID), stamp = UUID()
        try checkOrigin(of: conversation, in: file)
        // The last sequence goes first: if a turn is lost, what it had is never used again, and a mention made before stays
        // where it was.
        try file.write(Head(
            stamp: stamp, lastSequence: conversation.lastSequence, turns: conversation.turns.count,
            mayLackTurns: conversation.mayLackTurns, record: record,
            compactions: conversation.compactions.isEmpty ? nil : conversation.compactions
        ))
        conversation.origin = .saved(stamp)
        for turn in conversation.turns where conversation.unsavedTurns.contains(turn.id) {
            try self.turn(turn.id, of: record.id, in: record.workspaceID).write(turn)
            conversation.unsavedTurns.remove(turn.id)
        }
        conversation.savedSequence = conversation.lastSequence
    }

    private func checkOrigin(of conversation: ChatConversation, in file: SavedFile<Head>) throws(ChatStorageError) {
        guard !isRemoved(conversation.record.id, in: conversation.record.workspaceID) else { throw .missing }
        let current = file.examine(), previous = file.examinePrevious()
        switch (current, previous) {
        case (.newer, _), (_, .newer): throw .newerVersion
        case (.unreadable, _), (_, .unreadable): throw .noPermissionOrSpace
        case (.valid(let head, _, _), _):
            guard conversation.origin == .saved(head.stamp) else { throw .outdated }
        case (.missing, .missing):
            guard conversation.origin == .new else { throw .missing }
            let chats = Self.ids(in: workspaceFolder(conversation.record.workspaceID))
            guard let chats else { throw .noPermissionOrSpace }
            guard chats.count < ChatLimits.chatsPerWorkspace else { throw .limitExceeded }
        // Nobody knows what the last write had, also not who had read the one of before.
        case (_, .valid(let head, _, _)):
            guard conversation.origin == .recovered(head.stamp) else { throw .outdated }
        case (.damaged, _), (_, .damaged): throw .outdated
        }
    }

    // MARK: Removing

    /// Also when it was written by half: the person had asked by then.
    func isRemoved(_ chat: UUID, in workspace: UUID) -> Bool {
        chatFolder(chat, in: workspace).readSize(of: Self.removal) != nil
    }

    func remove(_ chat: UUID, in workspace: UUID) -> ChatRemoval {
        if !isRemoved(chat, in: workspace) {
            switch head(chat, in: workspace).read() {
            case .unreadable: return .unreadable
            case .newerVersion: return .newerVersion
            case .missing, .current, .partial, .recovered, .damaged: break
            }
            guard let chats = Self.ids(in: workspaceFolder(workspace)) else { return .unreadable }
            // Some of it may still be there without its name.
            guard chats.contains(chat) else { return workspaceFolder(workspace).removeRemovedSubfolders() ? .done : .partial }
            do { try chatFolder(chat, in: workspace).write(Self.removal, Data()) } catch { return .failed }
        }
        return finishRemoval(of: chat, in: workspace) ? .done : .partial
    }

    /// The folder of the chat goes last: without it, nobody would know that the other one has to go.
    private func finishRemoval(of chat: UUID, in workspace: UUID) -> Bool {
        if workspace == ChatPlace.noProject, !ownFolders.eraseSubfolder(Self.name(chat)) { return false }
        return workspaceFolder(workspace).eraseSubfolder(Self.name(chat))
    }

    func removeLeftovers() {
        ownFolders.removeRemovedSubfolders()
        for workspace in workspaces() ?? [] {
            let chats = workspaceFolder(workspace)
            chats.removeRemovedSubfolders()
            for chat in Self.ids(in: chats) ?? [] {
                guard !isRemoved(chat, in: workspace) else {
                    _ = finishRemoval(of: chat, in: workspace)
                    continue
                }
                let folder = chatFolder(chat, in: workspace)
                for folder in [folder, folder.subfolder(ChatPlace.turns), attachmentsFolder(chat, in: workspace)] {
                    folder.removeLeftovers()
                }
                removeOrphans(of: chat, in: workspace)
            }
        }
    }
}
