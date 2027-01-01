import Foundation
@testable import NexoChat
import Testing

@Suite struct ChatSessionServersTests {
    private static let all = Set(ChatMCPServer.Transport.Kind.allCases)

    private func stdio(_ name: String = "files", _ program: String = "/opt/files", variables: [String] = ["FILES_TOKEN"]) throws -> ChatMCPServer {
        try ChatMCPServer(
            name: name, scope: .everywhere, transport: .stdio(program: program, arguments: ["--root", "a b"]), environment: variables,
            providers: [.claudeCode, .codex, .antigravity], isEnabled: true
        )
    }

    private func http(_ headers: [(String, String)], isSSE: Bool = false) throws -> ChatMCPServer {
        let headers = try headers.map { try ChatMCPServer.Header(name: $0.0, value: $0.1) }, url = "https://mcp.example.com/v1"
        return try ChatMCPServer(
            name: "issues", scope: .everywhere, transport: isSSE ? .sse(url: url, headers: headers) : .http(url: url, headers: headers),
            providers: [.claudeCode, .codex], isEnabled: true
        )
    }

    private func adapter(_ provider: ChatProvider, _ servers: ChatSessionServers, isolates: Bool = true, images: Bool = false) -> ChatAdapter {
        ChatAdapter(
            chatID: sampleChat, provider: provider, version: "1.0.0", accountID: "sample", evidence: ChatControlEvidence(
                provider: provider, version: "1.0.0", accountID: "sample", permissionReplies: true, permissionModes: [.ask],
                isolatesServers: isolates, images: images
            ), servers: servers
        )
    }

    private func object(_ data: Data) throws -> WireObject { try Wire.decode(data) }

    // MARK: Claude Code

    @Test func `Claude Code gets only the servers of the chat, and the variables by their names`() throws {
        let servers = try ChatSessionServers([stdio(), http([("Authorization", "Bearer ${ISSUES_TOKEN}")])], for: .claudeCode)
        let arguments = servers.claudeArguments
        #expect(arguments.first == "--strict-mcp-config" && arguments.contains(#"{"disableAllHooks":true}"#))
        let config = try object(Data(try #require(arguments.firstIndex(of: "--mcp-config").map { arguments[$0 + 1] }).utf8))
        let found = try #require(config["mcpServers"] as? [String: WireObject])
        #expect(Set(found.keys) == ["files", "issues"])
        #expect(found["files"]?["env"] as? [String: String] == ["FILES_TOKEN": "${FILES_TOKEN}"])
        #expect(found["files"]?["args"] as? [String] == ["--root", "a b"])
        #expect(found["issues"]?["headers"] as? [String: String] == ["Authorization": "Bearer ${ISSUES_TOKEN}"])
    }

    @Test func `without any server the ones of the project stay out too`() {
        #expect(ChatSessionServers.none.claudeArguments == [
            "--strict-mcp-config", "--mcp-config", #"{"mcpServers":{}}"#, "--settings", #"{"disableAllHooks":true}"#,
        ])
        #expect(ChatSessionServers.codexArguments == ["-c", "features.hooks=false", "-c", "features.plugins=false", "-c", "features.apps=false"])
    }

    // MARK: Codex

