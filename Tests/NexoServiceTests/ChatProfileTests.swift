import Foundation
import NexoChat
import NexoChatStorage
@testable import NexoService
import NexoTestSupport
import Testing

@Suite struct ChatProfileTests {
    private let service = TestFolder.new("chat-profiles").appending(path: "service", directoryHint: .isDirectory)

    @Test func sameFolderSharesStoresAndSerializesEdits() async throws {
        let profiles = ChatProfiles.forService(service)
        let alias = service.appending(path: "./", directoryHint: .isDirectory)
        let same = ChatProfiles.forService(alias)
        #expect(profiles === same)
        #expect(profiles.chats === same.chats && profiles.servers === same.servers)

        let revision = await profiles.snapshot().revision
        let id = UUID()
        let change = ChatSettingsChange.add(provider: .codex, name: "Research")
        let receipt = try await profiles.change(change, id: id, expecting: revision)
        #expect(try await same.change(change, id: id, expecting: revision) == receipt)
        await #expect(throws: ChatStorageError.invalid) {
            try await same.change(.add(provider: .codex, name: "Other"), id: id, expecting: revision)
        }
        let outcomes = await withTaskGroup(of: Bool.self, returning: [Bool].self) { tasks in
            for name in ["Studio", "Personal"] {
                tasks.addTask {
                    (try? await same.change(.add(provider: .codex, name: name), id: UUID(), expecting: receipt.revision)) != nil
                }
            }
            var results: [Bool] = []
            for await result in tasks { results.append(result) }
            return results
        }
        #expect(outcomes.filter { $0 }.count == 1)
        #expect(await profiles.snapshot().settings.accounts.count == 2)
    }

    @Test func environmentsAreBuiltFromScratchAndProfilesAreRechecked() async throws {
        let profiles = ChatProfiles.forService(service)
        let claude = try await add(.claudeCode, "Studio", using: profiles)
        let codex = try await add(.codex, "Research", using: profiles)
        let second = try await add(.codex, "Personal", using: profiles)
        let agy = try await add(.antigravity, "System", using: profiles)
        let claudeProfile = try await ready(claude, using: profiles)
        let codexProfile = try await ready(codex, using: profiles)
        let secondProfile = try await ready(second, using: profiles)
        let systemProfile = try await ready(agy, using: profiles)

        let claudeEnvironment = claudeProfile.environment
        let codexEnvironment = codexProfile.environment
        #expect(Set(claudeEnvironment.keys) == ["CLAUDE_CONFIG_DIR", "HOME", "LANG", "PATH"])
        #expect(Set(codexEnvironment.keys) == ["CODEX_HOME", "HOME", "LANG", "PATH"])
        #expect(Set(systemProfile.environment.keys) == ["HOME", "LANG", "PATH"])
        #expect(claudeEnvironment["HOME"] == claudeEnvironment["CLAUDE_CONFIG_DIR"])
        #expect(codexEnvironment["HOME"] == codexEnvironment["CODEX_HOME"])
        #expect(secondProfile.environment["CODEX_HOME"] != codexEnvironment["CODEX_HOME"])
        #expect(systemProfile.binding.folderIdentity == nil)
        #expect(try await profiles.orphanProfileIDs().isEmpty)

        let directory = try #require(codexEnvironment["CODEX_HOME"])
        var mode = stat()
        #expect(lstat(directory, &mode) == 0 && mode.st_mode & 0o7777 == 0o700)
        #expect(chmod(directory, 0o755) == 0)
        #expect(await profiles.profile(codex) == .unavailable(.invalidProfile))
        #expect(lstat(directory, &mode) == 0 && mode.st_mode & 0o7777 == 0o755)
        #expect(chmod(directory, 0o700) == 0)

        let former = directory + "-former"
        try FileManager.default.moveItem(atPath: directory, toPath: former)
        try FileManager.default.createSymbolicLink(atPath: directory, withDestinationPath: former)
        #expect(await profiles.profile(codex) == .unavailable(.invalidProfile))
        try FileManager.default.removeItem(atPath: directory)
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(await profiles.profile(codex, matching: codexProfile.binding) == .unavailable(.unknownAccount))
        #expect(!(await profiles.isCurrent(codexProfile)))
    }

    @Test func settingsRecoveryDisablesEveryAccountAndExpiresOldBindings() async throws {
        let profiles = ChatProfiles.forService(service)
        let codex = try await add(.codex, "Research", using: profiles)
        let claude = try await add(.claudeCode, "Studio", using: profiles)
        let original = try await ready(codex, using: profiles)
        let desired = ChatSelection(accountID: codex, model: .cliDefault, reasoning: nil, permission: .ask)
        #expect(await profiles.restoredSelection(desired, binding: original.binding) == desired)
        try await change(.defaultPermission(.fullAccess, confirmed: true), using: profiles)
        try await change(.rename(accountID: claude, name: "New name"), using: profiles)

        try Data("{".utf8).write(to: service.appending(path: "chat-settings.json"))
        let recovered = await profiles.snapshot()
        #expect(recovered.revision.source == .recovered)
        #expect(recovered.settings.accounts.count == 2)
        #expect(recovered.settings.accounts.allSatisfy { !$0.isEnabled })
        #expect(recovered.settings.defaultPermissionMode == .ask)
        #expect(await profiles.profile(codex) == .unavailable(.disabled))
        #expect(await profiles.restoredSelection(desired, binding: original.binding) == nil)
        try await change(.setEnabled(accountID: codex, true), using: profiles)
        #expect(await profiles.profile(codex, matching: original.binding) == .unavailable(.unknownAccount))
        #expect(await profiles.restoredSelection(desired, binding: original.binding) == nil)
        #expect(await profiles.profile(claude) == .unavailable(.disabled))

        let otherService = TestFolder.new("restored-chat-profiles").appending(path: "service")
        try FileManager.default.createDirectory(at: otherService, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.copyItem(at: service.appending(path: "chat-settings.json"), to: otherService.appending(path: "chat-settings.json"))
        let restored = await ChatProfiles.forService(otherService).snapshot()
        #expect(restored.revision.source == .recovered)
        #expect(restored.settings.accounts.allSatisfy { !$0.isEnabled })
    }

    @Test func orphanProfilesRequireAnExplicitDecision() async throws {
        let profiles = ChatProfiles.forService(service)
        let account = try await add(.codex, "Research", using: profiles)
        let original = try await ready(account, using: profiles)
        let path = try #require(original.environment["CODEX_HOME"])
        try await change(.remove(accountID: account), using: profiles)
        #expect(try await profiles.orphanProfileIDs() == [account])
        #expect(FileManager.default.fileExists(atPath: path))
        await #expect(throws: ChatStorageError.invalid) {
            try await change(.recoverProfile(accountID: account, provider: .claudeCode, name: "Recovered"), using: profiles)
        }

        try await change(.recoverProfile(accountID: account, provider: .codex, name: "Recovered"), using: profiles)
        #expect(try await profiles.orphanProfileIDs().isEmpty)
        #expect(await profiles.profile(account) == .unavailable(.disabled))
        try await change(.setEnabled(accountID: account, true), using: profiles)
        #expect(await profiles.profile(account, matching: original.binding) == .unavailable(.unknownAccount))
        let recovered = try await ready(account, using: profiles)
        #expect(recovered.environment["CODEX_HOME"] == path)

        try await change(.remove(accountID: account), using: profiles)
        try await change(.deleteOrphan(accountID: account), using: profiles)
        #expect(try await profiles.orphanProfileIDs().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test func catalogFiltersHostileFieldsAndKeepsAccountAndVersionSeparate() async throws {
        let profiles = ChatProfiles.forService(service)
        let first = try await add(.codex, "Research", using: profiles)
        let second = try await add(.codex, "Personal", using: profiles)
        let cli = FakeChatSelectionCLI()
        let a = try fresh(await profiles.models(accountID: first, version: "1.0", from: cli))
        let b = try fresh(await profiles.models(accountID: second, version: "1.0", from: cli))
        let newVersion = try fresh(await profiles.models(accountID: first, version: "2.0", from: cli))
        #expect(a.offers?.map(\.id) != b.offers?.map(\.id))
        #expect(a.offers?.map(\.id) != newVersion.offers?.map(\.id))
        #expect(try fresh(await profiles.models(accountID: first, version: "1.0", from: cli)) == a)
        #expect(await cli.catalogCalls == 3)

        for raw in [
            ChatCLICatalog(models: [.init(id: "duplicate", name: "One", reasoning: []), .init(id: "duplicate", name: "Two", reasoning: [])],
                           defaultModelID: nil, provenPermissionModes: [.ask]),
            ChatCLICatalog(models: [.init(id: "example-model", name: "https://example.invalid/login", reasoning: [])],
                           defaultModelID: nil, provenPermissionModes: [.ask]),
            ChatCLICatalog(models: Array(repeating: .init(id: "model", name: "Model", reasoning: []), count: 257),
                           defaultModelID: nil, provenPermissionModes: [.ask]),
        ] {
            await cli.overrideCatalog(.catalog(raw))
            #expect(await profiles.models(accountID: first, version: "3.0", from: cli, refresh: true) == .unavailable(.failed))
        }
        await cli.overrideCatalog(.unavailable(.failed))
        #expect(await profiles.models(accountID: first, version: "1.0", from: cli, refresh: true) == .stale(a, reason: .failed))
        #expect(await profiles.models(accountID: first, version: "1.0", from: cli) == .stale(a, reason: .failed))
        await cli.overrideCatalog(.unavailable(.signedOut))
        #expect(await profiles.models(accountID: first, version: "1.0", from: cli, refresh: true) == .unavailable(.signedOut))
        #expect(await profiles.models(accountID: first, version: "1.0", from: cli) == .unavailable(.signedOut))
    }

    @Test func catalogDeadlineReleasesCallerAndLimitsUnfinishedRequests() async throws {
        let profiles = ChatProfiles.forService(service)
        let account = try await add(.codex, "Research", using: profiles)
        let profile = try await ready(account, using: profiles)
        let cache = ChatCatalog(timeout: .milliseconds(30))
        let cli = FakeChatSelectionCLI()
        await cli.holdCatalog()
        async let first = cache.models(profile: profile, version: "1.0", from: cli)
        await cli.waitForCatalogRequest()
        async let second = cache.models(profile: profile, version: "1.0", from: cli)
        #expect(await first == .unavailable(.failed))
        #expect(await second == .unavailable(.failed))
        #expect(await cache.models(profile: profile, version: "1.0", from: cli) == .unavailable(.failed))
        #expect(await cli.catalogCalls == 1)
        await cli.releaseCatalog()
    }

    @Test func catalogExpiresAndAnAccountChangeInvalidatesAnOutstandingRead() async throws {
        let profiles = ChatProfiles.forService(service)
        let account = try await add(.codex, "Research", using: profiles)
        let profile = try await ready(account, using: profiles)
        let expiredCache = ChatCatalog(lifetime: .zero)
        let completed = FakeChatSelectionCLI()
        _ = try fresh(await expiredCache.models(profile: profile, version: "1.0", from: completed))
        _ = try fresh(await expiredCache.models(profile: profile, version: "1.0", from: completed))
        #expect(await completed.catalogCalls == 2)

        let delayed = FakeChatSelectionCLI()
        await delayed.holdCatalog()
        async let read = profiles.models(accountID: account, version: "2.0", from: delayed)
        await delayed.waitForCatalogRequest()
        try await change(.setEnabled(accountID: account, false), using: profiles)
        #expect(await read == .unavailable(.unknown))
        await delayed.releaseCatalog()
        #expect(await profiles.models(accountID: account, version: "2.0", from: delayed) == .unavailable(.disabled))
    }

    @Test func selectionWaitsForEvidenceAndAChangeOfAccountResetsPermission() async throws {
        let profiles = ChatProfiles.forService(service)
        let first = try await add(.codex, "Research", using: profiles)
        let second = try await add(.claudeCode, "Studio", using: profiles)
        let cli = FakeChatSelectionCLI()
        let modes = await profiles.models(accountID: first, version: "1.0", from: cli)
        let offer = try #require(try fresh(modes).offers?.first)
        let connection = try await session(first, using: profiles)
        let controller = ChatSelectionController()
        let revision = await controller.snapshot().revision
        let full = ChatSelection(accountID: first, model: .id(offer.id), reasoning: .high, permission: .fullAccess)
        let operation = UUID()
        await #expect(throws: ChatSelectionFailure.confirmationRequired) {
            try await controller.stage(full, id: operation, expecting: revision)
        }
        let staged = try await controller.stage(full, id: operation, expecting: revision, fullAccessConfirmed: true)
        #expect(try await controller.stage(full, id: operation, expecting: revision, fullAccessConfirmed: true) == staged)
        try await controller.bind(connection)
        let turn = UUID()
        #expect(await controller.beginTurn(turn, on: connection.id) == nil)
        let confirmed = await controller.confirm(using: modes, from: cli)
        #expect(confirmed.state == .confirmed && confirmed.lastConfirmed?.reasoning == .level("provider-high"))
        #expect(await controller.beginTurn(turn, on: connection.id)?.permission == .fullAccess)

        let ask = ChatSelection(accountID: first, model: .id(offer.id), reasoning: nil, permission: .ask)
        let pending = try await controller.stage(ask, id: UUID(), expecting: staged.revision)
        #expect(await controller.confirm(using: modes, from: cli) == pending)
        #expect(await cli.applied.count == 1)
        #expect(pending.lastConfirmed?.permission == .fullAccess && pending.desired?.permission == .ask)
        await controller.endTurn(turn)
        await cli.useReply(.refused(.policyBlocked))
        let refused = await controller.confirm(using: modes, from: cli)
        #expect(refused.state == .rejected(.policyBlocked))
        #expect(refused.lastConfirmed?.permission == .fullAccess)
        #expect(await controller.beginTurn(UUID(), on: connection.id) == nil)

        let switchAccount = ChatSelection(accountID: second, model: .cliDefault, reasoning: nil, permission: .fullAccess)
        let switched = try await controller.stage(switchAccount, id: UUID(), expecting: pending.revision, fullAccessConfirmed: true)
        #expect(switched.desired?.permission == .ask && switched.lastConfirmed == nil)
        await #expect(throws: ChatSelectionFailure.sessionUnavailable) { try await controller.bind(connection) }
    }

    @Test func lostSelectionResponseIsReadBackWithoutReapplying() async throws {
        let profiles = ChatProfiles.forService(service)
        let account = try await add(.codex, "Research", using: profiles)
        let cli = FakeChatSelectionCLI()
        let modes = await profiles.models(accountID: account, version: "1.0", from: cli)
        let connection = try await session(account, using: profiles)
        let selection = ChatSelection(accountID: account, model: .cliDefault, reasoning: nil, permission: .ask)
        let controller = ChatSelectionController(desired: selection)
        try await controller.bind(connection)
        await cli.useReply(.unknown)
        #expect(await controller.confirm(using: modes, from: cli).state == .uncertain)
        #expect(await controller.beginTurn(UUID(), on: connection.id) == nil)
        await cli.useReply(nil)
        #expect(await controller.confirm(using: modes, from: cli).state == .confirmed)
        #expect(await cli.applied.count == 1)
        #expect(await cli.selectionReads == 1)
        await controller.connectionLost(connection.id)
        #expect(await controller.snapshot().lastConfirmed == nil)
        #expect(await controller.beginTurn(UUID(), on: connection.id) == nil)
    }

    @Test func discoveryUnavailableOnlyAllowsAnExplicitConfirmedDefault() async throws {
        let profiles = ChatProfiles.forService(service)
        let account = try await add(.codex, "Research", using: profiles)
        let cli = FakeChatSelectionCLI()
        let connection = try await session(account, using: profiles)
        await cli.overrideCatalog(.catalog(.init(models: nil, defaultModelID: "known-default", provenPermissionModes: [.ask])))
        let catalog = await profiles.models(accountID: account, version: "1.0", from: cli)
        #expect(try fresh(catalog).offers == nil)

        let named = ChatSelectionController(desired: ChatSelection(accountID: account, model: .id("known-default"), reasoning: nil, permission: .ask))
        try await named.bind(connection)
        #expect(await named.confirm(using: catalog, from: cli).state == .rejected(.invalidChoice))
        let explicit = ChatSelectionController(desired: ChatSelection(accountID: account, model: .cliDefault, reasoning: nil, permission: .ask))
        try await explicit.bind(connection)
        await cli.useReply(.confirmed(connectionID: UUID(), effective: .init(modelID: "known-default", reasoning: .modelDefault, permission: .ask)))
        #expect(await explicit.confirm(using: catalog, from: cli).state == .rejected(.mismatch))
        #expect(await explicit.beginTurn(UUID(), on: connection.id) == nil)
        #expect(await cli.applied.count == 1)
    }

    private func add(_ provider: ChatProvider, _ name: String, using profiles: ChatProfiles) async throws -> UUID {
        let revision = await profiles.snapshot().revision
        let receipt = try await profiles.change(.add(provider: provider, name: name), id: UUID(), expecting: revision)
        return try #require(receipt.accountID)
    }

    private func change(_ change: ChatSettingsChange, using profiles: ChatProfiles) async throws {
        _ = try await profiles.change(change, id: UUID(), expecting: profiles.snapshot().revision)
    }

    private func ready(_ account: UUID, using profiles: ChatProfiles) async throws -> ChatLaunchProfile {
        let result = await profiles.profile(account)
        guard case .ready(let profile) = result else { throw TestFailure.unexpectedResult }
        return profile
    }

    private func fresh(_ result: ChatCatalogResult) throws -> ChatCatalogSnapshot {
        guard case .fresh(let snapshot) = result else { throw TestFailure.unexpectedResult }
        return snapshot
    }

    private func session(_ account: UUID, using profiles: ChatProfiles) async throws -> ChatSelectionSession {
        try await ChatSelectionSession(id: UUID(), profile: ready(account, using: profiles), version: "1.0")
    }

    private enum TestFailure: Error { case unexpectedResult }
}

