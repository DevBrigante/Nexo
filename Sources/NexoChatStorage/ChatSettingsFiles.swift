import Foundation
import NexoChat
import NexoStorage

/// `chat-settings.json`: accounts, favorites and the permission of new chats. A bad entry takes only itself away.
public struct ChatSettingsFile: Sendable {
    private struct Body: Codable, Sendable {
        var settings: ChatSettings
        var isPartial = false

        init(_ settings: ChatSettings) { self.settings = settings }

        private enum CodingKeys: String, CodingKey { case accounts, favorites, defaultPermissionMode }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            var settings = ChatSettings()
            let accounts = try? fields.decode([Lenient<ChatAccount>].self, forKey: .accounts)
            for account in accounts ?? [] { if let account = account.value { try? settings.add(account) } }
            let favorites = try? fields.decode([Lenient<ChatFavorite>].self, forKey: .favorites)
            for favorite in favorites ?? [] { if let favorite = favorite.value { try? settings.add(favorite) } }
            // It is there only because the person confirmed it when it was chosen.
            let mode = try? fields.decode(ChatPermissionMode.self, forKey: .defaultPermissionMode)
            try? settings.setDefaultPermissionMode(mode ?? .ask, confirmed: true)
            self.settings = settings
            isPartial = mode == nil || settings.accounts.count != accounts?.count || settings.favorites.count != favorites?.count
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(settings.accounts, forKey: .accounts)
            try fields.encode(settings.favorites, forKey: .favorites)
            try fields.encode(settings.defaultPermissionMode, forKey: .defaultPermissionMode)
        }
    }

    private let folder: PrivateFolder

    public init(service: URL) { folder = PrivateFolder(service) }

    private var file: SavedFile<Body> {
        SavedFile(folder: folder, name: ChatPlace.settings, version: StorageFileVersion.chatSettings) { $0.isPartial ? .partial : .good }
    }

    /// Changes nothing on the disk. Without a value, `ChatSettings()` asks for everything.
    public func read() -> ChatFileResult<ChatSettings> {
        file.read().map(\.settings) { $0.removeGrants() }
    }

    public func write(_ settings: ChatSettings) throws(ChatStorageError) { try file.write(Body(settings)) }
}

/// `chat-servers.json`: the MCP servers of the chats. Nexo never reads the ones of a project or of a CLI into it.
public struct ChatMCPServersFile: Sendable {
    private struct Body: Codable, Sendable {
        var servers: ChatMCPServers
        var isPartial = false

        init(_ servers: ChatMCPServers) { self.servers = servers }

        private enum CodingKeys: String, CodingKey { case servers }

        init(from decoder: any Decoder) throws {
            let saved = try decoder.container(keyedBy: CodingKeys.self).decode([Lenient<ChatMCPServer>].self, forKey: .servers)
            var servers = ChatMCPServers()
            for server in saved { if let server = server.value { try? servers.add(server) } }
            self.servers = servers
            isPartial = servers.servers.count != saved.count
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(servers.servers, forKey: .servers)
        }
    }

    private let folder: PrivateFolder

    public init(service: URL) { folder = PrivateFolder(service) }

    private var file: SavedFile<Body> {
        SavedFile(folder: folder, name: ChatPlace.servers, version: StorageFileVersion.chatServers) { $0.isPartial ? .partial : .good }
    }

    /// Changes nothing on the disk.
    public func read() -> ChatFileResult<ChatMCPServers> {
        file.read().map(\.servers) { $0.turnOff() }
    }

    public func write(_ servers: ChatMCPServers) throws(ChatStorageError) { try file.write(Body(servers)) }
}

/// The folder of each isolated account, where its CLI keeps the sign-in and the conversations. Nexo only makes it and, when the
/// person asks, deletes it. The path comes from the id each time, and no file tells it.
public struct ChatAccountFolders: Sendable {
    private let folder: PrivateFolder

    public init(service: URL) { folder = PrivateFolder(service).subfolder("accounts") }

    /// Call it before each use: it checks that the folder is of this user, closed to others and not a link.
    public func claim(_ account: ChatAccount) throws(ChatStorageError) -> URL {
        guard account.kind == .isolated else { throw .invalid }
        do {
            return try folder.subfolder(account.id).claim()
        } catch {
            throw .noPermissionOrSpace
        }
    }

    /// False when it is still there, or may be.
    @discardableResult
    public func remove(_ account: ChatAccount) -> Bool { account.kind == .isolated && folder.removeSubfolder(account.id) }

    /// What an interrupted removal left behind.
    public func removeLeftovers() { folder.removeRemovedSubfolders() }
}

extension ChatFileResult {
    /// `reduce` takes away from an older copy what the person may not allow any more.
    func map<Other: Sendable>(_ change: (Value) -> Other, recovered reduce: (inout Other) -> Void) -> ChatFileResult<Other> {
        switch self {
        case .missing: return .missing
        case .current(let value): return .current(change(value))
        case .partial(let value): return .partial(change(value))
        case .recovered(let value):
            var other = change(value)
            reduce(&other)
            return .recovered(other)
        case .damaged: return .damaged
        case .unreadable: return .unreadable
        case .newerVersion: return .newerVersion
        }
    }
}
