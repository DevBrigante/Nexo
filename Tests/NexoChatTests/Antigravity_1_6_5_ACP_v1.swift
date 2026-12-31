import Foundation
import NexoChat
import Testing

/// Synthetic examples from ACP v1 for Antigravity 1.6.5.
@Suite struct Antigravity_1_6_5_ACP_v1 {
    private func ready() throws -> ChatAdapter {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .antigravity)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#)
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}"#)
        return adapter
    }

    private func update(_ update: String, session: String = "agy-1") -> String {
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(session)","update":\#(update)}}"#
    }

    @Test func initializesWithMinimalCapabilitiesAndDiscardsHistoryReplay() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .antigravity)
        #expect(!adapter.capabilities.resume)
        let initRequest = try adapter.apply(.open(cwd: sampleFolder, sessionID: "agy-1", resume: true)).onlyWrite()
        #expect(initRequest["jsonrpc"] as? String == "2.0")
        #expect(initRequest["method"] as? String == "initialize")
        let initParams = try #require(initRequest["params"] as? [String: Any])
        #expect(initParams["protocolVersion"] as? Int == 1)
        #expect((initParams["clientCapabilities"] as? [String: Any])?.isEmpty == true)
        let response = try adapter.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"embeddedContext":true}}}}"#).onlyWrite()
        #expect(response["method"] as? String == "session/load")
        #expect((response["params"] as? [String: Any])?["sessionId"] as? String == "agy-1")
        #expect(adapter.capabilities.resume)
        #expect(!adapter.capabilities.imageAttachments)
        #expect(!adapter.capabilities.fileAttachments)
        let replay = update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Old answer"}}"#)
        #expect(try adapter.read(replay).events.isEmpty)
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":2,"result":{}}"#).events == [.sessionOpened(nativeID: "agy-1")])
        #expect(try adapter.read(replay).events.isEmpty)
    }

    @Test func longSessionLoadReplayIsDiscardedBeforeLivePrompt() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .antigravity)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: "agy-1", resume: true))
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}"#)
        let replay = update(#"{"sessionUpdate":"tool_call_update","toolCallId":"older","status":"completed","rawOutput":"opaque"}"#)
        for _ in 0..<8_500 {
            #expect(try adapter.read(replay).events.isEmpty)
        }
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":2,"result":{}}"#).events == [.sessionOpened(nativeID: "agy-1")])
        #expect(try adapter.apply(.send(turn: sampleTurn(), text: "Hello")).states == [.submitted])
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}"#).states == [.accepted, .completed])
    }

    @Test func explicitACPMessageIDsSeparateChunksEvenWithoutTools() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        func chunk(_ id: String, _ text: String) -> String {
            update(#"{"sessionUpdate":"agent_message_chunk","messageId":"\#(id)","content":{"type":"text","text":"\#(text)"}}"#)
        }
        _ = try adapter.read(chunk("first", "One "))
        let started = try adapter.read(chunk("second", "Two "))
        let first = try #require(started.messages.first)
        #expect(first.text == "One ")
        #expect(try adapter.read(chunk("first", "late")).events.isEmpty)
        _ = try adapter.read(chunk("second", "parts"))
        let cleared = try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}"#)
        let second = try #require(cleared.messages.first)
        #expect(second.id != first.id)
        #expect(second.text == "Two parts")
    }

    @Test func refusesIncompatibleProtocolOrUnavailableSessionLoad() throws {
        var version = ChatAdapter(chatID: sampleChat, provider: .antigravity)
        _ = try version.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        #expect(try version.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2}}"#).events == [.sessionRejected])
        var resume = ChatAdapter(chatID: sampleChat, provider: .antigravity)
        _ = try resume.apply(.open(cwd: sampleFolder, sessionID: "agy-1", resume: true))
        #expect(try resume.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":1}}}"#).events == [.sessionRejected])
    }

    @Test func streamsTextAndTracksToolsWithoutPassingContentOrReplay() throws {
        var adapter = try ready()
        let turn = sampleTurn()
        let wire = try adapter.apply(.send(turn: turn, text: "Hello")).onlyWrite()
        #expect(wire["method"] as? String == "session/prompt")
        #expect((wire["params"] as? [String: Any])?["sessionId"] as? String == "agy-1")
        let delta = #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Blue "}}"#
        #expect(try adapter.read(update(delta, session: "other")).events.isEmpty)
        #expect(try adapter.read(update(delta)).states == [.accepted, .running])
        let outOfOrder = update(#"{"sessionUpdate":"tool_call_update","toolCallId":"tool-1","status":"completed"}"#)
        #expect(try adapter.read(outOfOrder).events.isEmpty)
        let tool = update(#"{"sessionUpdate":"tool_call","toolCallId":"tool-1","kind":"execute","title":"opaque","status":"pending"}"#)
        let starting = try adapter.read(tool)
        let operation = try #require(starting.activities.first)
        #expect(starting.messages.first?.text == "Blue ")
        #expect(operation.kind == .command)
        #expect(operation.state == .pending)
        #expect(try adapter.read(tool).events.isEmpty)
        let toolDone = update(#"{"sessionUpdate":"tool_call_update","toolCallId":"tool-1","status":"completed","rawOutput":"raw output"}"#)
        #expect(try adapter.read(toolDone).activities.first?.id == operation.id)
        #expect(try adapter.read(toolDone).events.isEmpty)
        _ = try adapter.read(update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"circle."}}"#))
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}"#).events.isEmpty)
        let completed = try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}"#)
        #expect(completed.states == [.completed])
        #expect(completed.messages.first?.text == "circle.")
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}"#).events.isEmpty)
        #expect(throws: ChatError.unsupported) { try adapter.apply(.send(turn: sampleTurn(messageID: UUID()), text: "Second")) }
    }

    @Test func mapsCancelledPromptWithoutAdvertisingCancellation() throws {
        var adapter = try ready()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "Hello"))
        #expect(throws: ChatError.unsupported) { try adapter.apply(.interrupt(turnID: turn.id)) }
        #expect(try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}"#).states == [.accepted, .interrupted])
    }

    @Test func deniesByOneTimeOptionAndCancelsWhenThereIsNoUnambiguousRefusal() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        let prompt = #"{"jsonrpc":"2.0","id":5,"method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"activity","kind":"edit"},"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}}"#
        let exchange = try adapter.read(prompt)
        #expect(exchange.writes.isEmpty)
        let request = try #require(exchange.permissions.first)
        #expect(request.kind == .fileEdit)
        let response = try adapter.apply(.denyPermission(id: request.id)).onlyWrite()
        #expect(response["id"] as? Int == 5)
        #expect(response["jsonrpc"] as? String == "2.0")
        #expect((response["result"] as? [String: [String: String]])?["outcome"] == ["outcome": "selected", "optionId": "no"])
        let duplicate = prompt
            .replacingOccurrences(of: #""id":5"#, with: #""id":6"#)
            .replacingOccurrences(of: #""optionId":"yes""#, with: #""optionId":"no""#)
        let ambiguous = try #require(try adapter.read(duplicate).permissions.first)
        let canceled = try adapter.apply(.denyPermission(id: ambiguous.id)).onlyWrite()
        #expect((canceled["result"] as? [String: [String: String]])?["outcome"] == ["outcome": "cancelled"])
    }

    @Test func refusesUnexpectedClientToolsAndClearsPendingPermissionOnCompletion() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        let tool = try adapter.read(#"{"jsonrpc":"2.0","id":"outside","method":"fs/read_text_file","params":{"path":"opaque"}}"#).onlyWrite()
        #expect(tool["id"] as? String == "outside")
        #expect((tool["error"] as? [String: Any])?["code"] as? Int == -32601)
        let prompt = #"{"jsonrpc":"2.0","id":5,"method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"activity"},"options":[]}}"#
        let permission = try #require(try adapter.read(prompt).permissions.first)
        let finished = try adapter.read(#"{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}"#)
        #expect(finished.events.contains(.permissionResolved(id: permission.id, outcome: .cancelled)))
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.denyPermission(id: permission.id)) }
    }

    @Test func otherACPToolWithRawInputIsIncompleteEvenWithCommandAndDirectory() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        func request(_ id: Int, kind: String, extraInput: String = "") throws -> ChatPermissionRequest.Details {
            let prompt = #"{"jsonrpc":"2.0","id":\#(id),"method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"tool-1","toolName":"Shell","kind":"\#(kind)","title":"Sample command","rawInput":{"command":"example","cwd":"/workspace/sample"\#(extraInput)}},"options":[{"optionId":"no","kind":"reject_once","name":"Decline"}]}}"#
            return try #require(try adapter.read(prompt).permissions.first).details
        }
        let plain = try request(300, kind: "execute")
        #expect(!plain.isIncomplete)
        #expect(plain.toolName == "Shell")
        #expect(try request(301, kind: "other").isIncomplete)
        #expect(try request(302, kind: "execute", extraInput: #","timeout":2000"#).isIncomplete)
    }
}
