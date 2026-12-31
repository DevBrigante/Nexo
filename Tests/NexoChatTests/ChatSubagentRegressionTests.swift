import Foundation
@testable import NexoChat
import Testing

@Suite struct ChatSubagentRegressionTests {
    private let date = Date(timeIntervalSince1970: 10)

    private func claudeAdapter(_ turn: ChatTurn = sampleTurn()) throws -> ChatAdapter {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .claudeCode)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: false))
        _ = try sendClaude(["type": "system", "subtype": "init"], to: &adapter)
        _ = try adapter.apply(.send(turn: turn, text: "Read"))
        _ = try sendClaude(["type": "user", "isReplay": true, "uuid": turn.userMessageID.uuidString,
                            "message": ["role": "user", "content": "Read"]], to: &adapter)
        return adapter
    }

    private func sendClaude(_ frame: WireObject, to adapter: inout ChatAdapter) throws -> ChatExchange {
        var frame = frame
        frame["session_id"] = claudeSession
        return try adapter.receive(Wire.encode(frame))
    }

    private func rootTool(_ call: String, _ name: String = "Agent") -> WireObject {
        ["type": "assistant", "message": ["id": "root-" + call, "content": [
            ["type": "tool_use", "name": name, "id": call]
        ]]]
    }

    private func start(_ agent: String, call: String, run: String = "run-9", parent: String? = nil) -> WireObject {
        var frame: WireObject = ["type": "system", "subtype": "task_started", "task_type": "local_agent",
                                 "task_id": agent, "tool_use_id": call, "run_id": run]
        frame["parent_task_id"] = parent
        return frame
    }

    private func message(_ key: String, call: String, agent: String, text: String) -> WireObject {
        ["type": "assistant", "uuid": key, "parent_tool_use_id": call, "agent_id": agent,
         "message": ["id": key, "content": [["type": "text", "text": text]]]]
    }

    private func newConversation() -> ChatConversation {
        ChatConversation(record: ChatRecord(id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder,
                                             provider: .claudeCode, title: "Sample", createdAt: date))
    }

    private func children(_ exchange: ChatExchange) -> [ChatSubagent] {
        exchange.events.compactMap { if case .subagentUpdated(let child) = $0 { child } else { nil } }
    }

    @Test func rejectsMismatchedClaudeAgentIdentity() throws {
        var adapter = try claudeAdapter()
        _ = try sendClaude(rootTool("call"), to: &adapter)
        _ = try sendClaude(start("owner", call: "call"), to: &adapter)
        let wrong = message("wrong", call: "call", agent: "other", text: "Unrelated")
        let result = try sendClaude(wrong, to: &adapter)
        #expect(result.messages.isEmpty)
        #expect(result.events.contains { if case .unattributedSubagentActivity = $0 { true } else { false } })
    }

    @Test func capsChildTranscriptAndKeepsLatestCleanMessage() throws {
        var adapter = try claudeAdapter()
        _ = try sendClaude(rootTool("call"), to: &adapter)
        _ = try sendClaude(start("owner", call: "call"), to: &adapter)
        let large = String(repeating: "x", count: 100_000)
        for index in 0..<2 {
            #expect(try sendClaude(message("large-\(index)", call: "call", agent: "owner", text: large), to: &adapter).messages.count == 1)
        }
        let event = try sendClaude(message("overflow", call: "call", agent: "owner", text: large + "\u{1b}Final"), to: &adapter)
        #expect(children(event).first?.transcriptIncomplete == true)
        #expect(event.messages.isEmpty)
        #expect(event.events.contains { if case .subagentTail(let tail, _) = $0 { tail.text.hasSuffix("Final") && !tail.text.contains("\u{1b}") } else { false } })
        let final = try sendClaude(message("last", call: "call", agent: "owner", text: "\u{1b}Done"), to: &adapter)
        #expect(final.messages.first?.text == "Done")
    }

    @Test func capsNumberOfChildrenPerTurn() throws {
        var adapter = try claudeAdapter()
        for index in 0...ChatLimits.subagentsPerTurn {
            let key = "child-\(index)"
            _ = try sendClaude(rootTool(key), to: &adapter)
            let result = try sendClaude(start(key, call: key), to: &adapter)
            #expect(children(result).count == (index < ChatLimits.subagentsPerTurn ? 1 : 0))
        }
    }

    @Test func acceptsNewChildrenOnTheNextTurn() throws {
        var observer = SubagentObserver()
        var exchange = ChatExchange()
        let turn = sampleTurn()
        for index in 0..<ChatLimits.subagentsPerTurn {
            let child = try #require(observer.announce("first-\(index)", parent: nil, turn: turn, provider: .codex))
            observer.save(child, into: &exchange)
        }
        let next = try #require(observer.announce("next", parent: nil, turn: sampleTurn(), provider: .codex))
        #expect(next.model.turnID != turn.id)
    }

    @Test func rejectsChangedParentForKnownChild() throws {
        var observer = SubagentObserver()
        let turn = sampleTurn()
        let first = try #require(observer.announce("first", parent: nil, turn: turn, provider: .codex))
        let second = try #require(observer.announce("second", parent: nil, turn: turn, provider: .codex))
        var exchange = ChatExchange()
        observer.save(first, into: &exchange)
        observer.save(second, into: &exchange)
        let child = try #require(observer.announce("child", parent: first, turn: nil, provider: .codex))
        observer.save(child, into: &exchange)
        #expect(observer.announce("child", parent: second, turn: nil, provider: .codex) == nil)
    }

    @Test func disconnectMakesIdleAndRunningChildrenUnknown() throws {
        var observer = SubagentObserver()
        var exchange = ChatExchange()
        for (id, state) in [("running", ChatSubagent.State.running), ("idle", .idle), ("done", .completed)] {
            var child = try #require(observer.announce(id, parent: nil, turn: sampleTurn(), provider: .antigravity))
            child.model.state = state
            observer.save(child, into: &exchange)
        }
        exchange = ChatExchange()
        observer.disconnected(into: &exchange)
        #expect(children(exchange).map(\.state) == [.unknown, .unknown])
        #expect(children(exchange).allSatisfy { $0.observationLoss == .connectionEnded })
    }

    @Test func attributesClaudePermissionsOnlyToTheIdentifiedChild() throws {
        var adapter = try claudeAdapter()
        _ = try sendClaude(rootTool("call"), to: &adapter)
        let child = try #require(children(sendClaude(start("owner", call: "call"), to: &adapter)).first)
        for (index, identity) in ["different", "owner", nil].enumerated() {
            var request: WireObject = ["subtype": "can_use_tool", "tool_name": "Read", "tool_use_id": "read"]
            request["agent_id"] = identity
            let response = try sendClaude(["type": "control_request", "request_id": "permission-\(index)", "request": request], to: &adapter)
            let permission = try #require(response.permissions.first)
            #expect(permission.subagentID == (identity == "owner" ? child.id : nil))
        }
    }

    private func codexAdapter() throws -> ChatAdapter {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .codex)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        _ = try adapter.read(#"{"id":1,"result":{"userAgent":"example"}}"#)
        _ = try adapter.read(#"{"id":2,"result":{"thread":{"id":"root"}}}"#)
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Read"))
        _ = try adapter.read(#"{"id":3,"result":{"turn":{"id":"root-run","status":"inProgress"}}}"#)
        return adapter
    }

    private func codex(_ method: String, _ params: WireObject, id: Int? = nil, to adapter: inout ChatAdapter) throws -> ChatExchange {
        var frame: WireObject = ["method": method, "params": params]
        frame["id"] = id
        return try adapter.receive(Wire.encode(frame))
    }

    @Test func refusesCodexPermissionFromADifferentExecution() throws {
        var adapter = try codexAdapter()
        _ = try codex("thread/started", ["thread": ["id": "child", "parentThreadId": "root"]], to: &adapter)
        _ = try codex("turn/started", ["threadId": "child", "turn": ["id": "current", "status": "inProgress"]], to: &adapter)
        let request = try codex("item/commandExecution/requestApproval",
                                ["threadId": "child", "turnId": "stale", "itemId": "tool"], id: 99, to: &adapter)
        #expect(request.permissions.isEmpty)
        #expect(request.writes.count == 1)
    }

    @Test func codexAnnouncesBeforeSpawnOffersUnattributedPermissionsAndDoesNotDoubleCharge() throws {
        var adapter = try codexAdapter()
        let method = "item/commandExecution/requestApproval"
        let unknown = try codex(method, ["threadId": "child", "turnId": "first", "itemId": "tool"], id: 99, to: &adapter)
        #expect(unknown.writes.isEmpty)
        let permission = try #require(unknown.permissions.first)
        #expect(permission.subagentID == nil)
        let announced = try codex("thread/started", ["thread": [
            "id": "child", "parentThreadId": "root", "agentNickname": NSNull(), "name": "Worker", "createdAt": 1
        ]], to: &adapter)
        let child = try #require(children(announced).first)
        #expect(child.name == "Worker")
        #expect(child.startedAt == nil)
        var chat = ChatConversation(record: ChatRecord(id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder,
                                                       provider: .codex, title: "Sample", createdAt: date))
        let draft = ChatDraft(id: sampleMessage, chatID: sampleChat, text: "Read", updatedAt: date)
        _ = try chat.send(draft, turnID: child.turnID, at: date) { _ in nil }
        try chat.apply(.subagentUpdated(child), at: date)
        let text = String(repeating: "x", count: 100_000)
        for id in ["one", "two"] {
            let delta = try codex("item/agentMessage/delta", ["threadId": "child", "turnId": "first", "itemId": id, "delta": text], to: &adapter)
            #expect(delta.events.contains { if case .messageDelta = $0 { true } else { false } })
            for event in delta.events { try chat.apply(event, at: date) }
            let result = try codex("item/completed", ["threadId": "child", "turnId": "first",
                                   "item": ["id": id, "text": text, "type": "agentMessage"]], to: &adapter)
            #expect(result.messages.first?.text.count == 100_000)
        }
        #expect(chat.subagentConversations.first?.subagent.startedAt == date)
        let nextDate = date.addingTimeInterval(15)
        let next = try codex("turn/started", ["threadId": "child", "turn": ["id": "second", "status": "inProgress"]], to: &adapter)
        for event in next.events { try chat.apply(event, at: nextDate) }
        #expect(chat.subagentConversations.first?.subagent.startedAt == nextDate)
    }

    @Test func buffersTwoInterleavedChildrenTracksGrandchildAndAcceptsUnorderedRunIDs() throws {
        var adapter = try claudeAdapter()
        _ = try sendClaude(rootTool("call-a", "Skill"), to: &adapter)
        _ = try sendClaude(rootTool("call-b"), to: &adapter)
        #expect(try sendClaude(message("first", call: "call-a", agent: "a", text: "Early A"), to: &adapter).events.isEmpty)
        let a = try sendClaude(start("a", call: "call-a"), to: &adapter)
        let first = try #require(children(a).first)
        #expect(a.messages.first?.parentActivityID == first.id)
        let b = try #require(children(sendClaude(start("b", call: "call-b"), to: &adapter)).first)
        #expect(try sendClaude(message("second", call: "call-b", agent: "b", text: "B"), to: &adapter).messages.first?.parentActivityID == b.id)
        #expect(try sendClaude(message("third", call: "call-a", agent: "a", text: "A"), to: &adapter).messages.first?.parentActivityID == first.id)
        var nestedCall = rootTool("nested")
        nestedCall["parent_tool_use_id"] = "call-a"
        nestedCall["agent_id"] = "a"
        _ = try sendClaude(nestedCall, to: &adapter)
        let nested = try sendClaude(start("nested", call: "nested", parent: "a"), to: &adapter)
        #expect(children(nested).first?.parentID == first.id)
        #expect(try sendClaude(["type": "stream_event", "parent_tool_use_id": "call-a",
                                "event": ["type": "message_start", "message": ["id": "partial"]]], to: &adapter).events.isEmpty)
        _ = try sendClaude(rootTool("resume-a"), to: &adapter)
        let resumed = try sendClaude(start("a", call: "resume-a", run: "run-10"), to: &adapter)
        #expect(children(resumed).first?.id == first.id)
        #expect(children(resumed).first?.nativeRunID == "run-10")
        let oldCall = try sendClaude(message("retained-call", call: "call-a", agent: "a", text: "After resume"), to: &adapter)
        #expect(oldCall.messages.first?.parentActivityID == first.id)
        #expect(try sendClaude(start("a", call: "call-a"), to: &adapter).events.isEmpty)
        #expect(try sendClaude(message("unclaimed", call: "missing-call", agent: "missing", text: "Unassigned"), to: &adapter).events.isEmpty)
        let end = try sendClaude(["type": "result", "uuid": "end", "subtype": "success", "is_error": false], to: &adapter)
        #expect(end.messages.isEmpty)
        #expect(end.events.contains { if case .unattributedSubagentActivity = $0 { true } else { false } })
    }

    @Test func storedTurnsRejectDuplicateAndForwardChildReferences() throws {
        var chat = newConversation()
        let draft = ChatDraft(id: sampleMessage, chatID: sampleChat, text: "Read", updatedAt: date)
        let turn = try chat.send(draft, at: date) { _ in nil }
        var parent = ChatSubagent(turnID: turn.id, parentID: nil, provider: .claudeCode, nativeID: "parent")
        parent.state = .idle
        let child = ChatSubagent(turnID: turn.id, parentID: parent.id, provider: .claudeCode, nativeID: "child")
        try chat.apply(.subagentUpdated(parent), at: date)
        try chat.apply(.subagentUpdated(child), at: date)
        let data = try JSONEncoder().encode(chat.turns[0])
        let loaded = try JSONDecoder().decode(ChatConversation.Turn.self, from: data)
        #expect(loaded.isValid(in: chat.id))
        let reopened = ChatConversation(record: chat.record, turns: [loaded], lastSequence: chat.lastSequence, origin: .saved(UUID()))
        #expect(reopened.subagentConversations.first?.subagent.state == .unknown)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? WireObject)
        var entries = try #require(object["entries"] as? [WireObject])
        var stored = try #require(entries[1]["subagent"] as? WireObject)
        stored["parentID"] = child.id.uuidString
        entries[1]["subagent"] = stored
        object["entries"] = entries
        let forward = try JSONDecoder().decode(ChatConversation.Turn.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!forward.isValid(in: chat.id))
        stored.removeValue(forKey: "parentID")
        stored["nativeID"] = child.nativeID
        entries[1]["subagent"] = stored
        object["entries"] = entries
        let duplicate = try JSONDecoder().decode(ChatConversation.Turn.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!duplicate.isValid(in: chat.id))
    }

    @Test func childBudgetLeavesRoomForRootAndUnfinishedToolsLoseLiveState() throws {
        var chat = newConversation()
        let turn = try chat.send(ChatDraft(id: sampleMessage, chatID: sampleChat, text: "Read", updatedAt: date), at: date) { _ in nil }
        var adapter = try claudeAdapter(turn)
        let text = String(repeating: "x", count: 100_000)
        for index in 0..<45 {
            let id = "child-\(index)"
            _ = try sendClaude(rootTool(id), to: &adapter)
            let announcement = try sendClaude(start(id, call: id), to: &adapter)
            let child = try #require(children(announcement).first)
            for event in announcement.events { try chat.apply(event, at: date) }
            try chat.apply(.activityUpdated(ChatActivity(turnID: turn.id, parentID: child.id, kind: .command, state: .running)), at: date)
            for count in 0..<2 {
                let update = try sendClaude(message("message-\(count)", call: id, agent: id, text: text), to: &adapter)
                for event in update.events { try chat.apply(event, at: date) }
            }
            let finish = try sendClaude(["type": "system", "subtype": "task_updated", "task_id": id, "patch": ["status": "killed"]], to: &adapter)
            for event in finish.events { try chat.apply(event, at: date) }
        }
        let root = ChatMessage(turnID: turn.id, role: .assistant, text: String(repeating: "r", count: 60_000))
        #expect(try chat.apply(.messageCompleted(root), at: date))
        #expect(chat.entries().last?.item == .message(root))
        #expect(chat.subagentConversations.contains { $0.subagent.transcriptIncomplete })
        #expect(chat.subagentConversations.first?.entries.contains {
            if case .activity(let tool) = $0.item { tool.state == .unknown } else { false }
        } == true)
        #expect(chat.turns[0].isValid(in: chat.id))
    }
    @Test func terminalCodexStateSurvivesUnknownExecutionItemsAndPermissions() throws {
        var adapter = try codexAdapter()
        _ = try codex("item/completed", ["threadId": "root", "turnId": "root-run", "item": [
            "type": "collabAgentToolCall", "tool": "spawnAgent", "id": "spawn", "status": "completed",
            "senderThreadId": "root", "receiverThreadIds": ["child"], "agentsStates": ["child": ["status": "running"]]
        ]], to: &adapter)
        let waited = try codex("item/completed", ["threadId": "root", "turnId": "root-run", "item": [
            "type": "collabAgentToolCall", "tool": "wait", "id": "wait", "status": "completed",
            "senderThreadId": "root", "receiverThreadIds": ["child"], "agentsStates": ["child": ["status": "completed", "message": "Done"]]
        ]], to: &adapter)
        #expect(children(waited).first?.result == "Done")
        let request = try codex("item/commandExecution/requestApproval", ["threadId": "child", "turnId": "later", "itemId": "tool"],
                                id: 99, to: &adapter)
        #expect(request.permissions.isEmpty && request.writes.count == 1)
        let late = try codex("item/completed", ["threadId": "child", "turnId": "first",
                              "item": ["id": "text", "text": "Late text", "type": "agentMessage"]], to: &adapter)
        #expect(late.messages.first?.text == "Late text")
        #expect(children(late).first?.state == .completed)
        #expect(children(late).first?.result == "Done")
    }

    @Test func firstCodexExecutionKeepsStartLearnedBeforeItsID() throws {
        let draft = ChatDraft(id: sampleMessage, chatID: sampleChat, text: "Read", updatedAt: date)
        var chat = ChatConversation(record: ChatRecord(id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder,
                                                       provider: .codex, title: "Sample", createdAt: date))
        let turn = try chat.send(draft, at: date) { _ in nil }
        var child = ChatSubagent(turnID: turn.id, parentID: nil, provider: .codex, nativeID: "child")
        child.state = .running
        try chat.apply(.subagentUpdated(child), at: date)
        child.nativeRunID = "first"
        child.state = .completed
        try chat.apply(.subagentUpdated(child), at: date.addingTimeInterval(60))
        #expect(chat.subagentConversations.first?.subagent.startedAt == date)
    }

    @Test func oversizedMessageDoesNotConsumeTheRemainderOfTheConversation() throws {
        let observer = SubagentObserver()
        var child = try #require(observer.announce("child", parent: nil, turn: sampleTurn(), provider: .codex))
        var exchange = ChatExchange()
        child.snapshot("large", text: String(repeating: "x", count: Wire.textLimit + 1), role: .assistant, into: &exchange)
        for index in 0..<20 {
            child.snapshot("next-\(index)", text: "Short", role: .assistant, into: &exchange)
        }
        #expect(child.model.transcriptIncomplete)
        #expect(exchange.messages.count == 21)
        #expect(exchange.messages.first?.text.utf8.count == Wire.textLimit)
    }

    @Test func interleavedDraftsKeepTheirPositionAndAuthoritativeText() throws {
        var adapter = try codexAdapter()
        let announcement = try codex("thread/started", ["thread": ["id": "child", "parentThreadId": "root"]], to: &adapter)
        let child = try #require(children(announcement).first)
        var chat = ChatConversation(record: ChatRecord(id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder,
                                                       provider: .codex, title: "Sample", createdAt: date))
        let draft = ChatDraft(id: sampleMessage, chatID: sampleChat, text: "Read", updatedAt: date)
        _ = try chat.send(draft, turnID: child.turnID, at: date) { _ in nil }
        try chat.apply(.subagentUpdated(child), at: date)
        func send(_ method: String, _ fields: WireObject) throws -> ChatExchange {
            var fields = fields
            fields["threadId"] = "child"
            fields["turnId"] = "first"
            let result = try codex(method, fields, to: &adapter)
            for event in result.events { try chat.apply(event, at: date) }
            return result
        }
        let partial = try send("item/agentMessage/delta", ["itemId": "first", "delta": "Hel"])
        let event = try #require(partial.events.first)
        guard case .messageDelta(_, let firstID, _, _) = event else { Issue.record("Expected partial message"); return }
        let tool = try send("item/started", ["item": ["id": "tool", "status": "inProgress", "type": "commandExecution"]])
        #expect(tool.messages.isEmpty)
        _ = try send("item/agentMessage/delta", ["itemId": "second", "delta": "Second partial"])
        let full = try send("item/completed", ["item": ["id": "first", "text": "Hello world", "type": "agentMessage"]])
        #expect(full.messages.first?.id == firstID)
        #expect(full.messages.first?.text == "Hello world")
        let ended = try send("turn/completed", ["turn": ["id": "first", "status": "completed"]])
        #expect(ended.messages.map(\.text) == ["Second partial"])
        let entries = try #require(chat.subagentConversations.first?.entries)
        #expect(entries.count == 3)
        #expect(entries.first?.item == .message(try #require(full.messages.first)))
        #expect(entries.last?.item == .message(try #require(ended.messages.first)))
        if entries.count == 3, case .activity(let storedTool) = entries[1].item {
            #expect(storedTool.id == tool.activities.first?.id)
            #expect(storedTool.state == .unknown)
        } else {
            Issue.record("Expected the tool between the two messages")
        }
        #expect(chat.turns.first?.isValid(in: chat.id) == true)
    }

    @Test func clippedDraftUsesReserveWithoutChangingMessageID() throws {
        for sendsSnapshot in [true, false] {
            let observer = SubagentObserver()
            var child = try #require(observer.announce("child", parent: nil, turn: sampleTurn(), provider: .codex))
            child.byteLimit = 40
            var exchange = ChatExchange()
            child.delta("message", text: String(repeating: "a", count: 100), into: &exchange)
            let started = try #require(exchange.events.first)
            guard case .messageDelta(_, let id, _, _) = started else { Issue.record("Expected draft"); return }
            let ending = String(repeating: "b", count: 9000) + "Conclusion"
            child.delta("message", text: ending, into: &exchange)
            if sendsSnapshot {
                child.snapshot("message", text: String(repeating: "a", count: 100) + ending, role: .assistant, into: &exchange)
            } else {
                child.finishDrafts(into: &exchange)
            }
            let completion = try #require(exchange.events.last)
            guard case .subagentTail(let reserved, _) = completion else { Issue.record("Expected reserve"); return }
            #expect(reserved.id == id)
            #expect(reserved.text.hasSuffix("Conclusion"))
            #expect(reserved.text.utf8.count == ChatLimits.subagentTailBytes)
            #expect(exchange.messages.isEmpty)
        }
    }

    @Test func capsChildEntriesWithoutLosingIdentityOfNestedCall() throws {
        var adapter = try claudeAdapter()
        _ = try sendClaude(rootTool("root-call"), to: &adapter)
        let parent = try #require(children(sendClaude(start("parent", call: "root-call"), to: &adapter)).first)
        for index in 0..<ActiveTurn.maximumItems {
            let result = try sendClaude(message("short-\(index)", call: "root-call", agent: "parent", text: "x"), to: &adapter)
            #expect(result.messages.count == 1)
        }
        let overflow = try sendClaude(message("overflow", call: "root-call", agent: "parent", text: "x"), to: &adapter)
        #expect(overflow.messages.isEmpty)
        #expect(children(overflow).first?.transcriptIncomplete == true)
        var fork = rootTool("nested-call")
        fork["parent_tool_use_id"] = "root-call"
        fork["agent_id"] = "parent"
        #expect(try sendClaude(fork, to: &adapter).activities.isEmpty)
        let nested = try sendClaude(start("nested", call: "nested-call", parent: "parent"), to: &adapter)
        #expect(children(nested).first?.parentID == parent.id)
    }

    @Test func claudeWaitQueueIsBoundedOrderedAndMarksLoss() throws {
        var adapter = try claudeAdapter()
        _ = try sendClaude(rootTool("call"), to: &adapter)
        _ = try sendClaude(["type": "stream_event", "parent_tool_use_id": "call", "event": ["type": "message_start"]], to: &adapter)
        #expect(adapter.claudeUnattributed.isEmpty)
        for index in (0..<128).reversed() {
            let response = try sendClaude(message("msg-\(index)", call: "call", agent: "agent", text: "\(index)"), to: &adapter)
            #expect(response.events.isEmpty)
        }
        let lost = try sendClaude(message("lost", call: "call", agent: "agent", text: "overflow"), to: &adapter)
        #expect(adapter.claudeUnattributed.count == 128)
        #expect(lost.events.contains { if case .unattributedSubagentActivity = $0 { true } else { false } })
        let drained = try sendClaude(start("agent", call: "call"), to: &adapter)
        #expect(drained.messages.map(\.text) == (0..<128).reversed().map(String.init))
        #expect(children(drained).first?.transcriptIncomplete == true)
        let nextCall = "large-call"
        _ = try sendClaude(rootTool(nextCall), to: &adapter)
        let large = String(repeating: "x", count: 120_000)
        for index in 0..<5 {
            _ = try sendClaude(message("large-\(index)", call: nextCall, agent: "large-agent", text: large), to: &adapter)
        }
        #expect(adapter.claudeUnattributed.count == 4)
        #expect(adapter.claudeUnattributedBytes <= 512 << 10)
    }

    @Test func earlyClaudeFinishNeverShowsChildRunning() throws {
        var adapter = try claudeAdapter()
        _ = try sendClaude(rootTool("call"), to: &adapter)
        let update: WireObject = ["type": "system", "subtype": "task_updated", "task_id": "agent", "run_id": "run-9",
                                  "patch": ["status": "completed", "end_time": 10_000]]
        #expect(try sendClaude(update, to: &adapter).events.isEmpty)
        let announced = try sendClaude(start("agent", call: "call"), to: &adapter)
        #expect(children(announced).map(\.state) == [.completed])
        #expect(children(announced).first?.endedAt == date)
    }

    @Test func invalidClaudePermissionOwnersAreIncompleteAndDeniedAtEnd() throws {
        var adapter = try claudeAdapter()
        for (index, owner) in ["unknown" as Any, NSNull(), 5].enumerated() {
            let request: WireObject = ["subtype": "can_use_tool", "tool_use_id": "command", "tool_name": "Bash",
                                       "input": ["command": "example", "cwd": "/workspace"], "agent_id": owner]
            let result = try sendClaude(["type": "control_request", "request_id": "approval-\(index)", "request": request], to: &adapter)
            #expect(result.permissions.first?.details.isIncomplete == true)
            #expect(result.permissions.first?.subagentID == nil)
        }
        let end = try sendClaude(["type": "result", "uuid": "end", "subtype": "success", "is_error": false], to: &adapter)
        #expect(end.writes.count == 3)
    }

    @Test func separateStorageReserveAllowsParentAtItsFullBudget() throws {
        var chat = newConversation()
        let auth = ChatDraft(id: sampleMessage, chatID: sampleChat, text: "R", updatedAt: date)
        let turn = try chat.send(auth, at: date) { _ in nil }
        let child = ChatSubagent(turnID: turn.id, parentID: nil, provider: .claudeCode, nativeID: "child")
        try chat.apply(.subagentUpdated(child), at: date)
        try chat.apply(.messageCompleted(ChatMessage(turnID: turn.id, role: .assistant, text: "Child", parentActivityID: child.id)), at: date)
        let full = String(repeating: "x", count: Wire.textLimit)
        for index in 0..<(ChatLimits.turnBytes / Wire.textLimit) {
            let text = index == 0 ? String(full.dropLast()) : full
            try chat.apply(.messageCompleted(ChatMessage(turnID: turn.id, role: .assistant, text: text)), at: date)
        }
        #expect(chat.turns[0].isValid(in: chat.id))
    }

    @Test func abandonedTurnConvertsIdleChildToUnknown() throws {
        var chat = newConversation()
        let draft = ChatDraft(id: sampleMessage, chatID: sampleChat, text: "Read", updatedAt: date)
        let turn = try chat.send(draft, at: date) { _ in nil }
        var child = ChatSubagent(turnID: turn.id, parentID: nil, provider: .claudeCode, nativeID: "child")
        child.state = .idle
        try chat.apply(.subagentUpdated(child), at: date)
        try chat.endAbandonedTurns(at: date)
        #expect(chat.subagentConversations.first?.subagent.state == .unknown)
        #expect(chat.subagentConversations.first?.subagent.observationLoss == .connectionEnded)
    }

    @Test func unknownCodexPermissionIsIncompleteAndDeniedWhenParentEnds() throws {
        var adapter = try codexAdapter()
        let pending = try codex("item/commandExecution/requestApproval", [
            "threadId": "unknown-child", "turnId": "child-run", "itemId": "tool", "command": "example", "cwd": "/workspace"
        ], id: 71, to: &adapter)
        #expect(pending.permissions.first?.details.isIncomplete == true)
        #expect(pending.permissions.first?.subagentID == nil)
        let finished = try codex("turn/completed", ["threadId": "root", "turn": ["id": "root-run", "status": "completed"]], to: &adapter)
        #expect(finished.writes.count == 1)
    }

}
