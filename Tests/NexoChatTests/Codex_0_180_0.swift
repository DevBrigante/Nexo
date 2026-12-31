import Foundation
import NexoChat
import Testing

/// Synthetic examples from the Codex 0.180.0 app-server schema.
@Suite struct Codex_0_180_0 {
    static let startReply = #"{"id":3,"result":{"turn":{"id":"t-1","status":"inProgress","items":[]}}}"#
    static let itemStarted = #"{"method":"item/started","params":{"threadId":"thread-1","turnId":"t-1","startedAtMs":1,"item":{"id":"m-1","type":"agentMessage","text":""}}}"#
    static let itemCompleted = #"{"method":"item/completed","params":{"threadId":"thread-1","turnId":"t-1","completedAtMs":2,"item":{"id":"m-1","type":"agentMessage","text":"Blue circle."}}}"#

    static func delta(_ text: String, item: String = "m-1") -> String {
        #"{"method":"item/agentMessage/delta","params":{"threadId":"thread-1","turnId":"t-1","itemId":"\#(item)","delta":"\#(text)"}}"#
    }

    static func completed(_ status: String = "completed", thread: String = "thread-1", turn: String = "t-1") -> String {
        #"{"method":"turn/completed","params":{"threadId":"\#(thread)","turn":{"id":"\#(turn)","items":[],"status":"\#(status)"}}}"#
    }

    static func ready() throws -> ChatAdapter {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .codex)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        _ = try adapter.read(#"{"id":1,"result":{"userAgent":"codex/0.180.0"}}"#)
        _ = try adapter.read(#"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#)
        return adapter
    }

    @Test func handshakeResumeAndPromptUseStdioSchema() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .codex)
        let opening = try adapter.apply(.open(cwd: sampleFolder, sessionID: "thread-1", resume: true)).onlyWrite()
        #expect(opening["method"] as? String == "initialize")
        #expect(opening["jsonrpc"] == nil)
        let params = try #require(opening["params"] as? [String: Any])
        #expect((params["capabilities"] as? [String: Bool])?["experimentalApi"] == false)
        #expect(try adapter.read(#"{"id":"1","result":{"userAgent":"wrong ID type"}}"#).writes.isEmpty)
        let response = try adapter.read(#"{"id":1,"result":{"userAgent":"codex/0.180.0"}}"#)
        #expect(response.writes.count == 2)
        let first = try #require(try JSONSerialization.jsonObject(with: response.writes[0]) as? [String: Any])
        let second = try #require(try JSONSerialization.jsonObject(with: response.writes[1]) as? [String: Any])
        #expect(first["method"] as? String == "initialized")
        #expect(second["method"] as? String == "thread/resume")
        #expect((second["params"] as? [String: Any])?["excludeTurns"] as? Bool == true)
        #expect(throws: ChatError.malformedLine) { try adapter.read(#"{"id":2,"result":{"thread":{"id":"foreign"}}}"#) }
        #expect(try adapter.read(#"{"id":2,"result":{"thread":{"id":"thread-1"}}}"#).events == [.sessionOpened(nativeID: "thread-1")])
        let send = try adapter.apply(.send(turn: sampleTurn(), text: "A\nB")).onlyWrite()
        let sendParams = try #require(send["params"] as? [String: Any])
        #expect(send["method"] as? String == "turn/start")
        #expect(sendParams["clientUserMessageId"] as? String == sampleMessage.uuidString.lowercased())
        let input = try #require((sendParams["input"] as? [[String: Any]])?.first)
        #expect(input["text"] as? String == "A\nB")
        #expect((input["text_elements"] as? [String]) == [])
    }

