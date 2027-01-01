import Foundation

enum ClaudeSelectionStep: Sendable {
    case initialize, model, settings
}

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
    private func claudeMode(_ mode: ChatPermissionMode) -> String {
        switch mode {
        case .ask: "default"
        case .acceptEdits: "acceptEdits"
        case .fullAccess: "bypassPermissions"
        }
    }

    /// Use only with the fresh Claude process that owns this adapter.
    package var claudeSelectionArguments: [String]? {
        guard provider == .claudeCode, phase == .fresh, canOpenControlledSession, let selection = requestedSelection else { return nil }
        var arguments = ["--permission-mode", claudeMode(selection.permissionMode), "--permission-prompt-tool", "stdio"]
        if selection.permissionMode == .fullAccess { arguments.append("--allow-dangerously-skip-permissions") }
        if let model = selection.modelID { arguments += ["--model", model] }
        if let effort = selection.effort { arguments += ["--effort", effort] }
        return arguments
    }

    mutating func initializeClaude(into exchange: inout ChatExchange) throws {
        try requestClaudeSelection(.initialize, ["subtype": "initialize"], into: &exchange)
    }

    private mutating func requestClaudeSelection(
        _ step: ClaudeSelectionStep, _ fields: WireObject, into exchange: inout ChatExchange
    ) throws {
        let id = "nexo-" + UUID().uuidString.lowercased()
        try write([
            "type": "control_request", "request_id": id, "request": fields,
        ], into: &exchange)
        claudeSelectionRequest = (id, step)
    }

    mutating func sendClaudeInterrupt(into exchange: inout ChatExchange) throws {
        let id = "nexo-" + UUID().uuidString.lowercased()
        try write(["type": "control_request", "request_id": id, "request": ["subtype": "interrupt"]], into: &exchange)
        active?.claudeInterruptRequestID = id
    }

    private mutating func handleClaudeSelection(
        _ step: ClaudeSelectionStep, response: WireObject, into exchange: inout ChatExchange
    ) throws {
        guard let requestedSelection else { return }
        switch response["subtype"] as? String {
        case "success": break
        case "error":
            claudeSelectionRequest = nil
            finishSelection(nil, into: &exchange)
            return
        default: return
        }
        claudeSelectionRequest = nil
        switch step {
        case .initialize:
            if controlEvidence?.skills == true, let list = ChatSkillList.claude(response["response"] as? WireObject) {
                exchange.events.append(.skillsAnnounced(list))
            }
            if let model = requestedSelection.modelID {
                try requestClaudeSelection(.model, ["subtype": "set_model", "model": model], into: &exchange)
            } else {
                try requestClaudeSelection(.settings, ["subtype": "get_settings"], into: &exchange)
            }
        case .model:
            try requestClaudeSelection(.settings, ["subtype": "get_settings"], into: &exchange)
        case .settings:
            let settings = (response["response"] as? WireObject)?["applied"] as? WireObject
            confirmClaudeSelection(settings, requested: requestedSelection, into: &exchange)
        }
    }

    private mutating func confirmClaudeSelection(_ settings: WireObject?, requested: ChatSelection, into exchange: inout ChatExchange) {
        let effort = try? Wire.id(settings?["effort"])
        guard settings?["permissionMode"] as? String == claudeMode(requested.permissionMode),
              let model = try? Wire.id(settings?["model"]), requested.modelID.map({ $0 == model }) ?? true,
              settings?["effort"] == nil || settings?["effort"] is NSNull || effort != nil,
              requested.effort.map({ $0 == effort }) ?? true else {
            finishSelection(nil, into: &exchange)
            return
        }
        let effective = ChatSelection(modelID: model, effort: effort, permissionMode: requested.permissionMode)
        finishSelection(effective.isValid ? effective : nil, into: &exchange)
    }

    mutating func receiveClaude(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        switch try Wire.id(frame["type"]) {
        case "system" where frame["subtype"] as? String == "init" && phase == .opening:
            try sessionOpened(Wire.id(frame["session_id"]), into: &exchange)
        case "system" where frame["subtype"] as? String == "status":
            claudeStatus(frame, into: &exchange)
        case "system" where frame["subtype"] as? String == "compact_boundary":
            claudeBoundary(frame, into: &exchange)
        case "rate_limit_event":
            guard controlEvidence?.usage == true, let session = nativeSessionID, frame["session_id"] as? String == session,
                  let window = (frame["rate_limit_info"] as? WireObject).flatMap(ChatUsageReader.claude) else { return }
            exchange.events.append(.usageObserved(window))
        case "control_request":
            try claudeRequest(frame, into: &exchange)
        case "control_cancel_request":
            if let session = frame["session_id"], session as? String != nativeSessionID { return }
            let id = WireID.string(try Wire.id(frame["request_id"]))
            let attempted = active?.permissions.values.contains { $0.id == id && $0.sent } == true
            resolveServerPermission(id, outcome: attempted ? .unconfirmed : .cancelled, into: &exchange)
        case "control_response":
            if let session = frame["session_id"], session as? String != (nativeSessionID ?? opening?.expectedID) { return }
            guard let response = frame["response"] as? WireObject,
                  let id = try? Wire.id(response["request_id"]) else { return }
            let subtype = response["subtype"] as? String
            if let selection = claudeSelectionRequest, id == selection.id {
                try handleClaudeSelection(selection.step, response: response, into: &exchange)
            } else if id == claudeContextRequest {
                claudeContext(response, into: &exchange)
            } else if let active, id == active.claudeInterruptRequestID {
                if subtype == "error" { exchange.events.append(.interruptionRejected(turnID: active.turn.id)) }
                if subtype == "success" || subtype == "error" { self.active?.claudeInterruptRequestID = nil }
            } else if let choice = active?.permissions.values.first(where: { $0.id == .string(id) })?.sentOption {
                if subtype == "error" {
                    resolveServerPermission(.string(id), requireSent: true, outcome: .unconfirmed, into: &exchange)
                } else if subtype == "success", let behavior = (response["response"] as? WireObject)?["behavior"] as? String {
                    let expected = choice == .allowOnce ? "allow" : "deny"
                    resolveServerPermission(.string(id), requireSent: true, outcome: behavior == expected ? .confirmed : .unconfirmed,
                                            into: &exchange)
                }
            }
        case "result":
            let session = nativeSessionID ?? (confirmedSelection == nil ? nil : opening?.expectedID)
            guard let session, active != nil || compaction != nil, try Wire.id(frame["session_id"]) == session else { return }
            try claudeResult(frame, into: &exchange)
        case "user", "assistant", "stream_event":
            guard let session = nativeSessionID, active != nil,
                  try Wire.id(frame["session_id"]) == session else { return }
            let type = frame["type"] as? String
            if type == "user" {
                try claudeUser(frame, into: &exchange)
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
        case "context_window_exceeded", "prompt_too_long": .contextFull
        case "billing_error", "usage_limit": .quota
        case "rate_limit", "error_max_turns", "error_max_budget_usd", "error_max_structured_output_retries": .limit
        default: nil
        }
    }

    private mutating func claudeResult(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        let id = try Wire.id(frame["uuid"])
        guard !claudeResults.contains(id) else { return }
        let isError = Wire.flag(frame["is_error"])
        if frame["is_error"] != nil, isError == nil { throw ChatError.malformedLine }
        let subtype = try Wire.id(frame["subtype"])
        let documentedFailure = claudeFailure(subtype) ?? claudeFailure(frame["terminal_reason"])
        if compaction?.isRequested == true {
            finishRequestedCompaction(reason: documentedFailure, into: &exchange)
            try requestClaudeContext(into: &exchange)
            return
        }
        if frame["terminal_reason"] as? String == "aborted_streaming", active?.interruptionRequested == true {
            try active?.accept(into: &exchange)
            try complete(.interrupted, into: &exchange)
        } else if isError == true || documentedFailure != nil || subtype == "error_during_execution" {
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
        if active == nil { try requestClaudeContext(into: &exchange) }
    }

    private mutating func claudeRequest(_ frame: WireObject, into exchange: inout ChatExchange) throws {
        let requestID = try Wire.id(frame["request_id"])
        guard !requestID.hasPrefix("nexo-") else { throw ChatError.malformedLine }
        let id = WireID.string(requestID)
        guard !isRepeatedServerRequest(id) else { return }
        try trackServerRequest(id)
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
        let rawInput = request?["input"] as? WireObject
        let input = rawInput ?? [:]
        let encoded = rawInput.flatMap {
            try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        let arguments = encoded.map { String(decoding: $0, as: UTF8.self) }
        let command = input["command"] as? String
        let cwd = request?["cwd"] as? String ?? input["cwd"] as? String
        let summary = request?["description"] as? String ?? input["description"] as? String
        let sandboxOverride = input["dangerouslyDisableSandbox"]
        let child = (try? Wire.id(request?["agent_id"])).flatMap { children.byID[$0] }
        let suggestions = request?["permission_suggestions"]
        let permissionShape = (request?["tool_use_id"] == nil || item != nil)
            && (request?["agent_id"] == nil || child != nil) && rawInput != nil
            && toolName.map(Wire.isID) == true
            && Wire.hasOnlyFields(request ?? [:], [
                "subtype", "tool_name", "tool_use_id", "input", "cwd", "description", "agent_id", "permission_suggestions",
            ])
            && (suggestions == nil || suggestions is NSNull || (suggestions as? [WireObject]).map { $0.count <= 32 } == true)
            && Wire.isOptionalText(request?["cwd"]) && Wire.isOptionalText(input["cwd"])
            && Wire.isOptionalText(request?["description"]) && Wire.isOptionalText(input["description"])
            && (input["cwd"] as? String).map { $0 == cwd } != false
            && (input["description"] as? String).map { $0 == summary } != false
        let complete: Bool
        switch toolName {
        case "Bash":
            complete = command?.isEmpty == false && cwd?.hasPrefix("/") == true && cwd.map(ChatLimits.isPlain) == true
                && Wire.hasOnlyFields(input, ["command", "cwd", "description", "dangerouslyDisableSandbox"])
                && (sandboxOverride == nil || sandboxOverride is NSNull || Wire.flag(sandboxOverride) == false)
        case "Write":
            let path = input["file_path"] as? String
            complete = path?.hasPrefix("/") == true && path.map(ChatLimits.isPlain) == true && input["content"] is String
                && Wire.hasOnlyFields(input, ["file_path", "content"])
        case "Edit":
            let path = input["file_path"] as? String
            complete = path?.hasPrefix("/") == true && path.map(ChatLimits.isPlain) == true && input["old_string"] is String
                && input["new_string"] is String && Wire.hasOnlyFields(input, ["file_path", "old_string", "new_string", "replace_all"])
                && (input["replace_all"] == nil || Wire.flag(input["replace_all"]) != nil)
        case let name? where name.hasPrefix("mcp__"):
            let parts = name.components(separatedBy: "__")
            complete = parts.count >= 3 && !parts[1].isEmpty && !parts[2].isEmpty
        default:
            complete = false
        }
        let details = ChatPermissionRequest.Details(
            toolName: toolName, command: command,
            changeSummary: input["patch"] as? String ?? summary ?? input["file_path"] as? String,
            workingDirectory: cwd,
            options: [permissionOption("deny", .rejectOnce), permissionOption("allow", .allowOnce)],
            isIncomplete: !permissionShape || !complete, input: arguments
        )
        try registerPermission(id, kind: kind, refusal: .claude, item: item, details: details,
                               input: details.isIncomplete ? nil : encoded, child: child,
                               sourceThread: request?["agent_id"] != nil && child == nil ? nativeSessionID : nil, into: &exchange)
    }
}