private actor FakeChatSelectionCLI: ChatCatalogSource, ChatSelectionSource {
    private(set) var catalogCalls = 0
    private(set) var applied: [ChatCLISelection] = []
    private(set) var selectionReads = 0
    private var catalogOverride: ChatCLICatalogReply?
    private var selectionReply: ChatCLISelectionReply?
    private var held = false
    private var available: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?

    func overrideCatalog(_ reply: ChatCLICatalogReply) { catalogOverride = reply }
    func useReply(_ reply: ChatCLISelectionReply?) { selectionReply = reply }
    func holdCatalog() { held = true }

    func waitForCatalogRequest() async {
        if catalogCalls == 0 { await withCheckedContinuation { started = $0 } }
    }

    func releaseCatalog() {
        held = false
        available?.resume()
        available = nil
    }

    func readCatalog(profile: ChatLaunchProfile, version: String, deadline: ContinuousClock.Instant) async -> ChatCLICatalogReply {
        catalogCalls += 1
        started?.resume()
        started = nil
        if held { await withCheckedContinuation { available = $0 } }
        let id = "model-\(version)-\(profile.binding.accountID.uuidString.lowercased().prefix(8))"
        return catalogOverride ?? .catalog(ChatCLICatalog(
            models: [ChatCLIModel(id: id, name: "Sample Model", reasoning: [.init(level: .high, id: "provider-high")])],
            defaultModelID: id, provenPermissionModes: [.ask, .fullAccess]
        ))
    }

    func applySelection(
        _ selection: ChatCLISelection, in session: ChatSelectionSession, deadline: ContinuousClock.Instant
    ) -> ChatCLISelectionReply {
        applied.append(selection)
        return selectionReply ?? .confirmed(connectionID: session.id, effective: selection)
    }

    func readSelection(in session: ChatSelectionSession, deadline: ContinuousClock.Instant) -> ChatCLISelectionReply {
        selectionReads += 1
        if let selectionReply { return selectionReply }
        guard let selection = applied.last else { return .unknown }
        return .confirmed(connectionID: session.id, effective: selection)
    }
}
