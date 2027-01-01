import Foundation
import NexoChat
import Testing

/// Synthetic examples from the documented stream-json envelopes used by Claude Code 2.1.358.
@Suite struct Claude_2_1_358 {
    private func ready() throws -> ChatAdapter {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .claudeCode)
        let open = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: false))
        #expect(open.writes.isEmpty)
        let initFrame = #"{"type":"system","subtype":"init","session_id":"\#(claudeSession)"}"#
        #expect(try adapter.read(initFrame).events == [.sessionOpened(nativeID: claudeSession)])
        return adapter
    }

    private func receipt(_ messageID: UUID = sampleMessage) -> String {
        #"{"type":"user","session_id":"\#(claudeSession)","uuid":"\#(messageID.uuidString.lowercased())","isReplay":true,"parent_tool_use_id":null,"message":{"role":"user","content":"Hello"}}"#
    }

    private func stream(_ event: String, uuid: String) -> String {
        #"{"type":"stream_event","session_id":"\#(claudeSession)","uuid":"\#(uuid)","parent_tool_use_id":null,"event":\#(event)}"#
    }

    private func result(_ subtype: String = "success") -> String {
        #"{"type":"result","session_id":"\#(claudeSession)","uuid":"result-1","subtype":"\#(subtype)","is_error":false,"result":"This duplicates the assistant envelope."}"#
    }

    @Test func sendsTheClientUUIDAndWaitsForItsEcho() throws {
        var adapter = try ready()
        let turn = sampleTurn()
        let submission = try adapter.apply(.send(turn: turn, text: "Hello\nworld"))
        #expect(submission.states == [.submitted])
        let frame = try submission.onlyWrite()
        #expect(frame["type"] as? String == "user")
        #expect(frame["uuid"] as? String == sampleMessage.uuidString.lowercased())
        #expect(frame["session_id"] as? String == claudeSession)
        #expect((frame["message"] as? [String: Any])?["role"] as? String == "user")
        #expect(try adapter.read(receipt(UUID())).events.isEmpty)
        let early = result().replacingOccurrences(of: "result-1", with: "premature")
        #expect(try adapter.read(early).events.isEmpty)
        #expect(try adapter.read(receipt().replacingOccurrences(of: "true", with: "false")).events.isEmpty)
        #expect(try adapter.read(receipt()).states == [.accepted])
        #expect(try adapter.read(receipt()).events.isEmpty)
        #expect(try adapter.read(early).events.isEmpty)
        #expect(try adapter.read(result()).states == [.completed])
        #expect(try adapter.read(result()).events.isEmpty)
        #expect(!adapter.capabilities.multipleTurnsPerConnection)
        #expect(throws: ChatError.unsupported) { try adapter.apply(.send(turn: sampleTurn(messageID: UUID()), text: "Second")) }
    }

    @Test func streamsOnlyOrderedTextAndReplacesItWithOneFullMessage() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        let delta = stream(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Blue"}}"#, uuid: "frame-3")
        #expect(try adapter.read(stream(#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"early"}}"#, uuid: "early")).events.isEmpty)
        let start = stream(#"{"type":"message_start","message":{"id":"msg-1","role":"assistant","content":[]}}"#, uuid: "frame-1")
        #expect(try adapter.read(start).states == [.running])
        _ = try adapter.read(stream(#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#, uuid: "frame-2"))
        let received = try adapter.read(delta)
        let event = try #require(received.events.first)
        guard case .messageDelta(_, let messageID, _, let text) = event else {
            Issue.record("Expected a text delta")
            return
        }
        #expect(text == "Blue")
        #expect(try adapter.read(delta).events.isEmpty)
        _ = try adapter.read(stream(#"{"type":"content_block_stop","index":0}"#, uuid: "frame-4"))
        _ = try adapter.read(stream(#"{"type":"message_stop"}"#, uuid: "frame-5"))
        let full = #"{"type":"assistant","session_id":"\#(claudeSession)","message":{"id":"msg-1","role":"assistant","content":[{"type":"text","text":"Blue circle."}]}}"#
        #expect(try adapter.read(full).events.isEmpty)
        #expect(try adapter.read(full).events.isEmpty)
        let complete = try adapter.read(result())
        #expect(complete.messages.first?.id == messageID)
        #expect(complete.messages.first?.text == "Blue circle.")
    }

    @Test func linksToolActivitiesToTheirParentWithoutForwardingRawToolResults() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        let parentFrame = #"{"type":"assistant","session_id":"\#(claudeSession)","message":{"id":"msg-1","role":"assistant","content":[{"type":"tool_use","id":"parent-1","name":"Agent","input":{"prompt":"opaque"}}]}}"#
        let parent = try #require(try adapter.read(parentFrame).activities.first)
        #expect(parent.kind == .subagent)
        let started = #"{"type":"system","subtype":"task_started","session_id":"\#(claudeSession)","task_type":"local_agent","task_id":"agent-1","run_id":"run-1","tool_use_id":"parent-1"}"#
        let announcement = try #require(try adapter.read(started).events.first)
        guard case .subagentUpdated(let subagent) = announcement else { Issue.record("Expected subagent"); return }
        let childFrame = #"{"type":"assistant","session_id":"\#(claudeSession)","parent_tool_use_id":"parent-1","message":{"id":"msg-2","role":"assistant","content":[{"type":"tool_use","id":"child-1","name":"Bash","input":{"command":"opaque"}}]}}"#
        #expect(try adapter.read(childFrame.replacingOccurrences(of: "parent-1", with: "foreign")).events.isEmpty)
        let child = try #require(try adapter.read(childFrame).activities.first)
        #expect(child.kind == .command)
        #expect(child.parentID == subagent.id)
        let toolResult = #"{"type":"user","session_id":"\#(claudeSession)","parent_tool_use_id":"parent-1","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"child-1","content":"raw output","is_error":true}]}}"#
        let failed = try adapter.read(toolResult)
        #expect(failed.activities.first?.id == child.id)
        #expect(failed.activities.first?.parentID == subagent.id)
        #expect(failed.activities.first?.state == .failed)
        #expect(failed.messages.isEmpty)
        #expect(try adapter.read(toolResult).events.isEmpty)
        #expect(try adapter.read(result("error_during_execution")).states == [.failed])
    }

    @Test func scopesClaudeControlRepliesAndRefusesUnsupportedRequests() throws {
        var adapter = try ready()
        let turn = sampleTurn()
        _ = try adapter.apply(.send(turn: turn, text: "Hello"))
        _ = try adapter.read(receipt())
        let control = #"{"type":"control_request","request_id":"request-1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"tool-1"}}"#
        let exchange = try adapter.read(control)
        let permission = try #require(exchange.permissions.first)
        #expect(exchange.writes.isEmpty)
        #expect(permission.turnID == turn.id)
        let answer = try adapter.apply(.denyPermission(id: permission.id)).onlyWrite()
        #expect(answer["type"] as? String == "control_response")
        let response = try #require(answer["response"] as? [String: Any])
        #expect(response["request_id"] as? String == "request-1")
        #expect((response["response"] as? [String: String])?["behavior"] == "deny")
        #expect(try adapter.read(control).events.isEmpty)
        let unknown = try adapter.read(#"{"type":"control_request","request_id":"request-2","request":{"subtype":"other"}}"#).onlyWrite()
        #expect((unknown["response"] as? [String: String])?["subtype"] == "error")
        #expect(throws: ChatError.unsupported) { try adapter.apply(.interrupt(turnID: turn.id)) }
    }

    @Test func firstSubmissionPrecedesInitAndDistinctAssistantBlocksShareAMessage() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .claudeCode)
        let turn = sampleTurn()
        let opening = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession.uppercased(), resume: false))
        #expect(opening.events.isEmpty)
        #expect(opening.writes.isEmpty)
        #expect(try adapter.apply(.send(turn: turn, text: "Hello")).states == [.submitted])
        #expect(try adapter.read(receipt()).events.isEmpty)
        #expect(throws: ChatError.malformedLine) {
            try adapter.read(#"{"type":"system","subtype":"init","session_id":"another"}"#)
        }
        #expect(try adapter.read(#"{"type":"system","subtype":"init","session_id":"\#(claudeSession)"}"#).events ==
            [.sessionOpened(nativeID: claudeSession)])
        #expect(try adapter.read(receipt()).states == [.accepted])
        let first = #"{"type":"assistant","uuid":"block-1","session_id":"\#(claudeSession)","message":{"id":"msg-1","role":"assistant","content":[{"type":"text","text":"First. "}]}}"#
        let second = #"{"type":"assistant","uuid":"block-2","session_id":"\#(claudeSession)","message":{"id":"msg-1","role":"assistant","content":[{"type":"text","text":"Second."}]}}"#
        #expect(try adapter.read(first).states == [.running])
        #expect(try adapter.read(second).events.count == 1)
        #expect(try adapter.read(second).events.isEmpty)
        let finished = try adapter.read(result())
        #expect(finished.messages.map(\.text) == ["First. Second."])
        #expect(finished.states == [.completed])
    }

    @Test func manySmallDeltasLeaveRoomForPermissionAndResult() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        _ = try adapter.read(stream(#"{"type":"message_start","message":{"id":"long","role":"assistant","content":[]}}"#, uuid: "start"))
        _ = try adapter.read(stream(#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#, uuid: "block"))
        let event = #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"tiny "}}"#
        for number in 0..<8_500 {
            let exchange = try adapter.read(stream(event, uuid: "delta-\(number)"))
            #expect(exchange.events.count == 1)
        }
        let control = #"{"type":"control_request","request_id":"after-many","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"tool-many"}}"#
        let request = try #require(try adapter.read(control).permissions.first)
        #expect(try adapter.apply(.denyPermission(id: request.id)).events == [.permissionResponseSent(id: request.id)])
        let terminal = try adapter.read(result())
        #expect(terminal.messages.first?.text == String(repeating: "tiny ", count: 8_500))
        #expect(terminal.states == [.completed])
        #expect(terminal.events.contains(.permissionResolved(id: request.id, outcome: .unconfirmed)))
    }

    @Test func longIgnoredQuestionKeyDoesNotHidePermissionOrItsCancellation() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        let question = String(repeating: "Example question? ", count: 24)
        let control = #"{"type":"control_request","request_id":"question","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","tool_use_id":"tool-question","input":{"answers":{"\#(question)":"ignored"}}}}"#
        let request = try #require(try adapter.read(control).permissions.first)
        let cancel = #"{"type":"control_cancel_request","request_id":"question"}"#
        #expect(try adapter.read(cancel).events == [.permissionResolved(id: request.id, outcome: .cancelled)])
        #expect(try adapter.read(cancel).events.isEmpty)
        #expect(throws: ChatError.invalidAction) { try adapter.apply(.denyPermission(id: request.id)) }
    }

    @Test func explicitErrorWithNewSubtypeClosesTurnAndMapsKnownLimits() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        let failure = result("error_future").replacingOccurrences(of: "false", with: "true")
        let finished = try adapter.read(failure)
        #expect(finished.states == [.failed])
        #expect(finished.turns.first?.failureReason == .other)
        var second = try ready()
        _ = try second.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try second.read(receipt())
        #expect(try second.read(result("error_max_budget_usd")).turns.first?.failureReason == .limit)
    }

    @Test func permissionEchoConfirmsOnlyAnAlreadySentDecision() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        let control = #"{"type":"control_request","request_id":"ask-1","request":{"subtype":"can_use_tool","tool_name":"Bash","tool_use_id":"tool-1"}}"#
        let permission = try #require(try adapter.read(control).permissions.first)
        let echo = #"{"type":"control_response","response":{"subtype":"success","request_id":"ask-1","response":{"behavior":"deny"}}}"#
        #expect(try adapter.read(echo).events.isEmpty)
        #expect(try adapter.apply(.denyPermission(id: permission.id)).events == [.permissionResponseSent(id: permission.id)])
        #expect(try adapter.read(echo.replacingOccurrences(of: "ask-1", with: "different")).events.isEmpty)
        #expect(try adapter.read(echo).events == [.permissionResolved(id: permission.id, outcome: .confirmed)])
        #expect(try adapter.read(echo).events.isEmpty)
        #expect(try adapter.read(result()).events.count == 1)
    }

    @Test func onlyFullyDescribedClaudeBashCommandsAreComplete() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        func request(_ id: String, _ tool: String, input: String) throws -> ChatPermissionRequest.Details {
            let control = #"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"can_use_tool","tool_name":"\#(tool)","tool_use_id":"tool-1","input":\#(input)}}"#
            return try #require(try adapter.read(control).permissions.first).details
        }
        let plain = try request("plain", "Bash", input: #"{"command":"example","cwd":"/workspace/sample","dangerouslyDisableSandbox":false}"#)
        #expect(!plain.isIncomplete)
        #expect(plain.toolName == "Bash")
        #expect(try request("override", "Bash", input: #"{"command":"example","cwd":"/workspace/sample","dangerouslyDisableSandbox":true}"#).isIncomplete)
        #expect(try request("no-directory", "Bash", input: #"{"command":"example"}"#).isIncomplete)
        let question = try request("question", "AskUserQuestion", input: #"{"questions":[{"question":"Choose a sample?"}]}"#)
        #expect(question.isIncomplete)
        #expect(question.toolName == "AskUserQuestion")
    }

    @Test func includesAllShortClaudeMessagesInTheResult() throws {
        var adapter = try ready()
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        _ = try adapter.read(receipt())
        for id in 1...513 {
            let frame = #"{"type":"assistant","uuid":"frame-\#(id)","session_id":"\#(claudeSession)","message":{"id":"msg-\#(id)","role":"assistant","content":[{"type":"text","text":"\#(id)"}]}}"#
            _ = try adapter.read(frame)
        }
        let messages = try adapter.read(result()).messages
        #expect(messages.count == 513)
        #expect(messages.last?.text == "513")
    }

    @Test func rejectsWrongSessionAndBecomesUncertainOnLossBeforeReceipt() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .claudeCode)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: true))
        #expect(throws: ChatError.malformedLine) {
            try adapter.read(#"{"type":"system","subtype":"init","session_id":"other"}"#)
        }
        _ = try adapter.read(#"{"type":"system","subtype":"init","session_id":"\#(claudeSession)"}"#)
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Hello"))
        #expect(try adapter.disconnect().states == [.unknown])
    }
}