    @Test func bindsEarlyEventsToTheStartResponseAndDeduplicatesSnapshot() throws {
        var adapter = try Self.ready()
        let turn = sampleTurn()
        #expect(try adapter.apply(.send(turn: turn, text: "What shape?")).states == [.submitted])
        #expect(try adapter.read(Self.completed(turn: "foreign-turn")).events.isEmpty)
        #expect(try adapter.read(Self.itemStarted).events.isEmpty)
        #expect(try adapter.read(Self.delta("Blue")).events.isEmpty)
        let accepted = try adapter.read(Self.startReply)
        #expect(accepted.states == [.accepted, .running])
        let event = try #require(accepted.events.last)
        guard case .messageDelta(let turnID, let messageID, _, let text) = event else {
            Issue.record("Expected a delta")
            return
        }
        #expect(turnID == turn.id)
        #expect(text == "Blue")
        let finished = try adapter.read(Self.itemCompleted)
        #expect(finished.messages.first?.id == messageID)
        #expect(finished.messages.first?.text == "Blue circle.")
        #expect(try adapter.read(Self.itemCompleted).events.isEmpty)
        #expect(try adapter.read(Self.delta(" late")).events.isEmpty)
        #expect(try adapter.read(Self.completed(thread: "other-thread")).events.isEmpty)
        #expect(try adapter.read(Self.completed()).states == [.completed])
    }

