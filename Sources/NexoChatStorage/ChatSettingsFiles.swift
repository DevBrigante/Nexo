import Foundation
import NexoChat
import NexoStorage

package struct ChatSettingsSnapshot: Equatable, Sendable {
    package struct Revision: Codable, Equatable, Sendable {
        package enum Source: String, Codable, Sendable { case current, partial, recovered, missing, damaged, unreadable, newerVersion }

        package let source: Source
        package let stamp: UUID?

        package init(source: Source, stamp: UUID?) {
            self.source = source
            self.stamp = stamp
        }
    }

    package let revision: Revision
    package let settings: ChatSettings
}

extension ChatSettingsSnapshot.Revision.Source {
    fileprivate init<Value>(_ result: ChatFileResult<Value>) {
        self = switch result {
        case .current: .current
        case .partial: .partial
        case .recovered: .recovered
        case .missing: .missing
        case .damaged: .damaged
        case .unreadable: .unreadable
        case .newerVersion: .newerVersion
        }
    }
}

/// `chat-settings.json`: accounts, favorites and the permission of new chats. A bad entry takes only itself away.
///
/// Nobody writes a copy they had: `update` always starts from the disk, and calls wait for each other. The service has only one.
public final class ChatSettingsFile: Sendable {
    private struct DirectoryIdentity: Codable, Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        #if canImport(Darwin)
        let createdSeconds: Int
        let createdNanoseconds: Int
        #endif

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(truncatingIfNeeded: info.st_ino)
            #if canImport(Darwin)
            createdSeconds = Int(info.st_birthtimespec.tv_sec)
            createdNanoseconds = Int(info.st_birthtimespec.tv_nsec)
            #endif
        }
    }

    private struct Body: Codable, Sendable {
        var settings: ChatSettings
        var isPartial = false
        var stamp: UUID?
        var directory: DirectoryIdentity?

        init(_ settings: ChatSettings, stamp: UUID, directory: DirectoryIdentity) {
            self.settings = settings
            self.stamp = stamp
            self.directory = directory
        }

        private enum CodingKeys: String, CodingKey { case accounts, favorites, defaultPermissionMode, stamp, directory }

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
            do {
                stamp = try fields.decodeIfPresent(UUID.self, forKey: .stamp)
                directory = try fields.decodeIfPresent(DirectoryIdentity.self, forKey: .directory)
            } catch {
                isPartial = true
            }
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(settings.accounts, forKey: .accounts)
            try fields.encode(settings.favorites, forKey: .favorites)
            try fields.encode(settings.defaultPermissionMode, forKey: .defaultPermissionMode)
            try fields.encodeIfPresent(stamp, forKey: .stamp)
            try fields.encodeIfPresent(directory, forKey: .directory)
        }
    }

    private let folder: PrivateFolder
    private let service: URL
    private let turnstile = Turnstile("nexo.chat-settings")

    public init(service: URL) {
        self.service = service
        folder = PrivateFolder(service)
    }

    private var file: SavedFile<Body> {
        SavedFile(folder: folder, name: ChatPlace.settings, version: StorageFileVersion.chatSettings) { $0.isPartial ? .partial : .good }
    }

    /// Changes nothing on the disk. Without a value, `ChatSettings()` asks for everything.
    public func read() -> ChatFileResult<ChatSettings> { turnstile.run { readNow().result } }

    private func readNow() -> (result: ChatFileResult<ChatSettings>, stamp: UUID?) {
        let stored = file.read()
        let body: ChatFileResult<Body>
        if case .current(let current) = stored,
           current.stamp == nil || current.directory == nil || current.directory != DirectoryIdentity(service) {
            // Restoring a point installs another service directory, even when the file inside it is intact.
            body = .recovered(current)
        } else {
            body = stored
        }
        if case .partial(let partial) = body {
            var settings = partial.settings
            settings.removeGrants()
            return (.partial(settings), partial.stamp)
        }
        return (body.map(\.settings) { $0.removeGrants() }, body.value?.stamp)
    }

    package func snapshot() -> ChatSettingsSnapshot { turnstile.run(snapshotNow) }

    private func snapshotNow() -> ChatSettingsSnapshot {
        let (result, stamp) = readNow()
        return ChatSettingsSnapshot(revision: .init(source: .init(result), stamp: stamp), settings: result.value ?? ChatSettings())
    }

    package func update(
        expecting revision: ChatSettingsSnapshot.Revision, _ change: (inout ChatSettings) throws -> Void
    ) throws -> ChatSettingsSnapshot {
        try turnstile.run { try updateNow(expecting: revision, change) }
    }

    /// Changes what is on the disk now, and tells how it stayed. When `change` throws, nothing is written.
    ///
    /// `change` has only the value it is given: calling `read` or `update` of this same object inside it ends the process, because
    /// both wait for this one. There can be only one object for each folder: two do not wait for each other, and one of the
    /// changes would be lost.
    @discardableResult
    public func update(_ change: (inout ChatSettings) throws -> Void) throws -> ChatSettings {
        try turnstile.run { try updateNow(expecting: nil, change).settings }
    }

    private func updateNow(
        expecting revision: ChatSettingsSnapshot.Revision?, _ change: (inout ChatSettings) throws -> Void
    ) throws -> ChatSettingsSnapshot {
        let current = snapshotNow()
        if let revision, current.revision != revision { throw ChatStorageError.outdated }
        switch current.revision.source {
        case .unreadable: throw ChatStorageError.noPermissionOrSpace
        case .newerVersion: throw ChatStorageError.newerVersion
        default: break
        }
        var settings = current.settings
        try change(&settings)
        if current.revision.source != .current && current.revision.source != .missing { settings.renewBindings() }
        let stamp = UUID()
        guard let claimed = try? folder.claim(), let directory = DirectoryIdentity(claimed) else {
            throw ChatStorageError.noPermissionOrSpace
        }
        try file.write(Body(settings, stamp: stamp, directory: directory))
        return ChatSettingsSnapshot(revision: .init(source: .current, stamp: stamp), settings: settings)
    }
}

