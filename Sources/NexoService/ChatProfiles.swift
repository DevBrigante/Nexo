import Foundation
import NexoChat
import NexoChatStorage
import NexoProcess
import Synchronization

enum ChatAccountState: Equatable, Sendable {
    case unknownAccount, disabled, unsupportedProfile, invalidProfile
    case notInstalled, incompatibleVersion, signedOut, connected, policyBlocked, unknown, failed
}

struct ChatAccountBinding: Codable, Equatable, Hashable, Sendable {
    let accountID: UUID
    let provider: ChatProvider
    let bindingID: UUID?
    let folderIdentity: ChatAccountFolders.Profile.Identity?
}

struct ChatLaunchProfile: Equatable, Hashable, Sendable {
    let binding: ChatAccountBinding
    fileprivate let folder: ChatAccountFolders.Profile?
    fileprivate let systemHome: String

    var environment: [String: String] {
        let home = folder?.url.path ?? systemHome
        var environment = ["HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        if let folder {
            switch binding.provider {
            case .claudeCode: environment["CLAUDE_CONFIG_DIR"] = folder.url.path
            case .codex: environment["CODEX_HOME"] = folder.url.path
            case .antigravity: break
            }
        }
        return environment
    }
}

enum ChatProfileResult: Equatable, Sendable {
    case ready(ChatLaunchProfile)
    case unavailable(ChatAccountState)
}

enum ChatSettingsChange: Equatable, Sendable {
    case add(provider: ChatProvider, name: String)
    case rename(accountID: UUID, name: String)
    case setEnabled(accountID: UUID, Bool)
    case remove(accountID: UUID)
    case recoverProfile(accountID: UUID, provider: ChatProvider, name: String)
    case deleteOrphan(accountID: UUID)
    case favorite(ChatFavorite, enabled: Bool)
    case defaultPermission(ChatPermissionMode, confirmed: Bool)
    case setUsageReading(accountID: UUID, Bool)
}

enum ChatServersChange: Equatable, Sendable {
    case save(ChatMCPServer)
    case setEnabled(UUID, Bool)
    case remove(UUID)
}

struct ChatSettingsReceipt: Equatable, Sendable {
    let revision: ChatSettingsSnapshot.Revision
    let accountID: UUID?
}

