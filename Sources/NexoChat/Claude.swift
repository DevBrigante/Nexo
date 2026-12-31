import Foundation

struct ClaudeStream: Sendable {
    let messageID: String
    let parent: UUID?
    var block: Int?
    var nextBlock = 0
    var textBlock: Int?
    var nextTextBlock = 0
    var recentFrames: [String] = []

    mutating func sees(_ id: String) -> Bool {
        guard !recentFrames.contains(id) else { return false }
        if recentFrames.count == 64 { recentFrames.removeFirst() }
        recentFrames.append(id)
        return true
    }
}

struct ClaudeText: Sendable {
    struct Block: Sendable {
        var streamed = ""
        var full: String?

        var text: String { full ?? streamed }
    }

    var blocks: [Block] = []
    var nextFullBlock = 0
    var visibleBytes = 0
    var lastUnidentifiedSnapshot: [String]?

    var finalText: String { blocks.lazy.map(\.text).joined() }
}

extension ActiveTurn {
    mutating func claudeBlock(
        _ number: Int, message key: String, text: String, isSnapshot: Bool, into exchange: inout ChatExchange
    ) throws {
        guard number < Self.maximumItems else { throw ChatError.limitExceeded }
        var assembled = claudeText[key] ?? ClaudeText()
        while assembled.blocks.count <= number { assembled.blocks.append(ClaudeText.Block()) }
        var block = assembled.blocks[number]
        if !isSnapshot && block.full != nil { return }
        let previousBytes = block.text.utf8.count
        let newBytes = isSnapshot ? text.utf8.count : previousBytes + text.utf8.count
        let additional = max(0, newBytes - previousBytes)
        guard newBytes - previousBytes <= Wire.textLimit - assembled.visibleBytes,
              additional <= ChatAdapter.maximumTurnBytes - claudeTextBytes else { throw ChatError.limitExceeded }
        if isSnapshot {
            block.full = text
            block.streamed = ""
            assembled.nextFullBlock = number + 1
        } else {
            block.streamed += text
        }
        claudeTextBytes += additional
        assembled.visibleBytes += newBytes - previousBytes
        assembled.blocks[number] = block
        claudeText[key] = assembled
        if !isSnapshot || previousBytes == 0 {
            try delta(text, for: key, into: &exchange)
        }
    }
}

