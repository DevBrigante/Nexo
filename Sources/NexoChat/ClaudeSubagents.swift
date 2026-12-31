import Foundation

struct ClaudeTaskRun: Hashable, Sendable {
    let task: String
    let run: String?
}

struct ClaudeTaskEnd: Sendable {
    let state: ChatSubagent.State
    let date: Date?
}

extension ChatAdapter {
    mutating func observeClaudeChild(_ frame: WireObject, line: Data, into exchange: inout ChatExchange) throws -> Bool {
        guard let session = nativeSessionID, frame["session_id"] as? String == session else { return false }
        if frame["type"] as? String == "system", let subtype = frame["subtype"] as? String,
           ["task_started", "task_progress", "task_updated", "task_notification", "background_tasks_changed"].contains(subtype) {
            if subtype == "background_tasks_changed" {
                observeClaudeBackgroundTasks(frame, into: &exchange)
            } else {
                claudeTask(frame, subtype: subtype, into: &exchange)
                if subtype == "task_started", let call = try? Wire.id(frame["tool_use_id"]), children.claudeCalls[call] != nil {
                    let pending = claudeUnattributed.filter { $0.call == call }
                    claudeUnattributed.removeAll { $0.call == call }
                    for entry in pending {
                        claudeUnattributedBytes -= entry.line.count
                        if let buffered = try? Wire.decode(entry.line) {
                            _ = try observeClaudeChild(buffered, line: entry.line, into: &exchange)
                        }
                    }
                }
            }
            return true
        }
        guard let call = try? Wire.id(frame["parent_tool_use_id"]),
              let type = frame["type"] as? String, ["assistant", "user", "stream_event"].contains(type) else { return false }
        if type == "stream_event" { return true }
        let claimed = frame["agent_id"]
        if let owner = children.claudeCalls[call],
           (claimed != nil && claimed as? String != owner) || (claimed == nil && children.retiredClaudeCalls.contains(call)) {
            if let turnID = active?.turn.id ?? children.byID[owner]?.model.turnID ?? lastClaudeTurnID {
                exchange.events.append(.unattributedSubagentActivity(turnID: turnID))
            }
            return true
        }
        guard let id = children.claudeCalls[call], var child = children.edit(id) else {
            if let turn = active?.turn, turn.state != .submitted {
                if claudeUnattributed.count < 128, line.count <= (512 << 10) - claudeUnattributedBytes {
                    claudeUnattributed.append((call, line))
                    claudeUnattributedBytes += line.count
                } else {
                    if claudeDroppedCalls.count < ActiveTurn.maximumItems { claudeDroppedCalls.insert(call) }
                    exchange.events.append(.unattributedSubagentActivity(turnID: turn.id))
                }
            } else if active == nil, let turnID = lastClaudeTurnID {
                exchange.events.append(.unattributedSubagentActivity(turnID: turnID))
            }
            return true
        }
        guard let message = frame["message"] as? WireObject else { return true }
        let role: ChatMessage.Role = frame["type"] as? String == "assistant" ? .assistant : .delegator
        if role == .assistant {
            child.model.model = ChatSubagent.preview(message["model"], limit: 256) ?? child.model.model
        }
        if let key = try? Wire.id(frame["uuid"] ?? message["id"]) {
            let text = SubagentObserver.text(message["content"])
            child.snapshot("message:" + key, text: text, role: role, into: &exchange)
        }
        if let blocks = message["content"] as? [WireObject], blocks.count <= ActiveTurn.maximumItems {
            for block in blocks {
                if role == .assistant, block["type"] as? String == "tool_use",
                   let key = try? Wire.id(block["id"]), let name = try? Wire.id(block["name"]) {
                    let kind: ChatActivity.Kind
                    switch name {
                    case "Agent", "Task": kind = .subagent
                    case "Bash": kind = .command
                    case "Edit", "Write", "MultiEdit", "NotebookEdit": kind = .fileEdit
                    case "Glob", "Grep", "WebFetch", "WebSearch": kind = .search
                    default: kind = .tool
                    }
                    if child.activeClaudeTools.count < ActiveTurn.maximumItems, child.tools[key]?.state != .completed,
                       child.tools[key]?.state != .failed {
                        child.activeClaudeTools.insert(key)
                    }
                    child.tool(key, kind: kind, label: name, state: .running, into: &exchange)
                } else if role == .delegator, block["type"] as? String == "tool_result",
                          let key = try? Wire.id(block["tool_use_id"]) {
                    child.activeClaudeTools.remove(key)
                    if child.tools[key] != nil {
                        child.tool(key, kind: nil, label: nil, state: Wire.flag(block["is_error"]) == true ? .failed : .completed,
                                   into: &exchange)
                    }
                }
            }
        }
        children.save(child, into: &exchange)
        return true
    }

    private mutating func observeClaudeBackgroundTasks(_ frame: WireObject, into exchange: inout ChatExchange) {
        guard let tasks = frame["tasks"] as? [WireObject], tasks.count <= ActiveTurn.maximumItems else { return }
        // Membership in the live set confirms that a known run is still being tracked, not its work state.
        for task in tasks where task["task_type"] as? String == "local_agent" {
            guard let id = try? Wire.id(task["task_id"]), var child = children.byID[id], !child.model.state.isTerminal,
                  (try? Wire.id(task["run_id"])) == child.run else { continue }
            child.model.isBackground = true
            children.save(child, into: &exchange)
        }
    }