/// All chat storage for one service folder. Callers keep this owner and use its existing stores.
actor ChatProfiles {
    private static let owners = Mutex<[String: ChatProfiles]>([:])

    /// `now` is only for the first one that asks for this folder.
    static func forService(_ service: URL, now: @escaping @Sendable () -> Date = { Date() }) -> ChatProfiles {
        let service = service.standardizedFileURL
        let parent = service.deletingLastPathComponent().resolvingSymlinksInPath()
        let folder = parent.appendingPathComponent(service.lastPathComponent, isDirectory: true)
        return owners.withLock { owners in
            if let existing = owners[folder.path] { return existing }
            let owner = ChatProfiles(service: folder, now: now)
            owners[folder.path] = owner
            return owner
        }
    }

    nonisolated let chats: ChatStore
    nonisolated let servers: ChatMCPServersFile
    private let settings: ChatSettingsFile
    private let folders: ChatAccountFolders
    private let now: @Sendable () -> Date
    private let systemHome = FileManager.default.homeDirectoryForCurrentUser.path
    private let catalog = ChatCatalog()
    private nonisolated let usage: ChatAccountUsage
    private nonisolated let skills: ChatProbeDesk<SkillSlot, ChatSkillList>
    private nonisolated let probes = ChatProbeLine()

    private struct SkillSlot: Hashable, Sendable {
        let profile: ChatLaunchProfile
        let version: String
        let folder: String
        let identity: ChatLaunch.DirectoryIdentity
    }

    private struct Operation {
        let id: UUID
        let expected: ChatSettingsSnapshot.Revision
        let change: ChatSettingsChange
        let receipt: ChatSettingsReceipt
    }

    private var operations: [Operation] = []
    /// When the person last let the usage of an account be read, or took it back.
    private var usageChoices: [UUID: Date] = [:]

    private struct ServersOperation {
        let id: UUID
        let expected: ChatSettingsSnapshot.Revision
        let change: ChatServersChange
    }

    private var serversOperations: [ServersOperation] = []

    private init(service: URL, now: @escaping @Sendable () -> Date) {
        self.now = now
        usage = ChatAccountUsage(now: now)
        skills = ChatProbeDesk(now: now)
        chats = ChatStore(service: service)
        servers = ChatMCPServersFile(service: service)
        settings = ChatSettingsFile(service: service)
        folders = ChatAccountFolders(service: service)
    }

    func snapshot() -> ChatSettingsSnapshot { settings.snapshot() }

    func orphanProfileIDs() throws(ChatStorageError) -> Set<UUID> {
        let snapshot = settings.snapshot()
        switch snapshot.revision.source {
        case .unreadable: throw .noPermissionOrSpace
        case .newerVersion: throw .newerVersion
        default: break
        }
        let known = Set(snapshot.settings.accounts.compactMap { UUID(uuidString: $0.id) })
        return try folders.profileIDs().subtracting(known)
    }

    /// A stale revision never writes. Recent receipts answer a retry after a lost response in this service instance.
    func change(_ change: ChatSettingsChange, id: UUID, expecting revision: ChatSettingsSnapshot.Revision) async throws -> ChatSettingsReceipt {
        if let operation = operations.first(where: { $0.id == id }) {
            guard operation.change == change, operation.expected == revision else { throw ChatStorageError.invalid }
            return operation.receipt
        }
        var affected: UUID?
        let updated = try settings.update(expecting: revision) { settings in
            switch change {
            case .add(let provider, let name):
                let accountID = UUID()
                let kind: ChatAccount.Kind = provider == .antigravity ? .system : .isolated
                var account = try ChatAccount(id: accountID, provider: provider, kind: kind, name: name)
                account.renewBinding()
                try settings.add(account)
                affected = accountID
            case .rename(let accountID, let name):
                var account = try Self.account(accountID, in: settings)
                try account.rename(name)
                try settings.update(account)
                affected = accountID
            case .setEnabled(let accountID, let enabled):
                var account = try Self.account(accountID, in: settings)
                guard !enabled || account.usesSupportedProfile else { throw ChatConfigurationError.unsupported }
                account.isEnabled = enabled
                try settings.update(account)
                affected = accountID
            case .remove(let accountID):
                settings.removeAccount(Self.name(accountID))
                affected = accountID
            case .recoverProfile(let accountID, let provider, let name):
                guard provider != .antigravity else { throw ChatConfigurationError.unsupported }
                guard settings.account(Self.name(accountID)) == nil else { throw ChatConfigurationError.duplicate }
                guard try folders.profile(accountID, provider: provider, create: false) != nil else { throw ChatStorageError.missing }
                var account = try ChatAccount(id: accountID, provider: provider, kind: .isolated, name: name)
                account.isEnabled = false
                account.renewBinding()
                try settings.add(account)
                affected = accountID
            case .deleteOrphan(let accountID):
                guard settings.account(Self.name(accountID)) == nil else { throw ChatStorageError.invalid }
                guard folders.removeProfile(accountID) else { throw ChatStorageError.noPermissionOrSpace }
                affected = accountID
            case .favorite(let favorite, let enabled):
                guard ChatSettings.isSafeIdentifier(favorite.modelId) else { throw ChatConfigurationError.invalidName }
                if enabled { try settings.add(favorite) } else { settings.remove(favorite) }
            case .defaultPermission(let mode, let confirmed):
                try settings.setDefaultPermissionMode(mode, confirmed: confirmed)
            case .setUsageReading(let accountID, let allowed):
                var account = try Self.account(accountID, in: settings)
                try account.setStatusLine(allowed: allowed)
                try settings.update(account)
                affected = accountID
            }
        }
        let receipt = ChatSettingsReceipt(revision: updated.revision, accountID: affected)
        operations.append(Operation(id: id, expected: revision, change: change, receipt: receipt))
        if operations.count > 128 { operations.removeFirst() }
        switch change {
        case .setEnabled(let accountID, _), .remove(let accountID), .recoverProfile(let accountID, _, _):
            await catalog.invalidate(accountID: accountID)
            await usage.forget(account: accountID)
            await skills.forget { $0.profile.binding.accountID == accountID }
        // What was read before the person took it back does not stay either.
        case .setUsageReading(let accountID, _):
            usageChoices[accountID] = now()
            await usage.forget(account: accountID)
        default: break
        }
        return receipt
    }

    /// The binding must be saved with any native session. A recovered/disabled account cannot resume a saved binding.
    func profile(_ accountID: UUID, matching binding: ChatAccountBinding? = nil, create: Bool = true) -> ChatProfileResult {
        let snapshot = settings.snapshot()
        guard let account = snapshot.settings.account(Self.name(accountID)) else {
            return .unavailable(snapshot.revision.source == .current || snapshot.revision.source == .missing ? .unknownAccount : .unknown)
        }
        guard account.isEnabled else { return .unavailable(.disabled) }
        guard account.usesSupportedProfile else { return .unavailable(.unsupportedProfile) }
        let folder: ChatAccountFolders.Profile?
        do {
            if account.kind == .isolated {
                guard let resolved = try folders.profile(accountID, provider: account.provider, create: create && binding == nil) else {
                    return .unavailable(.invalidProfile)
                }
                folder = resolved
            } else {
                folder = nil
            }
        } catch {
            return .unavailable(.invalidProfile)
        }
        let current = ChatAccountBinding(
            accountID: accountID, provider: account.provider, bindingID: account.bindingID, folderIdentity: folder?.identity
        )
        guard binding == nil || binding == current else { return .unavailable(.unknownAccount) }
        return .ready(ChatLaunchProfile(binding: current, folder: folder, systemHome: systemHome))
    }

    func isCurrent(_ launch: ChatLaunchProfile) -> Bool {
        profile(launch.binding.accountID, matching: launch.binding) == .ready(launch)
    }

    func restoredSelection(_ selection: ChatSelection?, binding: ChatAccountBinding?) -> ChatSelection? {
        guard let selection, let binding,
              case .ready = profile(selection.accountID, matching: binding, create: false) else { return nil }
        return selection
    }

    /// Use the version of the executable resolved by the service. The window does not supply it.
    func models(accountID: UUID, version: String, from source: any ChatCatalogSource, refresh: Bool = false) async -> ChatCatalogResult {
        let launch: ChatLaunchProfile
        switch profile(accountID) {
        case .ready(let profile): launch = profile
        case .unavailable(let state): return .unavailable(state)
        }
        let revision = settings.snapshot().revision
        let models = await catalog.models(profile: launch, version: version, from: source, refresh: refresh)
        guard settings.snapshot().revision == revision, isCurrent(launch) else { return .unavailable(.unknown) }
        return models
    }

    // MARK: What the CLIs tell

    /// Of the account as it is when the answer comes: one that changed meanwhile has another.
    func usage(
        of launch: ChatLaunchProfile, _ installation: ChatInstallation, isProven: Bool, refresh: Bool, in runtime: any ChatRuntime,
        mayStart: @escaping @Sendable () -> Bool
    ) async -> ChatProbeResult<ChatUsageReading> {
        let reading = await usage.read(
            .init(profile: launch, version: installation.version), isProven: isProven, isAllowed: allowsUsage(launch), refresh: refresh
        ) { [probes] discovery, _ in
            await probes.ask(discovery, ChatLaunch(
                executable: installation.executable, arguments: ChatCommandLine.arguments(for: discovery), environment: launch.environment,
                directory: "/"
            ), in: runtime, mayStart: mayStart)
        }
        guard isCurrent(launch) else { return .unavailable(.account(.unknown)) }
        // The person may have taken it back meanwhile.
        guard !isProven || launch.binding.provider != .claudeCode || allowsUsage(launch) else { return .unavailable(.notAllowed) }
        return reading
    }

    private func allowsUsage(_ launch: ChatLaunchProfile) -> Bool {
        settings.snapshot().settings.account(Self.name(launch.binding.accountID))?.allowsStatusLine == true
    }

    /// What Claude Code said in a chat, if the person lets it be read.
    func observe(_ window: ChatUsageWindow, of launch: ChatLaunchProfile, version: String, at date: Date) async {
        // What was said before the person let it may only get here now.
        guard isCurrent(launch), allowsUsage(launch), usageChoices[launch.binding.accountID].map({ $0 <= date }) ?? true else { return }
        await usage.observe(window, .init(profile: launch, version: version), at: date)
    }

    func skills(
        of launch: ChatLaunchProfile, _ installation: ChatInstallation, in folder: ChatFolder, refresh: Bool, _ runtime: any ChatRuntime,
        mayStart: @escaping @Sendable () -> Bool
    ) async -> ChatProbeResult<ChatSkillList> {
        let slot = SkillSlot(profile: launch, version: installation.version, folder: folder.path, identity: folder.identity)
        let reading: ChatProbeResult<ChatSkillList>
        if let discovery = ChatDiscovery(provider: launch.binding.provider, question: .skills(folder: folder.path)) {
            reading = await skills.read(slot, refresh: refresh) { [probes] _ in
                switch await probes.ask(discovery, ChatLaunch(
                    executable: installation.executable, arguments: ChatCommandLine.arguments(for: discovery), environment: launch.environment,
                    directory: folder.path, directoryIdentity: folder.identity
                ), in: runtime, mayStart: mayStart) {
                case .skills(let list): .success(list)
                case .signedOut: .failure(.signedOut)
                case .unsupported: .failure(.unsupported)
                case .usage, .failed: .failure(.failed)
                }
            }
        } else {
            reading = await skills.observed(slot)
        }
        guard isCurrent(launch) else { return .unavailable(.account(.unknown)) }
        return reading
    }

    func observe(_ list: ChatSkillList, of launch: ChatLaunchProfile, version: String, in folder: ChatFolder, at date: Date) async {
        guard isCurrent(launch) else { return }
        await skills.observe(SkillSlot(profile: launch, version: version, folder: folder.path, identity: folder.identity), at: date) { _ in list }
    }

    /// The ones that some CLI is being asked about now.
    nonisolated var askedFolders: Set<String> { get async { Set(await skills.asked.map(\.folder)) } }

    /// Without `folders`, all of them, also about the accounts. False when a process stays for longer than `limit`.
    nonisolated func stopQuestions(about folders: Set<String>? = nil, within limit: Duration) async -> Bool {
        async let areSkillsOver = skills.stop(within: limit) { folders?.contains($0.folder) ?? true }
        async let isUsageOver = folders == nil ? usage.stop(within: limit) : true
        let (skills, usage) = await (areSkillsOver, isUsageOver)
        return skills && usage
    }

    // MARK: MCP servers

    /// As `change`. Nothing that is running hears of it: it is for the next session of each chat.
    func changeServers(_ change: ChatServersChange, id: UUID, expecting revision: ChatSettingsSnapshot.Revision) throws -> ChatServersSnapshot {
        if let operation = serversOperations.first(where: { $0.id == id }) {
            guard operation.change == change, operation.expected == revision else { throw ChatStorageError.invalid }
            return servers.snapshot()
        }
        let updated = try servers.update(expecting: revision) { servers in
            switch change {
            case .save(let server): try servers.save(server)
            case .setEnabled(let id, let isEnabled):
                guard var server = servers.servers.first(where: { $0.id == id }) else { throw ChatConfigurationError.unsupported }
                server.isEnabled = isEnabled
                try servers.save(server)
            case .remove(let id): servers.remove(id)
            }
        }
        serversOperations.append(ServersOperation(id: id, expected: revision, change: change))
        if serversOperations.count > 128 { serversOperations.removeFirst() }
        return updated
    }

    private static func account(_ id: UUID, in settings: ChatSettings) throws(ChatConfigurationError) -> ChatAccount {
        guard let account = settings.account(name(id)) else { throw .unknownAccount }
        return account
    }

    private static func name(_ id: UUID) -> String { id.uuidString.lowercased() }
}
