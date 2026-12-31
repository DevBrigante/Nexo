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
            guard let number = active?.acpMessageNumber else { return }
            let key = String(number)
            try active?.run(into: &exchange)
            try active?.startMessage(key)
            try active?.delta(text, for: key, into: &exchange)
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
        if starts, let number = active?.acpMessageNumber, active?.messages[String(number)] != nil {
            try active?.finishMessage(String(number), into: &exchange)
            active?.acpMessageNumber += 1
        }
        try active?.run(into: &exchange)
        try active?.activity(id, kind: kind, state: state, into: &exchange)
    }

    mutating func acpPromptResult(_ result: WireObject, into exchange: inout ChatExchange) throws {
        let state: ChatTurn.State
        switch try Wire.id(result["stopReason"]) {
        case "end_turn": state = .completed
        case "cancelled": state = .interrupted
        case "refusal", "max_tokens", "max_turn_requests": state = .failed
        default: throw ChatError.malformedLine
        }
        try active?.accept(into: &exchange)
        try complete(state, into: &exchange)
    }

    mutating func acpPermission(_ id: WireID, params: WireObject, into exchange: inout ChatExchange) throws {
        guard active != nil, let session = nativeSessionID, params["sessionId"] as? String == session,
              let tool = params["toolCall"] as? WireObject, let item = try? Wire.id(tool["toolCallId"]),
              let options = params["options"] as? [WireObject], options.count <= 32 else {
            try refuse(id, using: .acp(nil), into: &exchange)
            return
        }
        // An option ID is usable only if it unambiguously names a one-time rejection.
        let rejected = options.first { $0["kind"] as? String == "reject_once" }
        let option = try? Wire.id(rejected?["optionId"])
        let unique = option.flatMap { candidate in
            options.count(where: { $0["optionId"] as? String == candidate }) == 1 ? candidate : nil
        }
        let kind: ChatPermissionRequest.Kind
        switch active?.activities[item]?.kind ?? acpKind(tool["kind"] as? String) {
        case .command: kind = .command
        case .fileEdit: kind = .fileEdit
        default: kind = .tool
        }
        try registerPermission(id, kind: kind, refusal: .acp(unique), item: item, into: &exchange)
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
