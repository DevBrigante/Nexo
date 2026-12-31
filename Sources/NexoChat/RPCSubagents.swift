import Foundation

extension ChatAdapter {
    mutating func observeCodexCollaboration(
        _ item: WireObject, sender: String, turn: ChatTurn?, into exchange: inout ChatExchange
    ) {
        guard item["senderThreadId"] as? String == sender,
              let receivers = item["receiverThreadIds"] as? [String], receivers.count <= 128 else { return }
        let parent = children.byID[sender]
        let spawns = item["tool"] as? String == "spawnAgent"
        let states = item["agentsStates"] as? WireObject
        for id in receivers where id != sender && id != nativeSessionID && Wire.isID(id) {
            guard var child = children.announce(id, parent: parent, turn: turn, provider: .codex, existingOnly: !spawns)
            else { continue }
            if spawns {
                child.model.task = child.model.task ?? ChatSubagent.preview(item["prompt"])
            }
            let report = states?[id] as? WireObject
            let state: ChatSubagent.State?
            switch report?["status"] as? String {
            case "pendingInit" where child.model.state == .unknown: state = .pending
            case "running" where !child.model.state.isTerminal: state = .running
            case "completed": state = .completed
            case "errored": state = .failed
            case "interrupted": state = .stopped
            case "shutdown", "notFound": state = .unknown
            default: state = nil
            }
            if let state, child.run == nil, !child.model.state.isTerminal { child.model.state = state }
            if state?.isTerminal == true, child.model.state == state {
                child.model.result = child.model.result ?? ChatSubagent.preview(report?["message"])
            }
            children.save(child, into: &exchange)
        }
    }

    mutating func observeCodexChild(_ method: String, _ params: WireObject, into exchange: inout ChatExchange) -> Bool {
        let thread = params["thread"] as? WireObject
        guard let id = try? Wire.id(params["threadId"] ?? thread?["id"]), id != nativeSessionID else { return false }
        let parentID = try? Wire.id(thread?["parentThreadId"])
        let parent = parentID.flatMap { children.byID[$0] }
        let announced = method == "thread/started" && parentID != nil && (parentID == nativeSessionID || parent != nil)
        if method == "thread/started", let existing = children.byID[id], let parentID,
           existing.model.parentID != parent?.model.id || (parent == nil && parentID != nativeSessionID) { return true }
        guard var child = children.edit(id) ?? (announced ? children.announce(
            id, parent: parent, turn: active?.turn, provider: .codex
        ) : nil) else { return false }
        let turn = params["turn"] as? WireObject
        let turnID = try? Wire.id(params["turnId"] ?? turn?["id"])
        switch method {
        case "thread/started":
            guard thread?["id"] as? String == id else { break }
            child.model.name = ChatSubagent.preview(thread?["agentNickname"], limit: 256) ?? ChatSubagent.preview(thread?["name"], limit: 256)
            child.model.agentType = ChatSubagent.preview(thread?["agentRole"], limit: 256)
            child.model.configuredModel = ChatSubagent.preview(thread?["model"], limit: 256)
            child.model.configuredReasoningEffort = ChatSubagent.preview(thread?["reasoningEffort"], limit: 256)
        case "turn/started":
            guard let turnID, turn?["status"] as? String == "inProgress" else { break }
            let changesRun = child.run != turnID
            if adoptCodexRun(turnID, child: &child, startsNew: true), changesRun {
                child.finishDrafts(into: &exchange)
            }
        case "thread/status/changed":
            let status = params["status"] as? WireObject
            if status?["type"] as? String == "active", !child.model.state.isTerminal {
                let flags = status?["activeFlags"] as? [String] ?? []
                child.model.state = flags.contains("waitingOnApproval") || flags.contains("waitingOnUserInput") ? .waiting : .running
            }
        case "turn/completed":
            guard let turnID, let status = turn?["status"] as? String, ["completed", "failed", "interrupted"].contains(status),
                  adoptCodexRun(turnID, child: &child), !child.model.state.isTerminal else { break }
            child.finishDrafts(into: &exchange)
            switch turn?["status"] as? String {
            case "completed": child.model.state = .completed
            case "failed": child.model.state = .failed
            case "interrupted": child.model.state = .stopped
            default: break
            }
        case "item/agentMessage/delta":
            guard let turnID, let item = try? Wire.id(params["itemId"]), params["delta"] is String,
                  adoptCodexRun(turnID, child: &child), !child.model.state.isTerminal else { break }
            child.delta("item:" + turnID + ":" + item, text: SubagentObserver.displayText(params["delta"]), into: &exchange)
        case "item/started", "item/completed":
            guard let turnID, let item = params["item"] as? WireObject, let key = try? Wire.id(item["id"]),
                  let type = item["type"] as? String,
                  ["agentMessage", "collabAgentToolCall", "commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch"].contains(type),
                  adoptCodexRun(turnID, child: &child) else { break }
            let completed = method == "item/completed"
            if !completed, type != "agentMessage" { child.finishDrafts(into: &exchange) }
            switch item["type"] as? String {
            case "agentMessage" where completed:
                child.snapshot("item:" + turnID + ":" + key, text: SubagentObserver.displayText(item["text"]), role: .assistant, into: &exchange)
            case "collabAgentToolCall":
                observeCodexCollaboration(item, sender: id, turn: nil, into: &exchange)
            case "commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "webSearch":
                let type = item["type"] as? String
                let kind: ChatActivity.Kind = type == "commandExecution" ? .command : (type == "fileChange" ? .fileEdit : .tool)
                if let state = Self.childToolState(item["status"], completed: completed) {
                    child.tool(key, kind: kind, label: ChatSubagent.preview(item["tool"] ?? type, limit: 256), state: state,
                               into: &exchange)
                }
            default: break
            }
        default: return false
        }
        children.save(child, into: &exchange)
        return true
    }