    @Test func rejectsUnknownDeltaAndKeepsOldCompletionOutOfNextTurn() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "First"))
        _ = try adapter.read(Self.startReply)
        #expect(try adapter.read(Self.delta("out of order", item: "missing")).events.isEmpty)
        #expect(try adapter.read(Self.completed()).states == [.completed])
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.send(turn: sampleTurn(), text: "Duplicate")) }
        _ = try adapter.apply(.send(turn: sampleTurn(messageID: UUID()), text: "Second"))
        #expect(try adapter.read(Self.completed()).events.isEmpty)
        #expect(try adapter.read(Self.startReply).events.isEmpty)
        #expect(throws: ChatError.malformedLine) {
            try adapter.read(#"{"id":4,"result":{"turn":{"id":"t-1","status":"inProgress","items":[]}}}"#)
        }
        let second = try adapter.read(#"{"id":4,"result":{"turn":{"id":"t-2","status":"inProgress","items":[]}}}"#)
        #expect(second.states == [.accepted, .running])
        #expect(try adapter.read(Self.completed()).events.isEmpty)
        #expect(try adapter.read(Self.completed("failed", turn: "t-2")).states == [.failed])
    }

    @Test func interruptAcknowledgmentDoesNotFinishATurn() throws {
        var adapter = try Self.ready()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "Hello"))
        _ = try adapter.read(Self.startReply)
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.interrupt(turnID: UUID())) }
        let interrupt = try adapter.apply(.interrupt(turnID: turn.id)).onlyWrite()
        #expect(interrupt["method"] as? String == "turn/interrupt")
        #expect((interrupt["params"] as? [String: String]) == ["threadId": "thread-1", "turnId": "t-1"])
        #expect(try adapter.read(#"{"id":4,"result":{}}"#).states.isEmpty)
        #expect(try adapter.read(Self.completed("interrupted")).states == [.interrupted])
    }

    @Test func collaborationUsesTheInstalledSchemaAndKeepsToolPayloadsOut() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        let collab = #"{"method":"item/started","params":{"threadId":"thread-1","turnId":"t-1","item":{"type":"collabAgentToolCall","id":"call-1","senderThreadId":"thread-1","receiverThreadIds":["child-1"],"agentsStates":{},"status":"inProgress","tool":"spawnAgent","prompt":"discard this"}}}"#
        let activity = try #require(try adapter.read(collab).activities.first)
        #expect(activity.kind == .subagent)
        #expect(activity.state == .running)
        #expect(!adapter.capabilities.subagents)
        #expect(try adapter.read(collab.replacingOccurrences(of: "collabAgentToolCall", with: "collabToolCall")).events.isEmpty)
        let command = #"{"method":"item/completed","params":{"threadId":"thread-1","turnId":"t-1","item":{"type":"commandExecution","id":"cmd-1","status":"completed","command":"opaque","aggregatedOutput":"raw output"}}}"#
        let finish = try adapter.read(command)
        #expect(finish.events.count == 1)
        #expect(finish.activities.first?.kind == .command)
        #expect(finish.activities.first?.state == .completed)
        #expect(finish.messages.isEmpty)
    }

    @Test func refusesUnexpectedRequestsAndBindsExplicitDenialsToTheRequest() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        let first = #"{"id":"approval-1","method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd-1","command":"opaque"}}"#
        let requested = try adapter.read(first)
        let permission = try #require(requested.permissions.first)
        #expect(requested.writes.isEmpty)
        #expect(permission.kind == .command)
        #expect(try adapter.read(first).events.isEmpty)
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.denyPermission(id: UUID())) }
        let answer = try adapter.apply(.denyPermission(id: permission.id)).onlyWrite()
        #expect(answer["id"] as? String == "approval-1")
        #expect(answer["result"] as? [String: String] == ["decision": "decline"])
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.denyPermission(id: permission.id)) }
        let outside = try adapter.read(#"{"id":41,"method":"mcpServer/elicitation/request","params":{"threadId":"other","turnId":"t-1"}}"#).onlyWrite()
        #expect(outside["id"] as? Int == 41)
        #expect(outside["result"] as? [String: String] == ["action": "decline"])
        #expect(try adapter.read(#"{"method":"optional/event","params":{}}"#).writes.isEmpty)
        let unsupported = try adapter.read(#"{"id":9,"method":"optional/request","params":{}}"#).onlyWrite()
        #expect((unsupported["error"] as? [String: Any])?["code"] as? Int == -32601)
    }

    @Test func probesBoundedHistoryOnlyByExactClientMessageID() throws {
        var adapter = try Self.ready()
        let wire = try adapter.apply(.probeTurn(userMessageID: sampleMessage)).onlyWrite()
        #expect(wire["method"] as? String == "thread/turns/list")
        let history = #"{"id":3,"result":{"data":[{"id":"t-1","status":"failed","items":[{"id":"u-1","type":"userMessage","clientId":"\#(sampleMessage.uuidString)","content":[{"type":"text","text":"private sample"}]}]}]}}"#
        #expect(try adapter.read(history).events == [.historyMatch(userMessageID: sampleMessage, state: .failed)])
        let different = UUID()
        _ = try adapter.apply(.probeTurn(userMessageID: different))
        #expect(try adapter.read(history.replacingOccurrences(of: #""id":3"#, with: #""id":4"#)).events ==
            [.historyMatch(userMessageID: different, state: nil)])
    }

    @Test func queuesEarlyPermissionsAndResolvesOnlyOnTheMatchingNotification() throws {
        var adapter = try Self.ready()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "Hello"))
        let early = #"{"id":"approval-1","method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd-1","command":"example --check","cwd":"\#(sampleFolder)"}}"#
        let deferred = try adapter.read(early)
        #expect(deferred.writes.isEmpty && deferred.events.isEmpty)
        #expect(try adapter.read(early).events.isEmpty)
        let scope = try adapter.read(Self.startReply)
        let permission = try #require(scope.permissions.first)
        #expect(permission.turnID == turn.id)
        #expect(permission.details.command == "example --check")
        #expect(permission.details.workingDirectory == sampleFolder)
        #expect(permission.details.options.map(\.kind) == [.rejectOnce, .allowOnce, .cancel])
        let denial = try adapter.apply(.denyPermission(id: permission.id))
        #expect(denial.events == [.permissionResponseSent(id: permission.id)])
        #expect(denial.writes.count == 1)
        let resolved = #"{"method":"serverRequest/resolved","params":{"requestId":"approval-1","threadId":"thread-1"}}"#
        #expect(try adapter.read(resolved.replacingOccurrences(of: "thread-1", with: "another")).events.isEmpty)
        #expect(try adapter.read(resolved).events == [.permissionResolved(id: permission.id, outcome: .confirmed)])
        #expect(try adapter.read(resolved).events.isEmpty)
    }

    @Test func observesCancellationBeforeAnsweringAnEarlyPermission() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        let ask = #"{"id":7,"method":"item/fileChange/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"edit","reason":"Update a sample"}}"#
        #expect(try adapter.read(ask).writes.isEmpty)
        #expect(try adapter.read(#"{"method":"serverRequest/resolved","params":{"requestId":7,"threadId":"thread-1"}}"#).events.isEmpty)
        let scope = try adapter.read(Self.startReply)
        let permission = try #require(scope.permissions.first)
        #expect(permission.details.changeSummary == "Update a sample")
        #expect(scope.events.contains(.permissionResolved(id: permission.id, outcome: .cancelled)))
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.denyPermission(id: permission.id)) }
    }

    @Test func queuedTerminalAndPermissionSurviveAFullEarlyOutputQueue() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.itemStarted)
        let ignored = String(repeating: "x", count: 17 << 10)
        let delta = Self.delta("x").replacingOccurrences(of: #""delta":"x""#, with: #""delta":"x","ignored":"\#(ignored)""#)
        for _ in 0..<520 {
            _ = try adapter.read(delta)
        }
        let ask = #"{"id":7,"method":"item/fileChange/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"edit"}}"#
        #expect(try adapter.read(ask).writes.isEmpty)
        #expect(try adapter.read(Self.completed()).events.isEmpty)
        let bound = try adapter.read(Self.startReply)
        #expect(bound.permissions.count == 1)
        #expect(bound.states == [.accepted, .running, .completed])
    }

    @Test func historyErrorAndOversizeEndTheProbeAndAllowSending() throws {
        var adapter = try Self.ready()
        let query = try adapter.apply(.probeTurn(userMessageID: sampleMessage)).onlyWrite()
        #expect((query["params"] as? [String: Any])?["limit"] as? Int == 1)
        let page = #"{"id":3,"result":{"data":[{"id":"t-history","status":"completed","items":[]}],"nextCursor":"older"}}"#
        let follow = try adapter.read(page).onlyWrite()
        #expect((follow["params"] as? [String: Any])?["cursor"] as? String == "older")
        #expect(try adapter.read(#"{"id":4,"error":{"code":-32603,"message":"opaque"}}"#).events ==
            [.historyMatch(userMessageID: sampleMessage, state: nil)])
        _ = try adapter.apply(.probeTurn(userMessageID: sampleMessage))
        #expect(adapter.discardOversizedLine().events ==
            [.oversizedLineDiscarded, .historyMatch(userMessageID: sampleMessage, state: nil)])
        #expect(try adapter.read(#"{"id":5,"result":{"data":[]}}"#).events.isEmpty)
        _ = try adapter.apply(.probeTurn(userMessageID: sampleMessage))
        #expect(try adapter.read(#"{"id":6,"result":{"truncated"#).events ==
            [.historyMatch(userMessageID: sampleMessage, state: nil)])
        #expect(try adapter.apply(.send(turn: sampleTurn(), text: "Hello")).states == [.submitted])
    }

    @Test func unfinishedActivitiesEndWithTheTurnOrBecomeUnknownOnLoss() throws {
        let start = #"{"method":"item/started","params":{"threadId":"thread-1","turnId":"t-1","item":{"type":"commandExecution","id":"cmd-1","status":"inProgress"}}}"#
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        let activity = try #require(try adapter.read(start).activities.first)
        let ended = try adapter.read(Self.completed())
        #expect(ended.activities.first?.state == .completed)
        #expect(ended.activities.first?.id == activity.id)
        _ = try adapter.apply(.send(turn: sampleTurn(messageID: UUID()), text: "Again"))
        _ = try adapter.read(#"{"id":4,"result":{"turn":{"id":"t-2","status":"inProgress","items":[]}}}"#)
        _ = try adapter.read(start.replacingOccurrences(of: "t-1", with: "t-2"))
        let lost = try adapter.disconnect()
        #expect(lost.activities.first?.state == .unknown)
        #expect(lost.turns.first?.failureReason == .processExited)
    }

    @Test func failedTurnUsesTypedProviderReasonWithoutRawDiagnostic() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        let failed = #"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"t-1","status":"failed","error":{"message":"opaque secret-like diagnostic","codexErrorInfo":"unauthorized"},"items":[]}}}"#
        let result = try adapter.read(failed)
        #expect(result.states == [.failed])
        #expect(result.turns.first?.failureReason == .authentication)
        #expect(result.events.count == 1)
    }

    @Test func resolvedPermissionsDoNotExhaustTurnOrConnectionCapacity() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        for id in 1...4_097 {
            let request = #"{"id":\#(id),"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd","command":"example","cwd":"/workspace/sample"}}"#
            let asked = try #require(try adapter.read(request).permissions.first)
            #expect(asked.details.isIncomplete == false)
            let sent = try adapter.apply(.denyPermission(id: asked.id))
            #expect(sent.events == [.permissionResponseSent(id: asked.id)])
            let ack = #"{"method":"serverRequest/resolved","params":{"requestId":\#(id),"threadId":"thread-1"}}"#
            #expect(try adapter.read(ack).events == [.permissionResolved(id: asked.id, outcome: .confirmed)])
        }
        let duplicate = #"{"id":4097,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd"}}"#
        #expect(try adapter.read(duplicate).events.isEmpty)
        #expect(try adapter.read(Self.completed()).states == [.completed])
    }

    @Test func refusesPermissionOverflowOnTheWireAndRecoversCapacity() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        func request(_ id: Int) -> String {
            #"{"id":\#(id),"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd"}}"#
        }
        for id in 1...512 {
            #expect(try adapter.read(request(id)).permissions.count == 1)
        }
        let overflow = try adapter.read(request(513)).onlyWrite()
        #expect(overflow["id"] as? Int == 513)
        #expect((overflow["result"] as? [String: String])?["decision"] == "decline")
        let resolution = #"{"method":"serverRequest/resolved","params":{"requestId":1,"threadId":"thread-1"}}"#
        #expect(try adapter.read(resolution).events.count == 1)
        #expect(try adapter.read(request(514)).permissions.count == 1)
    }

    @Test func completedShortMessagesAndActivitiesKeepTheirReplayIdentityBeyond512() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        for id in 1...513 {
            let text = Self.itemCompleted.replacingOccurrences(of: "m-1", with: "m-\(id)")
            #expect(try adapter.read(text).messages.first?.text == "Blue circle.")
            let activity = #"{"method":"item/completed","params":{"threadId":"thread-1","turnId":"t-1","item":{"id":"cmd-\#(id)","type":"commandExecution","status":"completed"}}}"#
            #expect(try adapter.read(activity).activities.first?.state == .completed)
        }
        #expect(try adapter.read(Self.itemCompleted).events.isEmpty)
        #expect(try adapter.read(Self.completed()).states == [.completed])
    }

    @Test func onlyFullyDescribedCodexCommandsAreComplete() throws {
        var adapter = try Self.ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(Self.startReply)
        func request(_ id: Int, method: String = "item/commandExecution/requestApproval", extra: String = "") throws
            -> ChatPermissionRequest {
            let command = #"{"id":\#(id),"method":"\#(method)","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd","command":"example","cwd":"/workspace/sample","toolName":"Shell"\#(extra)}}"#
            return try #require(try adapter.read(command).permissions.first)
        }
        let plain = try request(20)
        #expect(plain.details.toolName == "Shell")
        #expect(!plain.details.isIncomplete)
        #expect(try request(21, extra: #","networkApprovalContext":{"host":"example.invalid","protocol":"https"}"#).details.isIncomplete)
        #expect(try request(22, extra: #","kind":"writeStdin""#).details.isIncomplete)
        #expect(try request(23, method: "item/permissions/requestApproval").details.isIncomplete)
        #expect(try request(24, method: "mcpServer/elicitation/request").details.isIncomplete)
        #expect(try request(25, extra: #","environmentId":"other-workspace""#).details.isIncomplete)
        let noDirectory = #"{"id":26,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t-1","itemId":"cmd","command":"example"}}"#
        #expect(try adapter.read(noDirectory).permissions.first?.details.isIncomplete == true)
    }
}
