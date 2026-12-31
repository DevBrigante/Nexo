import Foundation
import NexoChat
import NexoStorage

/// `chat-settings.json`: accounts, favorites and the permission of new chats. A bad entry takes only itself away.
///
/// Nobody writes a copy they had: `update` always starts from the disk, and calls wait for each other. The service has only one.
public final class ChatSettingsFile: Sendable {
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
    private let turnstile = Turnstile("nexo.chat-settings")

    public init(service: URL) { folder = PrivateFolder(service) }

    private var file: SavedFile<Body> {
        SavedFile(folder: folder, name: ChatPlace.settings, version: StorageFileVersion.chatSettings) { $0.isPartial ? .partial : .good }
    }

    /// Changes nothing on the disk. Without a value, `ChatSettings()` asks for everything.
    public func read() -> ChatFileResult<ChatSettings> { turnstile.run(readNow) }

    private func readNow() -> ChatFileResult<ChatSettings> { file.read().map(\.settings) { $0.removeGrants() } }

    /// Changes what is on the disk now, and tells how it stayed. When `change` throws, nothing is written.
    ///
    /// `change` has only the value it is given: calling `read` or `update` of this same object inside it ends the process, because
    /// both wait for this one. There can be only one object for each folder: two do not wait for each other, and one of the
    /// changes would be lost.
    @discardableResult
    public func update(_ change: (inout ChatSettings) throws -> Void) throws -> ChatSettings {
        try turnstile.run { () throws -> ChatSettings in
            var settings = try readNow().toChange(orNew: ChatSettings())
            try change(&settings)
            try file.write(Body(settings))
            return settings
        }
    }
}

/// `chat-servers.json`: the MCP servers of the chats. Nexo never reads the ones of a project or of a CLI into it. It changes like
/// `ChatSettingsFile`.
public final class ChatMCPServersFile: Sendable {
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
    private let turnstile = Turnstile("nexo.chat-servers")

    public init(service: URL) { folder = PrivateFolder(service) }

    private var file: SavedFile<Body> {
        SavedFile(folder: folder, name: ChatPlace.servers, version: StorageFileVersion.chatServers) { $0.isPartial ? .partial : .good }
    }

    /// Changes nothing on the disk.
    public func read() -> ChatFileResult<ChatMCPServers> { turnstile.run(readNow) }

    private func readNow() -> ChatFileResult<ChatMCPServers> { file.read().map(\.servers) { $0.turnOff() } }

    /// Changes what is on the disk now, and tells how it stayed. When `change` throws, nothing is written.
    ///
    /// `change` has only the value it is given: calling `read` or `update` of this same object inside it ends the process, because
    /// both wait for this one. There can be only one object for each folder: two do not wait for each other, and one of the
    /// changes would be lost.
    @discardableResult
    public func update(_ change: (inout ChatMCPServers) throws -> Void) throws -> ChatMCPServers {
        try turnstile.run { () throws -> ChatMCPServers in
            var servers = try readNow().toChange(orNew: ChatMCPServers())
            try change(&servers)
            try file.write(Body(servers))
            return servers
        }
    }
}

/// The folder of each isolated account, where its CLI keeps the sign-in and the conversations. Nexo only makes it and, when the
/// person asks, deletes it. The path comes from the id each time, and no file tells it.
public struct ChatAccountFolders: Sendable {
    private let service: URL
    private var folder: PrivateFolder { PrivateFolder(service).subfolder(ChatPlace.accounts) }

    public init(service: URL) { self.service = service }

    /// Call it before each use: it checks that the folder is of this user, closed to others and not a link.
    public func claim(_ account: ChatAccount) throws(ChatStorageError) -> URL {
        guard account.kind == .isolated else { throw .invalid }
        do {
            return try folder.subfolder(account.id).claim()
        } catch {
            throw .noPermissionOrSpace
        }
    }

    /// False when a copy of the sign-in is still on the disk, or may be, also without the name of the account or in what an
    /// interrupted restore left. Calling it again tries again.
    @discardableResult
    public func remove(_ account: ChatAccount) -> Bool {
        guard account.kind == .isolated else { return false }
        let isHeldGone = DataStore.removeHeldAccount(account.id, service: service)
        return folder.eraseSubfolder(account.id) && isHeldGone
    }

    /// What an interrupted removal left behind.
    public func removeLeftovers() {
        DataStore.removeHeldLeftovers(service: service)
        folder.removeRemovedSubfolders()
    }
}

extension ChatFileResult {
    /// What is damaged stays next to the new file, and does not stop the person.
    fileprivate func toChange(orNew new: Value) throws(ChatStorageError) -> Value {
        switch self {
        case .current(let value), .partial(let value), .recovered(let value): return value
        case .missing, .damaged: return new
        case .unreadable: throw .noPermissionOrSpace
        case .newerVersion: throw .newerVersion
        }
    }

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