    private func openCodex(_ servers: ChatSessionServers, configured: String) throws -> (ChatAdapter, ChatExchange) {
        var adapter = adapter(.codex, servers)
        _ = try adapter.apply(.applySelection(ChatSelection()))
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        let asked = try adapter.read(#"{"id":1,"result":{"userAgent":"codex/1.0.0"}}"#)
        let question = try object(try #require(asked.writes.last))
        #expect(question["method"] as? String == "config/read" && (question["params"] as? WireObject)?["cwd"] as? String == sampleFolder)
        let exchange = try adapter.read(#"{"id":2,\#(configured)}"#)
        return (adapter, exchange)
    }

    @Test func `Codex opens with the servers of the configuration off`() throws {
        let servers = try ChatSessionServers([
            stdio(), http([("Authorization", "Bearer ${ISSUES_TOKEN}"), ("X-Region", "${ISSUES_REGION}")]),
        ], for: .codex)
        let (_, exchange) = try openCodex(servers, configured: #""result":{"config":{"mcp_servers":{"project-one":{"command":"/x","env":{"KEY":"sample-value"}}}}}"#)
        let open = try object(try #require(exchange.writes.first)), params = open["params"] as? WireObject
        #expect(open["method"] as? String == "thread/start")
        let config = try #require((params?["config"] as? WireObject)?["mcp_servers"] as? [String: WireObject])
        #expect(config["project-one"]?.count == 1 && Wire.flag(config["project-one"]?["enabled"]) == false)
        #expect(config["files"]?["env_vars"] as? [String] == ["FILES_TOKEN"] && config["files"]?["command"] as? String == "/opt/files")
        #expect(config["issues"]?["bearer_token_env_var"] as? String == "ISSUES_TOKEN")
        #expect(config["issues"]?["env_http_headers"] as? [String: String] == ["X-Region": "ISSUES_REGION"])
        #expect(!String(decoding: exchange.writes[0], as: UTF8.self).contains("sample-value"))
    }

    @Test(arguments: [
        #""error":{"code":-32601,"message":"x"}"#, #""result":{}"#, #""result":{"config":{"mcp_servers":[]}}"#,
        #""result":{"config":{"mcp_servers":{"files":{"command":"/x"}}}}"#,
    ])
    func `nothing opens when nobody knows what would run`(_ configured: String) throws {
        let (adapter, exchange) = try openCodex(try ChatSessionServers([stdio()], for: .codex), configured: configured)
        #expect(exchange.writes.isEmpty && exchange.events.contains(.sessionRejected))
        #expect(adapter.serverNamesTaken == (configured.contains("files") ? ["files"] : []))
    }

    // MARK: Antigravity

    @Test func `Antigravity does not open without the proof that the others stay out`() throws {
        #expect(!adapter(.antigravity, .none, isolates: false).canOpenControlledSession)
        #expect(adapter(.antigravity, .none).canOpenControlledSession)
        #expect(adapter(.claudeCode, .none, isolates: false).canOpenControlledSession)
    }

    @Test func `Antigravity gets what has no variable, and only if it says that it takes it`() throws {
        func open(_ servers: [ChatMCPServer], _ capabilities: String) throws -> ChatExchange {
            var adapter = adapter(.antigravity, try ChatSessionServers(servers, for: .antigravity))
            _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
            return try adapter.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{\#(capabilities)}}}"#)
        }
        let file = try stdio(variables: []), remote = try http([])
        let opened = try open([file, remote], #""mcpCapabilities":{"http":true}"#)
        let given = (try object(try #require(opened.writes.first))["params"] as? WireObject)?["mcpServers"] as? [WireObject]
        #expect(given?.compactMap { $0["name"] as? String } == ["files", "issues"] && given?[1]["type"] as? String == "http")
        #expect(try open([remote], "").events.contains(.sessionRejected))
    }

    // MARK: What each one takes

    @Test func `what a CLI cannot take without a value in the open is refused`() throws {
        func problem(_ server: ChatMCPServer, _ provider: ChatProvider, _ proven: Set<ChatMCPServer.Transport.Kind> = Self.all) -> ChatSessionServers.Problem? {
            ChatSessionServers.problem(of: server, for: provider, proven: proven)
        }
        #expect(try problem(stdio(), .claudeCode) == nil && problem(stdio(), .claudeCode, []) == .unproven)
        #expect(try problem(http([("Authorization", "Basic ${A}")]), .codex) == .unsupported)
        #expect(try problem(http([("X-Key", "Bearer ${A}")]), .codex) == .unsupported)
        #expect(try problem(http([], isSSE: true), .codex) == .unsupported)
        #expect(try problem(stdio(), .antigravity) == .unsupported)
        #expect(try problem(stdio(variables: []), .antigravity) == nil)
        #expect(try problem(stdio("files", "files", variables: []), .antigravity) == .programPath)
        #expect(throws: ChatError.unsupported) { try ChatSessionServers([stdio()], for: .antigravity) }
        #expect(throws: ChatError.limitExceeded) { try ChatSessionServers((0..<33).map { try stdio("s\($0)") }, for: .claudeCode) }
    }

    @Test func `the same servers in another order are the same`() throws {
        let one = try stdio("a"), other = try stdio("b")
        #expect(try ChatSessionServers([one, other], for: .codex) == ChatSessionServers([other, one], for: .codex))
    }

    // MARK: Attachments

    @Test func `an image goes with the message only where it was proven`() throws {
        let image = ChatAttachmentContent(mediaType: "image/png", file: URL(filePath: "/nexo/a.png"), data: Data([1, 2, 3]))
        func sent(_ images: Bool, _ content: ChatAttachmentContent) throws -> WireObject {
            var adapter = adapter(.claudeCode, .none, images: images)
            #expect(adapter.capabilities.imageAttachments == images)
            _ = try adapter.apply(.applySelection(ChatSelection()))
            var exchange = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: true))
            for payload in ["{}", #"{"applied":{"permissionMode":"default","model":"sample-model","effort":null}}"#] {
                let request = try object(try #require(exchange.writes.first)), id = try #require(request["request_id"] as? String)
                exchange = try adapter.read(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(payload)}}"#)
            }
            let turn = ChatTurn(chatID: sampleChat, userMessageID: UUID())
            return try object(try #require(try adapter.apply(.send(turn: turn, text: "Look", attachments: [content])).writes.first))
        }
        let blocks = (try sent(true, image)["message"] as? WireObject)?["content"] as? [WireObject]
        #expect(blocks?.count == 2 && (blocks?[1]["source"] as? [String: String])?["data"] == "AQID")
        #expect(throws: ChatError.unsupported) { try sent(false, image) }
        #expect(throws: ChatError.unsupported) { try sent(true, .init(mediaType: "application/pdf", file: image.file, data: image.data)) }
        let huge = Data(count: ChatAttachmentContent.maximumBytes + 1)
        #expect(throws: ChatError.limitExceeded) { try sent(true, .init(mediaType: "image/png", file: image.file, data: huge)) }
    }

    @Test func `an attachment may be sent without text`() throws {
        let image = ChatAttachmentContent(mediaType: "image/png", file: URL(filePath: "/nexo/a.png"), data: Data([1, 2, 3]))
        var adapter = adapter(.claudeCode, .none, images: true)
        _ = try adapter.apply(.applySelection(ChatSelection()))
        var exchange = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: true))
        for payload in ["{}", #"{"applied":{"permissionMode":"default","model":"sample-model","effort":null}}"#] {
            let request = try object(try #require(exchange.writes.first)), id = try #require(request["request_id"] as? String)
            exchange = try adapter.read(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(payload)}}"#)
        }
        let sent = try adapter.apply(.send(turn: ChatTurn(chatID: sampleChat, userMessageID: UUID()), text: "", attachments: [image]))
        let line = try #require(sent.writes.first)
        let payload = try object(line)
        let message = try #require(payload["message"] as? WireObject)
        let content = try #require(message["content"] as? [WireObject])
        #expect(content.count == 1 && content[0]["type"] as? String == "image")
    }
}
