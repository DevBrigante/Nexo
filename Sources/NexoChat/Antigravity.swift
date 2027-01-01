import Foundation

extension ChatAdapter {
    mutating func acpNotification(_ method: String, _ params: WireObject, into exchange: inout ChatExchange) throws {
        // session/load can replay prompts and raw tool results. Only updates during our own prompt are used.
        guard method == "session/update", active != nil, let session = nativeSessionID,
              try Wire.id(params["sessionId"]) == session else { return }
        guard let update = params["update"] as? WireObject else { throw ChatError.malformedLine }
        switch try Wire.id(update["sessionUpdate"]) {
        case "agent_message_chunk":
            guard let content = update["content"] as? WireObject else { throw ChatError.malformedLine }
            guard try Wire.id(content["type"]) == "text" else { return }
            let text = try Wire.displayText(content["text"])
            guard let active else { return }
            let messageID = try update["messageId"].flatMap { value in
                value is NSNull ? nil : try Wire.id(value)
            }
            let key = messageID.map { "native:" + $0 } ?? active.acpMessageKey ?? "chunk:\(active.acpMessageNumber)"
            guard active.messages[key]?.completed != true else { return }
            if let previous = active.acpMessageKey, previous != key {
                try self.active?.finishMessage(previous, into: &exchange)
            }
            self.active?.acpMessageKey = key
            try self.active?.run(into: &exchange)
            try self.active?.startMessage(key)
            try self.active?.delta(text, for: key, into: &exchange)
        case "tool_call", "tool_call_update":
            try acpActivity(update, into: &exchange)
        default:
            break
        }
    }

    private mutating func acpActivity(_ update: WireObject, into exchange: inout ChatExchange) throws {
        let id = try Wire.id(update["toolCallId"])
        let starts = update["sessionUpdate"] as? String == "tool_call"
        let existing = active?.activities[id]
        guard starts == (existing == nil) else { return }
        let kind = existing?.kind ?? acpKind(update["kind"] as? String)
        let state: ChatActivity.State
        switch update["status"] as? String {
        case nil where starts, "pending": state = .pending
        case nil: return
        case "in_progress": state = .running
        case "completed": state = .completed
        case "failed": state = .failed
        default: throw ChatError.malformedLine
        }
        if starts, let key = active?.acpMessageKey, key.hasPrefix("chunk:") {
            try active?.finishMessage(key, into: &exchange)
            active?.acpMessageKey = nil
            active?.acpMessageNumber += 1
        }
        try active?.run(into: &exchange)
        try active?.activity(id, kind: kind, state: state, into: &exchange)
    }

    mutating func acpPromptResult(_ result: WireObject, into exchange: inout ChatExchange) throws {
        let state: ChatTurn.State
        let reason: ChatTurn.FailureReason?
        switch try Wire.id(result["stopReason"]) {
        case "end_turn": (state, reason) = (.completed, nil)
        case "cancelled": (state, reason) = (.interrupted, nil)
        case "refusal": (state, reason) = (.failed, .other)
        case "max_tokens", "max_turn_requests": (state, reason) = (.failed, .limit)
        default: throw ChatError.malformedLine
        }
        try active?.accept(into: &exchange)
        try complete(state, reason: reason, into: &exchange)
    }

    mutating func acpPermission(_ id: WireID, params: WireObject, into exchange: inout ChatExchange) throws {
        let session = try? Wire.id(params["sessionId"])
        let child = session.flatMap { children.byID[$0] }
        guard active != nil, let session, session == nativeSessionID || child != nil,
              let tool = params["toolCall"] as? WireObject, let item = try? Wire.id(tool["toolCallId"]),
              let options = params["options"] as? [WireObject], options.count <= 32 else {
            try refuse(id, using: .acp(nil), into: &exchange)
            return
        }
        // A repeated provider option ID is ambiguous regardless of its label or kind.
        let group = Dictionary(grouping: options) { try? Wire.id($0["optionId"]) }
        let choices = options.compactMap { option -> ChatPermissionRequest.Option? in
            guard let id = try? Wire.id(option["optionId"]), group[id]?.count == 1 else { return nil }
            let kind: ChatPermissionRequest.Option.Kind
            switch option["kind"] as? String {
            case "reject_once": kind = .rejectOnce
            case "reject_always": kind = .rejectAlways
            case "allow_once": kind = .allowOnce
            case "allow_always": kind = .allowAlways
            default: return nil
            }
            return permissionOption(id, kind, label: option["name"] as? String)
        }
        let kind: ChatPermissionRequest.Kind
        switch (child == nil ? active?.activities[item]?.kind : child?.tools[item]?.kind) ?? acpKind(tool["kind"] as? String) {
        case .command: kind = .command
        case .fileEdit: kind = .fileEdit
        default: kind = .tool
        }
        let input = tool["rawInput"] as? WireObject ?? [:]
        let command = input["command"] as? String
        let cwd = input["cwd"] as? String
        let complete = kind == .command && tool["kind"] as? String == "execute"
            && command?.isEmpty == false && cwd?.hasPrefix("/") == true
            && Wire.hasOnlyFields(params, ["sessionId", "toolCall", "options"])
            && Wire.hasOnlyFields(tool, ["toolCallId", "kind", "title", "toolName", "rawInput", "status"])
            && Wire.hasOnlyFields(input, ["command", "cwd"])
            && Wire.isOptionalText(tool["title"]) && Wire.isOptionalText(tool["toolName"])
            && !choices.isEmpty && choices.count == options.count && options.allSatisfy {
                Wire.hasOnlyFields($0, ["optionId", "kind", "name"])
                    && ($0["name"] as? String)?.isEmpty == false
                    && !Wire.permissionPreview($0["name"] as? String, limit: 256).wasCut
            }
        let details = ChatPermissionRequest.Details(
            toolName: tool["toolName"] as? String, command: command, changeSummary: tool["title"] as? String,
            workingDirectory: cwd, options: choices, isIncomplete: !complete
        )
        let rejection = choices.first { $0.kind == .rejectOnce }?.id
        try registerPermission(id, kind: kind, refusal: .acp(rejection), item: item, details: details, child: child, into: &exchange)
    }

    private func acpKind(_ kind: String?) -> ChatActivity.Kind {
        switch kind {
        case "execute": .command
        case "edit", "delete", "move": .fileEdit
        case "search", "fetch": .search
        case "think": .thinking
        default: .tool
        }
    }
}
