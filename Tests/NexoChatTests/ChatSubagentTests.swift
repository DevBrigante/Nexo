import Foundation
@testable import NexoChat
import Testing

@Suite struct ChatSubagentTests {
    @Test func claudeSnapshotsStayInTheChildAndALateBackgroundResultSurvivesTheParent() throws {
        let date = Date(timeIntervalSince1970: 1)
        var chat = ChatConversation(record: ChatRecord(
            id: sampleChat, workspaceID: UUID(), worktreePath: sampleFolder, provider: .claudeCode, title: "Sample", createdAt: date
        ))
        let turn = try chat.send(ChatDraft(id: sampleMessage, chatID: sampleChat, text: "Read", updatedAt: date), at: date) { _ in nil }
        var adapter = ChatAdapter(chatID: sampleChat, provider: .claudeCode)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: claudeSession, resume: false))
        let initFrame = #"{"type":"system","subtype":"init","session_id":"\#(claudeSession)"}"#
        _ = try adapter.read(initFrame)
        _ = try adapter.apply(.send(turn: turn, text: "Read"))
        let frames = [
            #""type":"user","uuid":"\#(sampleMessage)","isReplay":true,"message":{"role":"user","content":"Read"}"#,
            #""type":"assistant","message":{"id":"root-message","content":[{"type":"tool_use","id":"call-a","name":"Agent"},{"type":"tool_use","id":"call-b","name":"Agent"}]}"#,
            #""type":"system","subtype":"task_started","task_type":"local_agent","task_id":"agent-a","run_id":"run-a","tool_use_id":"call-a","description":"Read sample","prompt":"Read sample.txt once.","subagent_type":"Explore","is_backgrounded":false"#,
            #""type":"system","subtype":"task_started","task_type":"local_agent","task_id":"agent-b","run_id":"run-b","tool_use_id":"call-b","is_backgrounded":true"#,
            #""type":"user","uuid":"request-a","parent_tool_use_id":"call-a","agent_id":"agent-a","message":{"role":"user","content":[{"type":"text","text":"Read sample.txt once."}]}"#,
            #""type":"assistant","uuid":"read-frame","parent_tool_use_id":"call-a","agent_id":"agent-a","message":{"id":"message-a","model":"example-model","content":[{"type":"tool_use","id":"read-a","name":"Read"}]}"#,
            #""type":"assistant","uuid":"text-frame","parent_tool_use_id":"call-a","agent_id":"agent-a","message":{"id":"message-b","content":[{"type":"text","text":"Fictional sample."}]}"#,
        ]
        for frame in frames {
            let exchange = try adapter.read(claude(frame))
            for event in exchange.events { try chat.apply(event, at: date) }
        }
        #expect(adapter.capabilities.subagentCapability.evidence == .measured)
        let first = try #require(chat.subagentConversations.first)
        #expect(first.subagent.state == .running)
        #expect(first.subagent.model == "example-model")
        #expect(first.subagent.task == "Read sample.txt once.")
        #expect(first.entries.count == 3)
        #expect(adapter.awaitedSubagentIDs == [first.id])
        #expect(try adapter.read(claude(frames[6])).events.isEmpty)
        #expect(try adapter.read(claude(#""type":"system","subtype":"task_updated","task_id":"foreign","patch":{"status":"failed"}"#)).events.isEmpty)
        #expect(try adapter.read(claude(#""type":"system","subtype":"task_started","task_type":"local_agent","task_id":"child","parent_task_id":"foreign","tool_use_id":"unknown""#)).events.isEmpty)

        let completion = #""type":"system","subtype":"task_updated","task_id":"agent-a","run_id":"run-a","patch":{"status":"completed","end_time":2000}"#
        for event in try adapter.read(claude(completion)).events { try chat.apply(event, at: date) }
        #expect(try adapter.read(claude(completion)).events.isEmpty)
        #expect(try adapter.read(claude(completion.replacingOccurrences(of: "completed", with: "running"))).events.isEmpty)
        let result = #""type":"result","uuid":"result-a","subtype":"success","is_error":false"#
        for event in try adapter.read(claude(result)).events { try chat.apply(event, at: date) }
        #expect(chat.subagentConversations.map(\.subagent.state) == [.completed, .unknown])

        let progress = #""type":"system","subtype":"task_progress","task_id":"agent-b","run_id":"run-b""#
        for event in try adapter.read(claude(progress)).events { try chat.apply(event, at: date) }
        #expect(chat.subagentConversations.map(\.subagent.state) == [.completed, .running])
        let data = try JSONEncoder().encode(chat.turns[0])
        let loaded = try JSONDecoder().decode(ChatConversation.Turn.self, from: data)
        let reopened = ChatConversation(record: chat.record, turns: [loaded], lastSequence: chat.lastSequence, origin: .saved(UUID()))
        #expect(reopened.subagentConversations.map(\.subagent.state) == [.completed, .unknown])
        #expect(reopened.subagentConversations.first?.entries.count == 3)
        #expect(reopened.subagentConversations.last?.subagent.observationLoss == .connectionEnded)
        #expect(reopened.entries().allSatisfy { entry in
            if case .message(let message) = entry.item { return message.parentActivityID == nil }
            return true
        })
        let notification = #""type":"system","subtype":"task_notification","task_id":"agent-b","run_id":"run-b","status":"completed","summary":"Read succeeded.""#
        for event in try adapter.read(claude(notification)).events { try chat.apply(event, at: date) }
        #expect(chat.subagentConversations.last?.subagent.result == "Read succeeded.")
    }

    @Test func codexUsesTheAgentsStateInsteadOfTheCollaborationCallsStatus() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .codex)
        _ = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        _ = try adapter.read(#"{"id":1,"result":{"userAgent":"example"}}"#)
        _ = try adapter.read(#"{"id":2,"result":{"thread":{"id":"root"}}}"#)
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Read"))
        _ = try adapter.read(#"{"id":3,"result":{"turn":{"id":"turn-1","status":"inProgress"}}}"#)
        let spawn = #"{"method":"item/completed","params":{"threadId":"root","turnId":"turn-1","item":{"type":"collabAgentToolCall","id":"spawn","senderThreadId":"root","receiverThreadIds":["child"],"agentsStates":{"child":{"status":"running"}},"status":"completed","tool":"spawnAgent","model":"requested-only","prompt":"Read sample.txt"}}}"#
        let children = try adapter.read(spawn).children
        #expect(children.first?.state == .running)
        #expect(children.first?.model == nil)
        #expect(adapter.capabilities.subagentCapability.evidence == .unverified)
        #expect(try adapter.read(spawn).events.isEmpty)
        let unknown = #"{"method":"item/completed","params":{"threadId":"unknown","turnId":"turn-1","item":{"type":"agentMessage","id":"a","text":"Unrelated"}}}"#
        #expect(try adapter.read(unknown).events.isEmpty)
        let wait = #"{"method":"item/started","params":{"threadId":"root","turnId":"turn-1","item":{"type":"collabAgentToolCall","id":"wait","senderThreadId":"root","receiverThreadIds":["child"],"agentsStates":{},"status":"inProgress","tool":"wait"}}}"#
        _ = try adapter.read(wait)
        #expect(adapter.awaitedSubagentIDs.count == 1)
        let childFinished = #"{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"child-run","status":"completed"}}}"#
        #expect(try adapter.read(childFinished).children.first?.state == .completed)
        #expect(adapter.awaitedSubagentIDs.isEmpty)
        let endWait = wait.replacingOccurrences(of: "item/started", with: "item/completed")
            .replacingOccurrences(of: "inProgress", with: "completed")
        _ = try adapter.read(endWait)
        _ = try adapter.read(wait)
        #expect(adapter.awaitedSubagentIDs.isEmpty)
    }

    @Test func acpRequiresAKnownParentAndDoesNotTreatIdleAsSuccessful() throws {
        var adapter = ChatAdapter(chatID: sampleChat, provider: .antigravity, observeACPSubagents: true)
        let opening = try adapter.apply(.open(cwd: sampleFolder, sessionID: nil, resume: false))
        let initParams = try #require(try opening.onlyWrite()["params"] as? [String: Any])
        #expect((initParams["clientCapabilities"] as? [String: Any])?["subagents"] != nil)
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"#)
        _ = try adapter.read(#"{"jsonrpc":"2.0","id":2,"result":{"sessionId":"root"}}"#)
        _ = try adapter.apply(.send(turn: sampleTurn(), text: "Read"))
        let announcement = #""sessionUpdate":"subagent_update","sessionId":"child","title":"Read","state":{"state":"running"}"#
        #expect(try adapter.read(acp("unrelated", announcement)).events.isEmpty)
        let first = try #require(try adapter.read(acp("root", announcement)).children.first)
        #expect(first.state == .running)
        #expect(try adapter.read(acp("root", announcement)).events.isEmpty)
        let nested = #""sessionUpdate":"subagent_update","sessionId":"nested","title":"Check""#
        let descendant = try #require(try adapter.read(acp("child", nested)).children.first)
        #expect(descendant.parentID == first.id)
        #expect(descendant.state == .unknown)
        let permission = #"{"jsonrpc":"2.0","id":"permission-1","method":"session/request_permission","params":{"sessionId":"child","toolCall":{"toolCallId":"read","kind":"other"},"options":[{"optionId":"reject","name":"Reject","kind":"reject_once"}]}}"#
        #expect(try adapter.read(permission).permissions.first?.subagentID == first.id)
        let delta = #""sessionUpdate":"agent_message_chunk","messageId":"msg","content":{"type":"text","text":"Sample"}"#
        #expect(try adapter.read(acp("child", delta)).events.count == 1)
        let idle = #""sessionUpdate":"subagent_update","sessionId":"child","state":{"state":"idle"}"#
        let events = try adapter.read(acp("root", idle))
        #expect(events.children.first?.state == .idle)
        #expect(events.messages.first?.parentActivityID == first.id)
        #expect(events.messages.first?.text == "Sample")
        #expect(adapter.capabilities.subagentCapability.evidence == .unverified)
    }

    private func claude(_ fields: String) -> String {
        #"{"session_id":"\#(claudeSession)",\#(fields)}"#
    }

    private func acp(_ session: String, _ fields: String) -> String {
        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"\#(session)","update":{\#(fields)}}}"#
    }
}

private extension ChatExchange {
    var children: [ChatSubagent] {
        events.compactMap { if case .subagentUpdated(let child) = $0 { child } else { nil } }
    }
}
