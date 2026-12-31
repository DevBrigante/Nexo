import Foundation

struct ClaudeStream: Sendable {
    let messageID: String
    let parent: UUID?
    var block: Int?
    var nextBlock = 0
    var isText = false
}

extension ChatAdapter {
    mutating func receiveClaude(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        switch try Wire.id(frame["type"]) {
        case "system" where frame["subtype"] as? String == "init" && phase == .opening:
            try sessionOpened(Wire.id(frame["session_id"]), into: &exchange)
        case "control_request":
            try claudeRequest(frame, into: &exchange)
        case "user", "assistant", "stream_event", "result":
            guard let session = nativeSessionID, active != nil,
                  try Wire.id(frame["session_id"]) == session else { return }
            let type = frame["type"] as? String
            if type == "user" {
                try claudeUser(frame, into: &exchange)
                return
            }
            if type == "result" {
                try claudeResult(frame, into: &exchange)
                return
            }
            // The echoed user UUID is the wire boundary. Claude result UUIDs identify frames.
            guard active?.turn.state != .submitted else { return }
            switch type {
            case "assistant":
                try claudeAssistant(frame, into: &exchange)
            case "stream_event":
                try claudePartial(frame, into: &exchange)
            default:
                break
            }
        default:
            break
        }
    }

    private mutating func claudeUser(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        guard let active, let message = frame["message"] as? WireObject, message["role"] as? String == "user" else { return }
        if Wire.flag(frame["isReplay"]) == true,
           let uuid = frame["uuid"] as? String, UUID(uuidString: uuid) == active.turn.userMessageID,
           frame["parent_tool_use_id"] == nil || frame["parent_tool_use_id"] is NSNull {
            try self.active?.accept(into: &exchange)
            return
        }
        guard active.turn.state != .submitted, let blocks = message["content"] as? [WireObject],
              let parent = try claudeParent(frame) else { return }
        guard blocks.count <= ActiveTurn.maximumItems else { throw ChatError.limitExceeded }
        for block in blocks where block["type"] as? String == "tool_result" {
            let id = try Wire.id(block["tool_use_id"])
            guard let original = self.active?.activities[id], original.parentID == parent.id else { continue }
            let state: ChatActivity.State = Wire.flag(block["is_error"]) == true ? .failed : .completed
            try self.active?.activity(id, kind: original.kind, state: state, parentID: original.parentID, into: &exchange)
        }
    }

    private mutating func claudeAssistant(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        guard let message = frame["message"] as? WireObject, let blocks = message["content"] as? [WireObject] else {
            throw ChatError.malformedLine
        }
        let messageID = try Wire.id(message["id"])
        guard let parent = try claudeParent(frame) else { return }
        guard blocks.count <= ActiveTurn.maximumItems else { throw ChatError.limitExceeded }
        var text = ""
        var hasText = false
        for block in blocks {
            switch try Wire.id(block["type"]) {
            case "text":
                guard active?.messages[messageID]?.completed != true else { continue }
                let part = try Wire.displayText(block["text"])
                guard part.utf8.count <= Wire.textLimit - text.utf8.count else { throw ChatError.limitExceeded }
                hasText = true
                text += part
            case "tool_use":
                try claudeTool(block, parent: parent.id, into: &exchange)
            default:
                break
            }
        }
        if hasText {
            try active?.run(into: &exchange)
            try active?.startMessage(messageID, parent: parent.id)
            guard active?.messages[messageID]?.parent == parent.id else { return }
            try active?.finishMessage(messageID, text: text, into: &exchange)
        }
    }