package struct ChatServersSnapshot: Equatable, Sendable {
    package let revision: ChatSettingsSnapshot.Revision
    /// Empty when nobody can tell which ones there are, which `revision` says.
    package let servers: ChatMCPServers
}

/// `chat-servers.json`: the MCP servers of the chats. Nexo never reads the ones of a project or of a CLI into it. It changes like
/// `ChatSettingsFile`.
public final class ChatMCPServersFile: Sendable {
    private struct Body: Codable, Sendable {
        var servers: ChatMCPServers
        var isPartial = false
        /// Another one in each write. `nil` in the files of before there was any.
        var stamp: UUID?

        init(_ servers: ChatMCPServers, stamp: UUID) {
            self.servers = servers
            self.stamp = stamp
        }

        private enum CodingKeys: String, CodingKey { case servers, stamp }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let saved = try fields.decode([Lenient<ChatMCPServer>].self, forKey: .servers)
            var servers = ChatMCPServers()
            for server in saved { if let server = server.value { try? servers.add(server) } }
            self.servers = servers
            isPartial = servers.servers.count != saved.count
            do { stamp = try fields.decodeIfPresent(UUID.self, forKey: .stamp) } catch { isPartial = true }
        }

        func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(servers.servers, forKey: .servers)
            try fields.encodeIfPresent(stamp, forKey: .stamp)
        }
    }

    private let folder: PrivateFolder
    private let turnstile = Turnstile("nexo.chat-servers")

    public init(service: URL) { folder = PrivateFolder(service) }

    private var file: SavedFile<Body> {
        SavedFile(folder: folder, name: ChatPlace.servers, version: StorageFileVersion.chatServers) { $0.isPartial ? .partial : .good }
    }

    /// Changes nothing on the disk.
    public func read() -> ChatFileResult<ChatMCPServers> { turnstile.run { readNow().result } }

    private func readNow() -> (result: ChatFileResult<ChatMCPServers>, stamp: UUID?) {
        let stored = file.read()
        return (stored.map(\.servers) { $0.turnOff() }, stored.value?.stamp)
    }

    package func snapshot() -> ChatServersSnapshot { turnstile.run(snapshotNow) }

    private func snapshotNow() -> ChatServersSnapshot {
        let (result, stamp) = readNow()
        return ChatServersSnapshot(revision: .init(source: .init(result), stamp: stamp), servers: result.value ?? ChatMCPServers())
    }

    /// As `ChatSettingsFile` does it: nothing is written over what the person did not see.
    package func update(
        expecting revision: ChatSettingsSnapshot.Revision, _ change: (inout ChatMCPServers) throws -> Void
    ) throws -> ChatServersSnapshot {
        try turnstile.run {
            guard snapshotNow().revision == revision else { throw ChatStorageError.outdated }
            return try updateNow(change)
        }
    }

    /// Changes what is on the disk now, and tells how it stayed. When `change` throws, nothing is written.
    ///
    /// `change` has only the value it is given: calling `read` or `update` of this same object inside it ends the process, because
    /// both wait for this one. There can be only one object for each folder: two do not wait for each other, and one of the
    /// changes would be lost.
    @discardableResult
    public func update(_ change: (inout ChatMCPServers) throws -> Void) throws -> ChatMCPServers {
        try turnstile.run { try updateNow(change).servers }
    }

    private func updateNow(_ change: (inout ChatMCPServers) throws -> Void) throws -> ChatServersSnapshot {
        var servers = try readNow().result.toChange(orNew: ChatMCPServers())
        try change(&servers)
        let stamp = UUID()
        try file.write(Body(servers, stamp: stamp))
        return ChatServersSnapshot(revision: .init(source: .current, stamp: stamp), servers: servers)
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

    package struct Profile: Equatable, Hashable, Sendable {
        package struct Identity: Codable, Equatable, Hashable, Sendable {
            let device: UInt64
            let inode: UInt64
        }

        package let url: URL
        package let identity: Identity
    }

    /// For launch, verify existing directories before use and refuse to repair their permissions.
    package func profile(_ id: UUID, provider: ChatProvider, create: Bool) throws(ChatStorageError) -> Profile? {
        guard provider != .antigravity else { throw .invalid }
        return try withAccounts(create: create) { (parent: Int32) throws(ChatStorageError) -> Profile? in
            let name = id.uuidString.lowercased()
            guard let descriptor = try Self.openDirectory(name, at: parent, create: create) else { return nil }
            defer { close(descriptor) }
            var attributes = stat()
            guard fstat(descriptor, &attributes) == 0 else { throw .noPermissionOrSpace }
            // A directory marker keeps the provider of an orphan without inspecting any of the CLI's files.
            let other = provider == .codex ? ChatProvider.claudeCode : .codex
            var marker = stat()
            guard fstatat(descriptor, "nexo-profile-" + other.rawValue, &marker, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { throw .invalid }
            if let own = try Self.openDirectory("nexo-profile-" + provider.rawValue, at: descriptor, create: create) { close(own) }
            return Profile(
                url: service.appendingPathComponent(ChatPlace.accounts, isDirectory: true).appendingPathComponent(name, isDirectory: true),
                identity: Profile.Identity(
                    device: UInt64(truncatingIfNeeded: attributes.st_dev), inode: UInt64(truncatingIfNeeded: attributes.st_ino)
                )
            )
        } ?? nil
    }

    package func profileIDs() throws(ChatStorageError) -> Set<UUID> {
        try withAccounts(create: false) { (parent: Int32) throws(ChatStorageError) -> Set<UUID> in
            let copied = dup(parent)
            guard copied >= 0 else { throw .noPermissionOrSpace }
            guard let directory = fdopendir(copied) else {
                close(copied)
                throw .noPermissionOrSpace
            }
            defer { closedir(directory) }
            var ids: Set<UUID> = []
            for _ in 0..<1024 {
                errno = 0
                guard let entry = readdir(directory) else {
                    guard errno == 0 else { throw .noPermissionOrSpace }
                    return ids
                }
                let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
                guard let id = UUID(uuidString: name), id.uuidString.lowercased() == name else { continue }
                var attributes = stat()
                if fstatat(parent, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0, attributes.st_mode & S_IFMT == S_IFDIR {
                    ids.insert(id)
                }
            }
            throw .limitExceeded
        } ?? []
    }

    package func removeProfile(_ id: UUID) -> Bool {
        let name = id.uuidString.lowercased()
        let heldGone = DataStore.removeHeldAccount(name, service: service)
        return folder.eraseSubfolder(name) && heldGone
    }

    private func withAccounts<Value>(
        create: Bool, _ body: (Int32) throws(ChatStorageError) -> Value
    ) throws(ChatStorageError) -> Value? {
        guard let root = try Self.openDirectory(service.path, at: AT_FDCWD, create: false) else {
            if create { throw .noPermissionOrSpace }
            return nil
        }
        defer { close(root) }
        guard let accounts = try Self.openDirectory(ChatPlace.accounts, at: root, create: create) else { return nil }
        defer { close(accounts) }
        return try body(accounts)
    }

    private static func openDirectory(_ name: String, at parent: Int32, create: Bool) throws(ChatStorageError) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var descriptor = openat(parent, name, flags)
        if descriptor < 0, errno == ENOENT {
            guard create else { return nil }
            guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw .noPermissionOrSpace }
            descriptor = openat(parent, name, flags)
        }
        guard descriptor >= 0 else { throw .noPermissionOrSpace }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_uid == getuid(), attributes.st_mode & 0o7777 == 0o700 else {
            close(descriptor)
            throw .noPermissionOrSpace
        }
        return descriptor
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
