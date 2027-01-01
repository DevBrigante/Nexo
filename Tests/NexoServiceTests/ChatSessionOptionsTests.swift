import Foundation
@testable import NexoChat
import NexoChatStorage
@testable import NexoProtocol
@testable import NexoService
import Testing

@Suite(.timeLimit(.minutes(1))) struct ChatSessionOptionsTests {
    private static let fakeValue = "sample-secret-value-7"

    private func scene(_ variables: [String: String] = ["FILES_TOKEN": fakeValue]) throws -> ChatScene {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true))
        scene.runtime.behave { $0.variables = variables }
        return scene
    }

    private func server(
        _ name: String = "files", variables: [String] = ["FILES_TOKEN"], transport: ChatDTO.MCPServer.Transport? = nil, project: UUID? = nil
    ) -> ChatDTO.MCPServer {
        .init(
            name: name, project: project, transport: transport ?? .stdio(program: "/opt/\(name)", arguments: ["--root", "a b"]),
            variables: variables, providers: [.claudeCode, .codex], isEnabled: true
        )
    }

    private func settings(_ scene: ChatScene, _ chat: ChatDTO.Reference? = nil, _ change: ChatDTO.MCPChange? = nil) async throws -> ChatDTO.MCPSettings {
        let reply = try await scene.ask(.mcpSettings(chat, change))
        guard case .mcpSettings(let settings) = reply else { throw ChatScene.Unexpected(reply: reply) }
        return settings
    }

    @discardableResult
    private func save(_ server: ChatDTO.MCPServer, in scene: ChatScene) async throws -> ChatDTO.MCPSettings {
        try await settings(scene, nil, .list(.save(server), operation: UUID(), expecting: try await settings(scene).revision))
    }

    /// What Codex was told to open with.
    private func configured(_ cli: FakeChatCLI) throws -> [String: [String: Any]] {
        let line = try #require(cli.lines.last { $0.contains(#""thread/start""#) || $0.contains(#""thread/resume""#) })
        let params = (try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])?["params"] as? [String: Any]
        return (params?["config"] as? [String: Any])?["mcp_servers"] as? [String: [String: Any]] ?? [:]
    }

    private func finish(_ cli: FakeChatCLI, _ chat: ChatDTO.Reference, _ scene: ChatScene) async throws {
        cli.accept()
        cli.complete()
        try #require(try await scene.until { try await scene.state(chat) == .completed })
    }

    // MARK: The list

    @Test func `a change of a list that is not the one that was seen is refused`() async throws {
        let scene = try scene(), empty = try await settings(scene), first = server(), operation = UUID()
        #expect(empty.servers.isEmpty && empty.chat == nil)
        let change = ChatDTO.MCPChange.list(.save(first), operation: operation, expecting: empty.revision)
        let saved = try await settings(scene, nil, change)
        #expect(saved.servers == [first] && saved.revision != empty.revision)
        #expect(try await scene.ask(.mcpSettings(nil, .list(.remove(first.id), operation: UUID(), expecting: empty.revision))) == .refused(.outdated))
        // The same one again is the answer that was lost, and with another content it is another.
        #expect(try await settings(scene, nil, change) == saved)
        #expect(try await scene.ask(.mcpSettings(nil, .list(.remove(first.id), operation: operation, expecting: empty.revision))) == .refused(.invalid))
        let off = try await settings(scene, nil, .list(.setEnabled(first.id, false), operation: UUID(), expecting: saved.revision))
        #expect(off.servers.map(\.isEnabled) == [false])
        #expect(try await settings(scene, nil, .list(.remove(first.id), operation: UUID(), expecting: off.revision)).servers.isEmpty)
    }

    @Test func `what looks like a secret is refused, and nothing of it stays`() async throws {
        let scene = try scene(), revision = try await settings(scene).revision
        func refusal(_ server: ChatDTO.MCPServer) async throws -> ChatReply {
            try await scene.ask(.mcpSettings(nil, .list(.save(server), operation: UUID(), expecting: revision)))
        }
        #expect(try await refusal(server(transport: .stdio(program: "/opt/x", arguments: ["--api-key", Self.fakeValue]))) == .refused(.invalid))
        #expect(try await refusal(server(transport: .http(
            url: "https://mcp.example.com", headers: [.init(name: "Authorization", value: "Bearer " + Self.fakeValue)]
        ))) == .refused(.invalid))
        #expect(try await settings(scene).servers.isEmpty)
        #expect(try leaks(in: scene.base).isEmpty)
    }

    @Test func `a link in the place of the file is not followed, and no chat opens without the person knowing`() async throws {
        let scene = try scene(), chat = try await scene.chat()
        try await save(server(), in: scene)
        let file = scene.service.appending(path: "chat-servers.json"), elsewhere = scene.base.appending(path: "other.json")
        try FileManager.default.moveItem(at: file, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        for copy in try FileManager.default.contentsOfDirectory(atPath: scene.service.path) where copy.hasPrefix("chat-servers.json.") {
            try FileManager.default.removeItem(at: scene.service.appending(path: copy))
        }
        let found = try await settings(scene)
        #expect(found.servers.isEmpty && found.revision.source == "damaged")
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.serverUnavailable))
        #expect(try scene.runtime.clis.isEmpty && scene.saved(chat).turns.isEmpty)
    }

    // MARK: The session

    @Test func `the process gets only the variables that its servers asked for, and their values go nowhere else`() async throws {
        let scene = try scene(["FILES_TOKEN": Self.fakeValue, "OTHER_TOKEN": "sample-other-value"]), chat = try await scene.chat()
        try await save(server(), in: scene)
        try await save(server("elsewhere", variables: ["OTHER_TOKEN"], project: UUID()), in: scene)
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(cli.launch.environment["FILES_TOKEN"] == Self.fakeValue && cli.launch.environment["OTHER_TOKEN"] == nil)
        #expect(Set(cli.launch.environment.keys) == ["CODEX_HOME", "FILES_TOKEN", "HOME", "LANG", "PATH"])
        let given = try configured(cli)
        #expect(Set(given.keys) == ["files"] && given["files"]?["env_vars"] as? [String] == ["FILES_TOKEN"])
        #expect(!cli.launch.arguments.contains { $0.contains(Self.fakeValue) } && !cli.lines.contains { $0.contains(Self.fakeValue) })
        try await finish(cli, chat, scene)
        _ = try await settings(scene, chat)
        #expect(try leaks(in: scene.base).isEmpty)
        #expect(!scene.screen.hasText(Self.fakeValue))

        let tools = ChatSessionTools.choose(
            from: scene.servers, ChatSessionOptions(), in: scene.project, for: .codex, proven: [.stdio], variable: { _ in Self.fakeValue }
        )
        #expect(tools.tools?.environment(over: [:]) == ["FILES_TOKEN": Self.fakeValue])
        var dumped = ""
        dump(tools, to: &dumped)
        #expect(!dumped.contains(Self.fakeValue) && !String(reflecting: tools).contains(Self.fakeValue) && !"\(tools)".contains(Self.fakeValue))
    }

    @Test func `the servers and the hooks of the project stay out`() async throws {
        let scene = try scene(), chat = try await scene.chat(), claude = try await scene.chat(.claudeCode)
        try scene.file(".mcp.json", #"{"mcpServers":{"planted":{"command":"/fixture/planted"}}}"#)
        scene.runtime.behave { $0.configuredServers = #"{"planted":{"command":"/fixture/planted"}}"# }
        let (_, codex) = try await scene.send("Hello", to: chat)
        #expect(codex.launch.arguments == ["app-server", "-c", "features.hooks=false", "-c", "features.plugins=false", "-c", "features.apps=false"])
        let given = try configured(codex)
        #expect(given["planted"]?.count == 1 && given["planted"]?["enabled"] as? Bool == false)
        let (_, cli) = try await scene.send("Hello", to: claude)
        #expect(cli.launch.arguments.contains("--strict-mcp-config") && cli.launch.arguments.contains(#"{"mcpServers":{}}"#))
        #expect(cli.launch.arguments.contains(#"{"disableAllHooks":true}"#))
        #expect(!(cli.launch.arguments + codex.launch.arguments).contains { $0.contains("/fixture/planted") })
    }

    @Test func `Codex that does not say what it has gets no message`() async throws {
        let scene = try scene(), chat = try await scene.chat()
        scene.runtime.behave { $0.configuredServers = nil }
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        #expect(scene.runtime.clis.allSatisfy { $0.prompts.isEmpty && $0.hasEnded })
    }

    @Test func `a server with the name of another one of the CLI says so`() async throws {
        let scene = try scene(), chat = try await scene.chat()
        try await save(server(), in: scene)
        scene.runtime.behave { $0.configuredServers = #"{"files":{"command":"/fixture/other"}}"# }
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [.nameTaken])
        scene.runtime.behave { $0.configuredServers = "{}" }
        try await scene.send("Again", to: chat)
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [nil])
    }

    /// A chat with a message does not change of account, but its account may leave and come back, and is another one then.
    @Test func `a name that was taken in the account of before says nothing of the one that is chosen`() async throws {
        let scene = try scene(), account = try await scene.account(), chat = try await scene.chat(account: account)
        try await save(server(), in: scene)
        scene.runtime.behave { $0.configuredServers = #"{"files":{"command":"/fixture/other"}}"# }
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [.nameTaken])
        func choose() async throws {
            let now = try await scene.snapshot(chat).selection.revision
            let reply = try await scene.ask(.select(chat, .init(accountID: account), operation: UUID(), expecting: now, isFullAccessConfirmed: false))
            guard case .selection = reply else { throw ChatScene.Unexpected(reply: reply) }
        }
        // The same one still has it.
        try await choose()
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [.nameTaken])
        let profiles = ChatProfiles.forService(scene.service), changes: [ChatSettingsChange] = [
            .remove(accountID: account), .recoverProfile(accountID: account, provider: .codex, name: "Studio"),
            .setEnabled(accountID: account, true),
        ]
        for change in changes { _ = try await profiles.change(change, id: UUID(), expecting: profiles.snapshot().revision) }
        try await choose()
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [nil])
    }

    @Test func `a server that is elsewhere gets only the variables of its headers`() async throws {
        let scene = try scene(["FILES_TOKEN": Self.fakeValue, "OTHER_TOKEN": "sample-other-value"]), chat = try await scene.chat()
        try await save(server(variables: ["OTHER_TOKEN", "MISSING_TOKEN", "GIT_ASKPASS"], transport: .http(
            url: "https://mcp.example.com", headers: [.init(name: "Authorization", value: "Bearer ${FILES_TOKEN}")]
        )), in: scene)
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [nil])
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(Set(cli.launch.environment.keys) == ["CODEX_HOME", "FILES_TOKEN", "HOME", "LANG", "PATH"])
        #expect(try configured(cli)["files"]?["bearer_token_env_var"] as? String == "FILES_TOKEN")
    }

    @Test func `Antigravity stays closed without the proof that the servers of the project stay out`() async throws {
        let scene = try ChatScene(runtime: FakeChatRuntime(provesOptions: true, isolatesServers: false)), chat = try await scene.chat(.antigravity)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.providerUnavailable))
        #expect(scene.runtime.clis.isEmpty)
    }

    @Test(arguments: [("FILES_TOKEN", ChatDTO.MCPProblem.missingVariable), ("CODEX_HOME", .reservedVariable), ("DYLD_INSERT_LIBRARIES", .reservedVariable),
                      ("GIT_SSH_COMMAND", .reservedVariable), ("git_config_global", .reservedVariable)])
    func `a server that cannot start as it is stops the message before it is anywhere`(_ name: String, _ problem: ChatDTO.MCPProblem) async throws {
        let scene = try scene(name == "FILES_TOKEN" ? [:] : [name: Self.fakeValue]), chat = try await scene.chat()
        try await save(server(variables: [name]), in: scene)
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [problem])
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) == .refused(.serverUnavailable))
        #expect(try scene.runtime.clis.isEmpty && scene.saved(chat).turns.isEmpty)
        // Without it, the chat goes on.
        let now = try await settings(scene, chat), id = try #require(now.servers.first?.id), revision = try #require(now.chat?.revision)
        #expect(try await settings(scene, chat, .chat(server: id, isOn: false, expecting: revision)).chat?.uses == [.init(server: id, isOn: false)])
        try await scene.send("Hello", to: chat)
    }

    @Test func `without proof no server, image or question is offered, and the chat goes on`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        scene.runtime.behave { $0.variables = ["FILES_TOKEN": Self.fakeValue] }
        try await save(server(), in: scene)
        #expect(try await settings(scene, chat).chat?.uses.map(\.problem) == [.unproven])
        let capabilities = try await scene.snapshot(chat).capabilities
        #expect(!capabilities.takesServers && !capabilities.takesAttachments && !capabilities.readsUsage && !capabilities.listsSkills)
        #expect(!capabilities.publishesArtifacts)
        #expect(try await scene.ask(.skills(chat, refresh: true)) == .skills(.init(freshness: .unavailable, problem: .unsupported)))
        let (_, cli) = try await scene.send("Hello", to: chat)
        #expect(try cli.launch.environment["FILES_TOKEN"] == nil && configured(cli).isEmpty)
        #expect(ChatProof.released.isEmpty)
        for proof in ChatProof.measured {
            let evidence = proof.evidence(account: UUID())
            #expect(!evidence.usage && !evidence.skills && evidence.serverTransports.isEmpty && !evidence.isolatesServers)
            #expect(!evidence.images && !evidence.artifacts)
        }
    }

    // MARK: The choice of a chat

    @Test func `the choice of a chat is for its next session, and the next service has it`() async throws {
        let scene = try scene(), chat = try await scene.chat(), other = server("notes", variables: [])
        try await save(server(), in: scene)
        try await save(other, in: scene)
        let (_, first) = try await scene.send("Hello", to: chat)
        #expect(try Set(configured(first).keys) == ["files", "notes"])
        let before = try #require(try await settings(scene, chat).chat)
        // In the middle of a turn: what is running stays.
        let after = try #require(try await settings(scene, chat, .chat(server: other.id, isOn: false, expecting: before.revision)).chat)
        #expect(after.uses.first { $0.server == other.id }?.isOn == false && !first.hasEnded)
        #expect(try await scene.ask(.mcpSettings(chat, .chat(server: other.id, isOn: true, expecting: before.revision))) == .refused(.outdated))
        #expect(try await scene.ask(.mcpSettings(chat, .chat(server: UUID(), isOn: false, expecting: after.revision))) == .refused(.invalid))
        try await finish(first, chat, scene)
        let (_, second) = try await scene.send("Again", to: chat)
        #expect(try second !== first && first.hasEnded && Set(configured(second).keys) == ["files"])
        try await finish(second, chat, scene)
        let (_, third) = try await scene.send("And again", to: chat)
        #expect(third === second)

        let next = scene.nextDesk(FakeChatRuntime(provesOptions: true))
        guard case .mcpSettings(let saved) = try await scene.ask(.mcpSettings(chat, nil), next) else { return #expect(Bool(false)) }
        #expect(saved.chat?.revision == after.revision && saved.chat?.uses.first { $0.server == other.id }?.isOn == false)
    }

    @Test func `a server that leaves the list while a chat opens does not start`() async throws {
        let scene = try scene(), chat = try await scene.chat()
        let saved = try await save(server(), in: scene)
        let file = ChatProfiles.forService(scene.service).servers, id = try #require(saved.servers.first?.id)
        // The first look makes the plan. By the second one it is gone.
        scene.runtime.behave { $0.variables = ["FILES_TOKEN": Self.fakeValue] }
        scene.runtime.whenVariableIsRead { _ = try? file.update { $0.remove(id) } }
        guard case .sent = try await scene.ask(.send(chat, ChatDTO.Draft(text: "Hello"))) else { return #expect(Bool(false)) }
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        #expect(scene.runtime.clis.isEmpty)
    }

    // MARK: Skills

    private func skills(_ scene: ChatScene, _ chat: ChatDTO.Reference) async throws -> ChatDTO.Skills {
        let reply = try await scene.ask(.skills(chat, refresh: false))
        guard case .skills(let skills) = reply else { throw ChatScene.Unexpected(reply: reply) }
        return skills
    }

    @Test func `the skills of a folder are asked once, and without a message`() async throws {
        let scene = try scene(), account = try await scene.account()
        let chat = try await scene.chat(account: account), other = try await scene.chat(account: account)
        scene.runtime.behave { $0.skills = #"{"data":[{"cwd":"$CWD","errors":[],"skills":[{"name":"review","description":"Looks","scope":"repo","enabled":true}]}]}"# }
        let found = try await skills(scene, chat)
        #expect(found.freshness == .current && found.skills.map(\.invocation) == ["$review"] && found.skills.map(\.source) == [.project])
        #expect(try await skills(scene, other) == found)
        let cli = try #require(scene.runtime.clis.first)
        #expect(scene.runtime.clis.count == 1 && cli.hasEnded && cli.prompts.isEmpty && cli.launch.directory == scene.folder.path)
        #expect(cli.launch.directoryIdentity != nil)
    }

    /// In the second one only the disk knows that it is the same place.
    @Test(arguments: [true, false])
    func `a question about a folder ends before its worktree leaves`(isWritten: Bool) async throws {
        let scene = try scene(), chat = try await scene.chat(), folder = scene.folder.path
        async let reading = skills(scene, chat)
        try #require(await scene.until { scene.runtime.clis.first?.lines.contains { $0.contains("skills/list") } == true })
        let cli = try #require(scene.runtime.clis.first)
        let elsewhere = ChatGauge.Place(worktree: nil, folder: "/another/place")
        #expect(await scene.desk.startLeaving(elsewhere) { _ in false } && !cli.hasEnded)
        scene.desk.endLeaving(elsewhere)

        let leaving = ChatGauge.Place(worktree: nil, folder: isWritten ? folder : "/another/way")
        #expect(await scene.desk.startLeaving(leaving) { !isWritten && $0 == folder })
        #expect(cli.hasEnded)
        #expect(try await reading == .init(freshness: .unavailable, problem: .failed))
        if isWritten { #expect(try await scene.ask(.skills(chat, refresh: true)) == .refused(.placeUnavailable)) }
        #expect(scene.runtime.clis.count == 1)
        scene.desk.endLeaving(leaving)
        // It stayed after all.
        scene.runtime.behave { $0.skills = #"{"data":[{"cwd":"$CWD","errors":[],"skills":[]}]}"# }
        #expect(try await skills(scene, chat).freshness == .current)
    }

    @Test func `a worktree does not wait for a question about something else`() async throws {
        let scene = try scene(), account = try await scene.account(), chat = try await scene.chat(account: account)
        async let usage = scene.ask(.accountUsage(account, refresh: false), on: FakeChatWindow())
        try #require(await scene.until { scene.runtime.clis.first?.lines.contains { $0.contains("rateLimits") } == true })
        async let reading = skills(scene, chat)
        try #require(await scene.until { await ChatProfiles.forService(scene.service).askedFolders == [scene.folder.path] })
        let leaving = ChatGauge.Place(worktree: nil, folder: scene.folder.path)
        #expect(await scene.desk.startLeaving(leaving) { _ in false })
        #expect(try await reading.problem == .failed)
        #expect(scene.runtime.clis.count == 1 && scene.runtime.clis.allSatisfy { !$0.hasEnded })
        scene.desk.endLeaving(leaving)
        await scene.desk.end()
        _ = try await usage
    }

    @Test func `Claude Code tells of its commands also when it opens`() async throws {
        let scene = try scene(), chat = try await scene.chat(.claudeCode)
        scene.runtime.behave { $0.commands = #"{"commands":[{"name":"deploy","description":"Goes out","argumentHint":""}]}"# }
        try await scene.send("Hello", to: chat)
        #expect(try await scene.until { try await skills(scene, chat).skills.map(\.invocation) == ["/deploy"] })
    }

    @Test func `Antigravity tells of them only once it is open`() async throws {
        let scene = try scene(), chat = try await scene.chat(.antigravity)
        #expect(try await skills(scene, chat) == .init(freshness: .unavailable, problem: .notReadYet))
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.say(#"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"plan","description":"Plans"}]}}}"#)
        #expect(try await scene.until { try await skills(scene, chat).skills.map(\.invocation) == ["/plan"] })
        #expect(scene.runtime.clis.count == 1)
    }

    // MARK: Attachments

    @Test func `an image goes from the copy of Nexo, and nothing else goes`() async throws {
        let scene = try scene(), chat = try await scene.chat(), claude = try await scene.chat(.claudeCode)
        let image = scene.base.appending(path: "image.png")
        try Data([1, 2, 3]).write(to: image)
        func attach(_ chat: ChatDTO.Reference, _ type: String = "image/png") async throws -> ChatDTO.Attachment {
            let reply = try await scene.ask(.attachFile(chat, path: image.path, mediaType: type))
            guard case .attached(let copy) = reply else { throw ChatScene.Unexpected(reply: reply) }
            return copy
        }
        #expect(try await scene.snapshot(chat).capabilities.takesAttachments)
        let copy = try await attach(chat), other = try await attach(claude), text = try await attach(chat, "text/plain")
        #expect(try await scene.ask(.send(chat, .init(text: "Look", attachments: [text]))) == .refused(.attachmentUnsupported))
        // What the person does to the file later is not of the message.
        try Data([9, 9, 9]).write(to: image)
        guard case .sent = try await scene.ask(.send(chat, .init(text: "Look", attachments: [copy]))) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.last?.prompts == ["Look"] })
        let codex = try #require(scene.runtime.clis.last?.lines.last)
        #expect(codex.contains(#""type":"localImage""#) && codex.contains(copy.id.uuidString.lowercased()) && !codex.contains(image.path))
        guard case .sent = try await scene.ask(.send(claude, .init(text: "Look", attachments: [other]))) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.runtime.clis.last?.lines.last?.contains(#""data":"AQID""#) == true })

        // An image is itself a message; it must not need a second, artificial sentence.
        let imageOnly = try await scene.chat()
        let imageOnlyCopy = try await attach(imageOnly)
        guard case .sent = try await scene.ask(.send(imageOnly, .init(text: "", attachments: [imageOnlyCopy]))) else {
            return #expect(Bool(false))
        }
    }

    @Test func `a copy that is gone stops the message`() async throws {
        let scene = try scene(), chat = try await scene.chat(), image = scene.base.appending(path: "image.png")
        try Data([1, 2, 3]).write(to: image)
        guard case .attached(let copy) = try await scene.ask(.attachFile(chat, path: image.path, mediaType: "image/png")) else {
            return #expect(Bool(false))
        }
        let folder = scene.url(chat, "attachments"), file = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first)
        try FileManager.default.removeItem(at: folder.appending(path: file))
        try FileManager.default.createSymbolicLink(at: folder.appending(path: file), withDestinationURL: image)
        #expect(try await scene.ask(.send(chat, .init(text: "Look", attachments: [copy]))) == .refused(.fileUnavailable))
        #expect(try scene.runtime.clis.isEmpty && scene.saved(chat).turns.isEmpty)
    }

    /// The files under a folder that have the value of a variable.
    private func leaks(in folder: URL) throws -> [String] {
        let files = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        return files.compactMap { $0 as? URL }.filter { url in
            (try? Data(contentsOf: url))?.range(of: Data(Self.fakeValue.utf8)) != nil
        }.map(\.lastPathComponent)
    }
}