    private mutating func claudePartial(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        guard let event = frame["event"] as? WireObject else { throw ChatError.malformedLine }
        let type = try Wire.id(event["type"])
        guard ["message_start", "message_stop", "content_block_start", "content_block_delta", "content_block_stop"].contains(type),
              let parent = try claudeParent(frame) else { return }
        if let uuid = frame["uuid"] {
            guard claudeFrames.insert(try Wire.id(uuid)).inserted else { return }
        }
        if type == "message_start" {
            let id = try Wire.id((event["message"] as? WireObject)?["id"])
            guard active?.claudeStream == nil, active?.messages[id] == nil, !claudeMessages.contains(id) else { return }
            guard claudeMessages.count < ActiveTurn.maximumItems else { throw ChatError.limitExceeded }
            claudeMessages.insert(id)
            active?.claudeStream = ClaudeStream(messageID: id, parent: parent.id)
            try active?.run(into: &exchange)
            return
        }
        guard var stream = active?.claudeStream, stream.parent == parent.id else { return }
        if type == "message_stop" {
            guard stream.block == nil else { return }
            active?.claudeStream = nil
            return
        }
        guard case .number(let number) = WireID(event["index"]),
              (0..<Int64(ActiveTurn.maximumItems)).contains(number) else { throw ChatError.malformedLine }
        let index = Int(number)
        switch type {
        case "content_block_start":
            guard stream.block == nil, index == stream.nextBlock else { return }
            guard let block = event["content_block"] as? WireObject else { throw ChatError.malformedLine }
            let kind = try Wire.id(block["type"])
            stream.block = index
            stream.isText = kind == "text"
            if kind == "tool_use" { try claudeTool(block, parent: stream.parent, into: &exchange) }
            if stream.isText {
                let text = try Wire.displayText(block["text"])
                try active?.startMessage(stream.messageID, parent: stream.parent)
                try active?.delta(text, for: stream.messageID, into: &exchange)
            }
        case "content_block_delta":
            guard stream.block == index, stream.isText, let delta = event["delta"] as? WireObject,
                  delta["type"] as? String == "text_delta", active?.messages[stream.messageID]?.completed != true else { return }
            let text = try Wire.displayText(delta["text"])
            try active?.delta(text, for: stream.messageID, into: &exchange)
        case "content_block_stop":
            guard stream.block == index else { return }
            stream.block = nil
            stream.nextBlock += 1
        default:
            break
        }
        active?.claudeStream = stream
    }

    private struct ClaudeParent {
        let id: UUID?
    }

    private func claudeParent(_ frame: WireObject) throws -> ClaudeParent? {
        guard let parent = frame["parent_tool_use_id"], !(parent is NSNull) else { return ClaudeParent(id: nil) }
        guard let activity = active?.activities[try Wire.id(parent)] else { return nil }
        return ClaudeParent(id: activity.id)
    }

    private mutating func claudeTool(_ block: WireObject, parent: UUID?, into exchange: inout ChatExchange) throws {
        let id = try Wire.id(block["id"])
        let kind: ChatActivity.Kind
        switch try Wire.id(block["name"]) {
        case "Bash": kind = .command
        case "Edit", "Write", "MultiEdit", "NotebookEdit": kind = .fileEdit
        case "Glob", "Grep", "WebSearch", "WebFetch": kind = .search
        case "Agent", "Task": kind = .subagent
        default: kind = .tool
        }
        try active?.run(into: &exchange)
        try active?.activity(id, kind: kind, state: .running, parentID: parent, into: &exchange)
    }

    private mutating func claudeResult(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        guard claudeFrames.insert(try Wire.id(frame["uuid"])).inserted, active?.turn.state != .submitted else { return }
        let isError = Wire.flag(frame["is_error"])
        if frame["is_error"] != nil, isError == nil { throw ChatError.malformedLine }
        let state: ChatTurn.State
        switch try Wire.id(frame["subtype"]) {
        case "success": state = isError == true ? .failed : .completed
        case "error_during_execution", "error_max_turns", "error_max_budget_usd", "error_max_structured_output_retries":
            state = .failed
        default: throw ChatError.malformedLine
        }
        try complete(state, into: &exchange)
    }

    private mutating func claudeRequest(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        let requestID = try Wire.id(frame["request_id"])
        let id = WireID.string(requestID)
        guard try seeRequest(id) else { return }
        let request = frame["request"] as? WireObject
        guard request?["subtype"] as? String == "can_use_tool" else {
            try write(["type": "control_response", "response": [
                "subtype": "error", "request_id": requestID, "error": "Method not supported",
            ]], into: &exchange)
            return
        }
        let sessionMatches = frame["session_id"] == nil || frame["session_id"] as? String == nativeSessionID
        guard let active, active.turn.state != .submitted, sessionMatches else {
            try refuse(id, using: .claude, into: &exchange)
            return
        }
        let item = try? Wire.id(request?["tool_use_id"])
        let kind: ChatPermissionRequest.Kind
        switch request?["tool_name"] as? String {
        case "Bash": kind = .command
        case "Write", "Edit", "MultiEdit", "NotebookEdit": kind = .fileEdit
        default: kind = .tool
        }
        try registerPermission(id, kind: kind, refusal: .claude, item: item, into: &exchange)
    }
}