extension ChatAdapter {
    mutating func receiveClaude(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        switch try Wire.id(frame["type"]) {
        case "system" where frame["subtype"] as? String == "init" && phase == .opening:
            try sessionOpened(Wire.id(frame["session_id"]), into: &exchange)
        case "control_request":
            try claudeRequest(frame, into: &exchange)
        case "control_cancel_request":
            if let session = frame["session_id"], session as? String != nativeSessionID { return }
            let id = WireID.string(try Wire.id(frame["request_id"]))
            resolveServerPermission(id, outcome: .cancelled, into: &exchange)
        case "control_response":
            if let session = frame["session_id"], session as? String != nativeSessionID { return }
            guard let response = frame["response"] as? WireObject, response["subtype"] as? String == "success",
                  let id = try? Wire.id(response["request_id"]) else { return }
            resolveServerPermission(.string(id), requireSent: true, outcome: .confirmed, into: &exchange)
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
        guard blocks.count <= ActiveTurn.maximumItems else { throw ChatError.limitExceeded }
        guard let parent = try claudeParent(frame) else { return }
        if let previous = active?.messages[messageID], previous.parent != parent.id { return }
        let frameID = try frame["uuid"].map(Wire.id)
        if let frameID, claudeSnapshots.contains(frameID) { return }
        if let hint = claudeFailure(frame["error"]) { active?.claudeFailureHint = hint }

        var texts: [String] = []
        var bytes = 0
        for block in blocks {
            switch try Wire.id(block["type"]) {
            case "text":
                let text = try Wire.displayText(block["text"])
                guard text.utf8.count <= Wire.textLimit - bytes else { throw ChatError.limitExceeded }
                bytes += text.utf8.count
                texts.append(text)
            case "tool_use":
                try claudeTool(block, parent: parent.id, into: &exchange)
            default:
                break
            }
        }
        guard !texts.isEmpty else { return }
        if let frameID {
            try active?.retainRecord(frameID)
            claudeSnapshots.insert(frameID)
        } else if active?.claudeText[messageID]?.lastUnidentifiedSnapshot == texts {
            return
        }
        try active?.run(into: &exchange)
        try active?.startMessage(messageID, parent: parent.id)
        for text in texts {
            let index = active?.claudeText[messageID]?.nextFullBlock ?? 0
            try active?.claudeBlock(index, message: messageID, text: text, isSnapshot: true, into: &exchange)
        }
        if frameID == nil { active?.claudeText[messageID]?.lastUnidentifiedSnapshot = texts }
    }

    private mutating func claudePartial(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        guard let event = frame["event"] as? WireObject else { throw ChatError.malformedLine }
        let type = try Wire.id(event["type"])
        guard ["message_start", "message_stop", "content_block_start", "content_block_delta", "content_block_stop"].contains(type),
              let parent = try claudeParent(frame) else { return }
        if type == "message_start" {
            let id = try Wire.id((event["message"] as? WireObject)?["id"])
            guard active?.claudeStream == nil, !claudeMessages.contains(id) else { return }
            try active?.retainRecord(id)
            claudeMessages.insert(id)
            active?.claudeStream = ClaudeStream(messageID: id, parent: parent.id)
            try active?.run(into: &exchange)
            return
        }
        guard var stream = active?.claudeStream, stream.parent == parent.id else { return }
        if let uuid = frame["uuid"], try !stream.sees(Wire.id(uuid)) { return }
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
            if kind == "tool_use" { try claudeTool(block, parent: stream.parent, into: &exchange) }
            if kind == "text" {
                stream.textBlock = stream.nextTextBlock
                stream.nextTextBlock += 1
                let text = try Wire.displayText(block["text"])
                try active?.startMessage(stream.messageID, parent: stream.parent)
                try active?.claudeBlock(stream.nextTextBlock - 1, message: stream.messageID, text: text, isSnapshot: false, into: &exchange)
            }
        case "content_block_delta":
            guard stream.block == index, let textBlock = stream.textBlock, let delta = event["delta"] as? WireObject,
                  delta["type"] as? String == "text_delta" else { return }
            let text = try Wire.displayText(delta["text"])
            try active?.claudeBlock(textBlock, message: stream.messageID, text: text, isSnapshot: false, into: &exchange)
        case "content_block_stop":
            guard stream.block == index else { return }
            stream.block = nil
            stream.textBlock = nil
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

    private func claudeFailure(_ error: Any?) -> ChatTurn.FailureReason? {
        switch error as? String {
        case "authentication_failed": .authentication
        case "billing_error", "rate_limit", "error_max_turns", "error_max_budget_usd", "error_max_structured_output_retries": .limit
        default: nil
        }
    }

    private mutating func claudeResult(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        let id = try Wire.id(frame["uuid"])
        guard !claudeResults.contains(id) else { return }
        let isError = Wire.flag(frame["is_error"])
        if frame["is_error"] != nil, isError == nil { throw ChatError.malformedLine }
        let subtype = try Wire.id(frame["subtype"])
        let documentedFailure = claudeFailure(subtype)
        if isError == true || documentedFailure != nil || subtype == "error_during_execution" {
            let reason = documentedFailure ?? active?.claudeFailureHint ?? .other
            try complete(.failed, reason: reason, into: &exchange)
        } else if active?.turn.state == .submitted {
            guard claudeResults.count < ActiveTurn.maximumItems else { throw ChatError.limitExceeded }
            claudeResults.insert(id)
        } else if subtype == "success" {
            try complete(.completed, into: &exchange)
        } else {
            throw ChatError.malformedLine
        }
    }

    private mutating func claudeRequest(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        let requestID = try Wire.id(frame["request_id"])
        let id = WireID.string(requestID)
        guard !hasSeenRequest(id) else { return }
        let request = frame["request"] as? WireObject
        guard request?["subtype"] as? String == "can_use_tool" else {
            try write(["type": "control_response", "response": [
                "subtype": "error", "request_id": requestID, "error": "Method not supported",
            ]], into: &exchange)
            retireServerRequest(id)
            return
        }
        let sessionMatches = frame["session_id"] == nil || frame["session_id"] as? String == nativeSessionID
        guard nativeSessionID != nil, let active, active.turn.state != .submitted, sessionMatches else {
            try refuse(id, using: .claude, into: &exchange)
            return
        }
        let item = try? Wire.id(request?["tool_use_id"])
        let toolName = request?["tool_name"] as? String
        let kind: ChatPermissionRequest.Kind
        switch toolName {
        case "Bash": kind = .command
        case "Write", "Edit", "MultiEdit", "NotebookEdit": kind = .fileEdit
        default: kind = .tool
        }
        let input = request?["input"] as? WireObject ?? [:]
        let command = input["command"] as? String
        let cwd = request?["cwd"] as? String ?? input["cwd"] as? String
        let summary = request?["description"] as? String ?? input["description"] as? String
        let sandboxOverride = input["dangerouslyDisableSandbox"]
        let child = (try? Wire.id(request?["agent_id"])).flatMap { children.byID[$0] }
        let complete = (request?["agent_id"] == nil || child != nil) && kind == .command && command?.isEmpty == false && cwd?.hasPrefix("/") == true
            && Wire.hasOnlyFields(request ?? [:], ["subtype", "tool_name", "tool_use_id", "input", "cwd", "description", "agent_id"])
            && Wire.hasOnlyFields(input, ["command", "cwd", "description", "dangerouslyDisableSandbox"])
            && (sandboxOverride == nil || sandboxOverride is NSNull || Wire.flag(sandboxOverride) == false)
            && Wire.isOptionalText(request?["cwd"]) && Wire.isOptionalText(input["cwd"])
            && Wire.isOptionalText(request?["description"]) && Wire.isOptionalText(input["description"])
            && (input["cwd"] as? String).map { $0 == cwd } != false
            && (input["description"] as? String).map { $0 == summary } != false
        let details = ChatPermissionRequest.Details(
            toolName: toolName, command: command,
            changeSummary: input["patch"] as? String ?? summary ?? input["file_path"] as? String,
            workingDirectory: cwd,
            options: [permissionOption("deny", .rejectOnce), permissionOption("allow", .allowOnce)],
            isIncomplete: !complete
        )
        try registerPermission(id, kind: kind, refusal: .claude, item: item, details: details, child: child,
                               sourceThread: request?["agent_id"] != nil && child == nil ? nativeSessionID : nil, into: &exchange)
    }
}
