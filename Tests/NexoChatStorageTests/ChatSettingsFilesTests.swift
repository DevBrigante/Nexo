import Foundation
import NexoChat
import NexoChatStorage
import NexoStorage
import NexoTestSupport
import Testing

@Suite struct ChatSettingsFileTests {
    private let fixture = ChatFixture()
    private var file: ChatSettingsFile { ChatSettingsFile(service: fixture.service) }
    private var url: URL { fixture.service.appending(path: "chat-settings.json") }

    private func sample() throws -> ChatSettings {
        var settings = ChatSettings()
        var claude = try ChatAccount(provider: .claudeCode, kind: .isolated, name: "Work")
        try claude.setStatusLine(allowed: true)
        try settings.add(claude)
        try settings.add(ChatAccount(provider: .codex, kind: .system, name: "Home"))
        try settings.add(ChatFavorite(accountId: claude.id, modelId: "model-1"))
        try settings.setDefaultPermissionMode(.fullAccess, confirmed: true)
        return settings
    }

    @Test func savesAndReadsBackClosedToOthers() throws {
        defer { fixture.cleanUp() }
        #expect(file.read() == .missing)
        let settings = try sample()
        try file.update { $0 = settings }
        #expect(file.read() == .current(settings))
        #expect(mode(url).permissions == 0o600 && mode(fixture.service).permissions == 0o700)
        // Only what the person chose, and no path: that one comes from the id.
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains(fixture.service.path) && !text.contains("accounts/"))
        let content = try #require((JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["content"] as? [String: Any])
        #expect(Set(content.keys) == ["accounts", "favorites", "defaultPermissionMode", "stamp", "directory"])
        let accounts = try #require(content["accounts"] as? [[String: Any]])
        #expect(accounts.allSatisfy { Set($0.keys) == ["id", "provider", "kind", "name", "isEnabled", "allowsStatusLine"] })
    }

    @Test(arguments: ["unknown", nil]) func aDefaultThatSaysNothingAsks(_ value: String?) throws {
        defer { fixture.cleanUp() }
        try file.update { $0 = try sample() }
        try edit(url) { $0["defaultPermissionMode"] = value }
        guard case .partial(let settings) = file.read() else { return #expect(Bool(false)) }
        #expect(settings.defaultPermissionMode == .ask)
        #expect(settings.accounts.count == 2)
    }

    @Test func damageNeverBringsBackWhatThePersonHadAllowed() throws {
        defer { fixture.cleanUp() }
        var settings = try sample()
        try file.update { $0 = settings }
        try settings.setDefaultPermissionMode(.ask)
        try file.update { $0 = settings }
        try Data("{".utf8).write(to: url)
        guard case .recovered(let recovered) = file.read() else { return #expect(Bool(false)) }
        #expect(recovered.defaultPermissionMode == .ask)
        #expect(recovered.accounts.map(\.name) == ["Work", "Home"])
        #expect(recovered.accounts.allSatisfy { !$0.allowsStatusLine && !$0.isEnabled })
        let saved = try file.update { $0 = recovered }
        #expect(file.read() == .current(saved))
        #expect(saved.accounts.allSatisfy { $0.bindingID != nil })
        #expect(try Data(contentsOf: URL(filePath: url.path + ".corrupted")) == Data("{".utf8))
        for name in ["", ".previous"] { try Data([0xff]).write(to: URL(filePath: url.path + name)) }
        #expect(file.read() == .damaged)
    }

    @Test func aBadEntryTakesOnlyItselfAway() throws {
        defer { fixture.cleanUp() }
        try file.update { $0 = try sample() }
        try edit(url) { content in
            var accounts = content["accounts"] as? [[String: Any]] ?? []
            accounts[1]["id"] = "../../elsewhere"
            content["accounts"] = accounts
        }
        let damaged = try Data(contentsOf: url)
        guard case .partial(let settings) = file.read() else { return #expect(Bool(false)) }
        #expect(settings.accounts.map(\.name) == ["Work"] && settings.favorites.count == 1)
        let saved = try file.update { $0 = settings }
        #expect(file.read() == .current(saved))
        #expect(try Data(contentsOf: URL(filePath: url.path + ".corrupted")) == damaged)
    }

    @Test func aChangeAlwaysStartsFromTheDisk() throws {
        defer { fixture.cleanUp() }
        let file = file, account = try ChatAccount(provider: .codex, kind: .isolated, name: "Work")
        try file.update { try $0.add(account) }
        DispatchQueue.concurrentPerform(iterations: 40) { number in
            _ = try? file.update { try $0.add(ChatFavorite(accountId: account.id, modelId: "model-\(number)")) }
        }
        #expect(file.read().value?.favorites.count == 40)
        // Nothing is written when the change is refused.
        let before = try Data(contentsOf: url)
        #expect(throws: ChatConfigurationError.duplicate) {
            try file.update {
                $0.removeAccount(account.id)
                try $0.add(account)
                try $0.add(account)
            }
        }
        #expect(try Data(contentsOf: url) == before)
    }

    @Test(arguments: [false, true]) func bothSettingsAPIsRespectRevisionsAndDirectoryRecovery(legacyFile: Bool) throws {
        defer { fixture.cleanUp() }
        let settingsFile = file
        let initial = try sample()
        try settingsFile.update { $0 = initial }
        let old = settingsFile.snapshot()
        #expect(old.revision.source == .current && old.settings == initial)
        let revised = try settingsFile.update(expecting: old.revision) { try $0.setDefaultPermissionMode(.ask) }
        #expect(settingsFile.read() == .current(revised.settings))
        #expect(throws: ChatStorageError.outdated) {
            try settingsFile.update(expecting: old.revision) { _ in }
        }

        let restoredFixture = ChatFixture()
        defer { restoredFixture.cleanUp() }
        let restored = ChatSettingsFile(service: restoredFixture.service)
        try restored.update { _ in }
        let restoredURL = restoredFixture.service.appending(path: "chat-settings.json")
        try Data(contentsOf: url).write(to: restoredURL)
        if legacyFile {
            try edit(restoredURL) {
                $0.removeValue(forKey: "stamp")
                $0.removeValue(forKey: "directory")
            }
        }

        let recovered = restored.snapshot()
        #expect(recovered.revision.source == .recovered)
        #expect(restored.read() == .recovered(recovered.settings))
        #expect(recovered.settings.accounts.allSatisfy { !$0.isEnabled && !$0.allowsStatusLine })
        let saved = try restored.update { $0 = recovered.settings }
        #expect(restored.snapshot().settings == saved)
        #expect(restored.read() == .current(saved))
        #expect(saved.accounts.allSatisfy { !$0.isEnabled && $0.bindingID != nil })
    }

    @Test func aLinkOrANewerFileStays() throws {
        defer { fixture.cleanUp() }
        try file.update { $0 = try sample() }
        let newer = Data(#"{"version":2}"#.utf8)
        try newer.write(to: url)
        #expect(file.read() == .newerVersion)
        #expect(throws: ChatStorageError.newerVersion) { try file.update { $0 = ChatSettings() } }
        #expect(try Data(contentsOf: url) == newer)
        let outside = fixture.service.deletingLastPathComponent().appending(path: "outside")
        try FileManager.default.moveItem(at: url, to: outside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        #expect(file.read() == .damaged)
        try file.update { $0 = ChatSettings() }
        #expect(file.read() == .current(ChatSettings()))
        #expect(try Data(contentsOf: outside) == newer)
    }

    @Test func anAccountHasAFolderOnlyThisUserOpens() throws {
        defer { fixture.cleanUp() }
        let folders = ChatAccountFolders(service: fixture.service)
        let account = try ChatAccount(provider: .codex, kind: .isolated, name: "Work")
        let url = try folders.claim(account)
        #expect(url.lastPathComponent == account.id)
        #expect(mode(url).permissions == 0o700)
        chmod(url.path, 0o755)
        _ = try folders.claim(account)
        #expect(mode(url).permissions == 0o700)
        let system = try ChatAccount(provider: .codex, kind: .system, name: "Home")
        #expect(throws: ChatStorageError.invalid) { try folders.claim(system) }

        let outside = fixture.service.deletingLastPathComponent().appending(path: "outside")
        try FileManager.default.moveItem(at: url, to: outside)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        #expect(throws: ChatStorageError.noPermissionOrSpace) { try folders.claim(account) }
        #expect(!folders.remove(account))
        try FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: outside, to: url)
        #expect(folders.remove(account))
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    /// The folder loses its name and what is in it stays, in the place of the account or in what a restore left.
    @Test(arguments: [false, true]) func anAccountIsOnlyGoneWithoutAnyCopy(isHeld: Bool) throws {
        defer { fixture.cleanUp() }
        let base = fixture.service.deletingLastPathComponent(), folders = ChatAccountFolders(service: fixture.service)
        let backups = base.deletingLastPathComponent().appending(path: base.lastPathComponent + " Backups")
        defer { try? FileManager.default.removeItem(at: backups) }
        try PrivateFolder(backups).prepare()
        let account = try ChatAccount(provider: .codex, kind: .isolated, name: "Work")
        let data = isHeld ? backups.appending(path: ".restore-\(UUID().uuidString)/service") : fixture.service
        let accounts = PrivateFolder(data).subfolder("accounts")
        try accounts.subfolder(account.id).subfolder("closed").write("auth.json", Data("signed in".utf8))
        func close(_ name: String, _ mode: mode_t) { chmod(data.appending(path: "accounts/\(name)/closed").path, mode) }
        close(account.id, 0o500)

        #expect(!folders.remove(account))
        let left = try #require(accounts.names().first)
        #expect(left.hasPrefix(".removed-") && accounts.names().count == 1)
        // Asking again changes nothing while it is there.
        #expect(!folders.remove(account))
        close(left, 0o700)
        folders.removeLeftovers()
        #expect(accounts.names().isEmpty)
        #expect(folders.remove(account))

        // The same once it can be deleted, without the cleaning of the start.
        try accounts.subfolder(".removed-\(UUID().uuidString)").write("auth.json", Data("signed in".utf8))
        #expect(folders.remove(account))
        #expect(accounts.names().isEmpty)
    }

    @Test func aRemovedAccountDoesNotComeBackFromAnInterruptedRestore() throws {
        defer { fixture.cleanUp() }
        let base = fixture.service.deletingLastPathComponent(), folders = ChatAccountFolders(service: fixture.service)
        let backups = base.deletingLastPathComponent().appending(path: base.lastPathComponent + " Backups")
        defer { try? FileManager.default.removeItem(at: backups) }
        let removed = try ChatAccount(provider: .codex, kind: .isolated, name: "Work")
        let kept = try ChatAccount(provider: .codex, kind: .isolated, name: "Home")
        try PrivateFolder(backups).prepare()
        let stuck = PrivateFolder(backups).subfolder(".restore-\(UUID().uuidString)").subfolder("service").subfolder("accounts")
        for account in [removed, kept] { try stuck.subfolder(account.id).write("auth.json", Data("signed in".utf8)) }
        let outside = base.appending(path: "outside")
        try PrivateFolder(outside).subfolder("service/accounts/\(removed.id)").write("auth.json", Data("signed in".utf8))
        let link = backups.appending(path: ".restore-\(UUID().uuidString)")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let url = try folders.claim(removed)

        // Whoever only sees part of it does not hear that it is gone.
        #expect(!folders.remove(removed))
        #expect(FileManager.default.fileExists(atPath: outside.appending(path: "service/accounts/\(removed.id)/auth.json").path))
        try FileManager.default.removeItem(at: link)
        #expect(folders.remove(removed))
        #expect(stuck.names() == [kept.id])
        try DataStore(base: base, appVersion: "0.1.0").openService().close()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        let back = url.deletingLastPathComponent().appending(path: kept.id + "/auth.json")
        #expect(FileManager.default.fileExists(atPath: back.path))
    }
}

@Suite struct ChatMCPServersFileTests {
    private let fixture = ChatFixture()
    private var file: ChatMCPServersFile { ChatMCPServersFile(service: fixture.service) }
    private var url: URL { fixture.service.appending(path: "chat-servers.json") }

    private func sample() throws -> ChatMCPServers {
        var servers = ChatMCPServers()
        try servers.add(ChatMCPServer(
            name: "tools", scope: .everywhere, transport: .stdio(program: "npx", arguments: ["-y", "example"]),
            environment: ["EXAMPLE_TOKEN"], providers: [.codex], isEnabled: true
        ))
        try servers.add(ChatMCPServer(
            name: "remote", scope: .workspace(sampleWorkspace), transport: .sse(url: "https://example.com/sse"),
            providers: [.claudeCode, .antigravity], isEnabled: true
        ))
        try servers.add(ChatMCPServer(
            name: "signed", scope: .everywhere, transport: .http(url: "https://example.com/mcp", headers: [
                .init(name: "Authorization", value: "Bearer ${EXAMPLE_TOKEN}"), .init(name: "X-Api-Key", value: "${EXAMPLE_KEY}"),
            ]), providers: [.codex]
        ))
        return servers
    }

    @Test func `a change of what was not seen is refused, also after the file was changed by another way`() throws {
        defer { fixture.cleanUp() }
        let file = file, empty = file.snapshot()
        #expect(empty.revision == .init(source: .missing, stamp: nil) && empty.servers.servers.isEmpty)
        let sample = try sample(), saved = try file.update(expecting: empty.revision) { $0 = sample }
        #expect(saved == file.snapshot() && saved.revision.source == .current && saved.revision.stamp != nil)
        #expect(throws: ChatStorageError.outdated) { try file.update(expecting: empty.revision) { $0 = ChatMCPServers() } }
        try file.update { $0.turnOff() }
        #expect(throws: ChatStorageError.outdated) { try file.update(expecting: saved.revision) { $0 = sample } }
        #expect(file.snapshot().servers.servers.allSatisfy { !$0.isEnabled })
    }

    @Test func `a revision that cannot be read says that the list is not whole, and takes no server away`() throws {
        defer { fixture.cleanUp() }
        let sample = try sample()
        try file.update { $0 = sample }
        for stamp in ["not-an-id", 7] as [Any] {
            try edit(url) { $0["stamp"] = stamp }
            let found = file.snapshot()
            #expect(found.revision == .init(source: .partial, stamp: nil))
            #expect(found.servers == sample)
        }
        // The file of before there was any is as good as it was.
        try edit(url) { $0["stamp"] = nil }
        let old = file.snapshot()
        #expect(old.revision == .init(source: .current, stamp: nil) && old.servers == sample)
    }

    @Test func savesAndReadsBackClosedToOthers() throws {
        defer { fixture.cleanUp() }
        let servers = try sample()
        try file.update { $0 = servers }
        #expect(file.read() == .current(servers))
        #expect(mode(url).permissions == 0o600)
    }

    @Test func aServerWithASecretOrAShellDoesNotComeIn() throws {
        defer { fixture.cleanUp() }
        try file.update { $0 = try sample() }
        for arguments in [["--token", "short"], ["sh", "-c", "example"]] {
            try edit(url) { content in
                var servers = content["servers"] as? [[String: Any]] ?? []
                servers[0]["arguments"] = arguments
                content["servers"] = servers
            }
            guard case .partial(let servers) = file.read() else { return #expect(Bool(false)) }
            #expect(servers.servers.map(\.name) == ["remote", "signed"])
        }
    }

    @Test func aHeaderWithItsValueInTheFileDoesNotComeIn() throws {
        defer { fixture.cleanUp() }
        try file.update { $0 = try sample() }
        try edit(url) { content in
            var servers = content["servers"] as? [[String: Any]] ?? []
            servers[2]["headers"] = [["name": "Authorization", "value": "Bearer short"]]
            content["servers"] = servers
        }
        guard case .partial(let servers) = file.read() else { return #expect(Bool(false)) }
        #expect(servers.servers.map(\.name) == ["tools", "remote"])
    }

    @Test func serversAddedTogetherAllStay() throws {
        defer { fixture.cleanUp() }
        let file = file
        DispatchQueue.concurrentPerform(iterations: 20) { number in
            _ = try? file.update {
                try $0.add(ChatMCPServer(
                    name: "tool-\(number)", scope: .everywhere, transport: .stdio(program: "example", arguments: []), providers: [.codex]
                ))
            }
        }
        #expect(file.read().value?.servers.count == 20)
    }

    @Test func aServerFromAnOlderCopyIsOff() throws {
        defer { fixture.cleanUp() }
        try file.update { $0 = try sample() }
        try file.update { $0 = ChatMCPServers() }
        try Data("{".utf8).write(to: url)
        guard case .recovered(let servers) = file.read() else { return #expect(Bool(false)) }
        #expect(servers.servers.count == 3)
        #expect(servers.servers.allSatisfy { !$0.isEnabled })
    }

    @Test func theServersOfAProjectAreNotRead() throws {
        defer { fixture.cleanUp() }
        try FileManager.default.createDirectory(at: fixture.service, withIntermediateDirectories: true)
        let project = Data(#"{"mcpServers":{"example":{"command":"example"}}}"#.utf8)
        try project.write(to: fixture.service.appending(path: ".mcp.json"))
        #expect(file.read() == .missing)
        try project.write(to: url)
        #expect(file.read() == .damaged)
    }
}