    private mutating func claudeTask(_ frame: WireObject, subtype: String, into exchange: inout ChatExchange) {
        guard let id = try? Wire.id(frame["task_id"]), Wire.flag(frame["ambient"]) != true else { return }
        let run = try? Wire.id(frame["run_id"])
        if subtype == "task_started" {
            let existing = children.byID[id]
            guard frame["task_type"] as? String == "local_agent",
                  let call = (try? Wire.id(frame["tool_use_id"])) ?? existing?.claudeCall,
                  !children.retiredClaudeCalls.contains(call), children.claudeCalls[call].map({ $0 == id }) != false else { return }
            let parent: SubagentObserver.Child?
            if let rawParent = frame["parent_task_id"], !(rawParent is NSNull) {
                guard let parentID = try? Wire.id(rawParent), let known = children.byID[parentID] else { return }
                parent = known
            } else {
                parent = existing?.model.parentID.flatMap { id in children.byID.values.first { $0.model.id == id } }
            }
            if existing == nil {
                if let parent {
                    guard parent.activeClaudeTools.contains(call) else { return }
                } else {
                    guard let active, active.turn.state != .submitted,
                          let tool = active.activities[call], tool.state == .running, tool.parentID == nil else { return }
                }
            }
            guard var child = children.announce(id, parent: parent, turn: active?.turn, provider: .claudeCode) else { return }
            if let run {
                guard child.startRun(run) else { return }
            } else {
                guard child.claudeCall != call, child.run == nil else { return }
            }
            child.claudeCall = call
            if claudeDroppedCalls.remove(call) != nil { child.model.transcriptIncomplete = true }
            child.model.name = ChatSubagent.preview(frame["description"])
            child.model.agentType = ChatSubagent.preview(frame["subagent_type"], limit: 256)
            child.model.task = ChatSubagent.preview(frame["prompt"])
            child.model.result = nil
            child.model.isBackground = Wire.flag(frame["is_backgrounded"])
            child.model.startedAt = SubagentObserver.isoDate(frame["written_at"])
            child.model.endedAt = nil
            child.model.state = .running
            let early = earlyClaudeEnds.removeValue(forKey: ClaudeTaskRun(task: id, run: run))
                ?? (existing == nil ? earlyClaudeEnds.removeValue(forKey: ClaudeTaskRun(task: id, run: nil)) : nil)
            if let early {
                child.model.state = early.state
                child.model.endedAt = early.date
            }
            children.save(child, into: &exchange)
            return
        }

        guard var child = children.edit(id), run == nil || child.run == run else {
            let taskType = frame["task_type"] as? String
            if subtype == "task_updated", (taskType == nil || taskType == "local_agent"),
               active != nil, earlyClaudeEnds.count < 128,
               run.map({ children.byID[id]?.seenRuns.contains($0) != true }) != false,
               let patch = frame["patch"] as? WireObject, let state = Self.claudeTerminalState(patch["status"]) {
                let key = ClaudeTaskRun(task: id, run: run)
                if earlyClaudeEnds[key] == nil {
                    earlyClaudeEnds[key] = ClaudeTaskEnd(state: state, date: Self.claudeEndDate(patch["end_time"]))
                }
            }
            return
        }
        if subtype == "task_notification", frame["reason"] as? String == "unfinished_at_resume" {
            guard !child.model.state.isTerminal else { return }
            // This notification explicitly says the provider did not observe the outcome.
            child.model.state = .unknown
            child.model.endedAt = nil
            children.save(child, into: &exchange)
            return
        }
        let patch = frame["patch"] as? WireObject
        let terminal = child.model.state.isTerminal
        if subtype == "task_progress", !terminal { child.model.state = .running }
        let status = (patch?["status"] ?? frame["status"]) as? String
        switch status {
        case "running" where !terminal: child.model.state = .running
        case "completed" where !terminal: child.model.state = .completed
        case "failed" where !terminal: child.model.state = .failed
        case "stopped" where !terminal, "killed" where !terminal: child.model.state = .stopped
        case "pending" where !terminal && child.model.state != .running: child.model.state = .pending
        default: break
        }
        if let background = Wire.flag(patch?["is_backgrounded"]) { child.model.isBackground = background }
        if child.model.state.isTerminal, let end = Self.claudeEndDate(patch?["end_time"]) { child.model.endedAt = end }
        if subtype == "task_notification", child.model.state.isTerminal {
            child.model.result = ChatSubagent.preview(frame["summary"]) ?? child.model.result
            child.model.endedAt = child.model.endedAt ?? SubagentObserver.isoDate(frame["written_at"])
        }
        children.save(child, into: &exchange)
    }

    private static func claudeEndDate(_ field: Any?) -> Date? {
        guard case .number(let milliseconds) = WireID(field), milliseconds > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    private static func claudeTerminalState(_ field: Any?) -> ChatSubagent.State? {
        switch field as? String {
        case "completed": .completed
        case "failed": .failed
        case "stopped", "killed": .stopped
        default: nil
        }
    }
}