    func adoptCodexRun(_ id: String, child: inout SubagentObserver.Child, startsNew: Bool = false) -> Bool {
        if child.run == id { return true }
        let previousRun = child.run
        guard previousRun == nil || startsNew, child.startRun(id) else { return false }
        if startsNew || !child.model.state.isTerminal {
            child.model.state = .running
            child.model.result = nil
            if previousRun != nil || child.model.endedAt != nil { child.model.startedAt = nil }
            child.model.endedAt = nil
        }
        return true
    }

    mutating func observeACPChild(_ method: String, _ params: WireObject, into exchange: inout ChatExchange) -> Bool {
        guard observeACPSubagents, method == "session/update", let root = nativeSessionID,
              let session = try? Wire.id(params["sessionId"]), let update = params["update"] as? WireObject else { return false }
        let owner = children.byID[session]
        if update["sessionUpdate"] as? String == "subagent_update" {
            guard session == root || owner != nil, let id = try? Wire.id(update["sessionId"]),
                  id != root, id != session,
                  var child = children.announce(id, parent: owner, turn: active?.turn, provider: .antigravity) else { return true }
            if update["title"] != nil { child.model.name = ChatSubagent.preview(update["title"]) }
            if update["description"] != nil { child.model.agentType = ChatSubagent.preview(update["description"]) }
            if let report = update["state"] as? WireObject {
                switch report["state"] as? String {
                case "running":
                    if child.model.state.isTerminal || child.model.state == .idle {
                        child.model.result = nil
                        child.model.startedAt = nil
                        child.model.endedAt = nil
                    }
                    child.model.state = .running
                case "requires_action": child.model.state = .waiting
                case "idle":
                    switch report["stopReason"] as? String {
                    case "end_turn": child.model.state = .completed
                    case "error", "refusal": child.model.state = .failed
                    case "cancelled": child.model.state = .stopped
                    default: child.model.state = .idle
                    }
                    child.finishDrafts(into: &exchange)
                    child.acpMessage = nil
                case "unknown": child.model.state = .unknown
                default: break
                }
            } else if update["state"] is NSNull { child.model.state = .unknown }
            children.save(child, into: &exchange)
            return true
        }
        guard var child = children.edit(session) else { return session != root }
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            let text = SubagentObserver.text([update["content"] as? WireObject ?? [:]])
            let key: String
            if let message = try? Wire.id(update["messageId"]) {
                key = "message:" + message
            } else if let current = child.acpMessage, current.hasPrefix("chunk:") {
                key = current
            } else {
                key = "chunk:\(child.nextAnonymousMessage)"
                child.nextAnonymousMessage += 1
            }
            if let previous = child.acpMessage, previous != key { child.finishDraft(previous, into: &exchange) }
            child.acpMessage = key
            child.delta(key, text: text, into: &exchange)
        case "tool_call", "tool_call_update":
            guard let key = try? Wire.id(update["toolCallId"]) else { break }
            let starts = update["sessionUpdate"] as? String == "tool_call"
            if starts, let previous = child.acpMessage, previous.hasPrefix("chunk:") {
                child.finishDraft(previous, into: &exchange)
                child.acpMessage = nil
            }
            let state: ChatActivity.State?
            switch update["status"] as? String {
            case "pending": state = .pending
            case "in_progress": state = .running
            case "completed": state = .completed
            case "failed": state = .failed
            default: state = nil
            }
            if let state {
                let kind: ChatActivity.Kind
                switch update["kind"] as? String {
                case "execute": kind = .command
                case "edit", "delete", "move": kind = .fileEdit
                case "search", "fetch": kind = .search
                default: kind = .tool
                }
                child.tool(key, kind: kind, label: nil, state: state, into: &exchange)
            }
        case "config_option_update":
            if let options = update["configOptions"] as? [WireObject], options.count <= 64 {
                for option in options {
                    switch option["category"] as? String {
                    case "model": child.model.configuredModel = ChatSubagent.preview(option["currentValue"], limit: 256)
                    case "thought_level":
                        child.model.configuredReasoningEffort = ChatSubagent.preview(option["currentValue"], limit: 256)
                    default: break
                    }
                }
            }
        default: break
        }
        children.save(child, into: &exchange)
        return true
    }

    private static func childToolState(_ wireStatus: Any?, completed: Bool) -> ChatActivity.State? {
        switch wireStatus as? String {
        case "inProgress": .running
        case "completed": .completed
        case "failed", "declined": .failed
        case "interrupted": .interrupted
        case nil where !completed: .running
        default: nil
        }
    }
}
