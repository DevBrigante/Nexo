import Foundation

extension ChatAdapter {
    private static let codexTurnNotifications: Set<String> = [
        "turn/started", "turn/completed", "item/started", "item/completed", "item/agentMessage/delta",
    ]

    mutating func codexNotification(
        _ method: String, _ params: WireObject, line: Data, into exchange: inout ChatExchange
    ) throws {
        guard Self.codexTurnNotifications.contains(method), let session = nativeSessionID, active != nil,
              try Wire.id(params["threadId"]) == session else { return }
        let turnID = try codexTurnID(method, params)
        if active?.nativeID == nil {
            // turn/started is a broadcast. Only the response to our turn/start can bind a native ID.
            guard !nativeTurns.contains(turnID) else { return }
            guard (active?.codexEarlyFrames.count ?? 0) < ActiveTurn.maximumItems else { throw ChatError.limitExceeded }
            active?.codexEarlyFrames.append(line)
            return
        }
        guard active?.nativeID == turnID else { return }
        switch method {
        case "turn/started":
            guard (params["turn"] as? WireObject)?["status"] as? String == "inProgress" else { throw ChatError.malformedLine }
            try active?.run(into: &exchange)
        case "turn/completed":
            guard let turn = params["turn"] as? WireObject, let state = codexState(turn["status"]), !state.isActive else {
                throw ChatError.malformedLine
            }
            try complete(state, into: &exchange)
        case "item/agentMessage/delta":
            let id = try Wire.id(params["itemId"])
            guard active?.messages[id]?.completed == false else { return }
            let text = try Wire.displayText(params["delta"])
            try active?.run(into: &exchange)
            try active?.delta(text, for: id, into: &exchange)
        case "item/started", "item/completed":
            guard let item = params["item"] as? WireObject else { throw ChatError.malformedLine }
            try codexItem(item, completed: method == "item/completed", into: &exchange)
        default:
            break
        }
    }

    private func codexTurnID(_ method: String, _ params: WireObject) throws -> String {
        if method == "turn/started" || method == "turn/completed" {
            return try Wire.id((params["turn"] as? WireObject)?["id"])
        }
        return try Wire.id(params["turnId"])
    }

    mutating func codexPromptResult(_ result: WireObject, into exchange: inout ChatExchange) throws {
        guard active != nil, let turn = result["turn"] as? WireObject,
              let state = codexState(turn["status"]) else { throw ChatError.malformedLine }
        let id = try Wire.id(turn["id"])
        guard !nativeTurns.contains(id) else { throw ChatError.malformedLine }
        nativeTurns.insert(id)
        active?.nativeID = id
        let early = active?.codexEarlyFrames ?? []
        active?.codexEarlyFrames = []
        try active?.accept(into: &exchange)
        for line in early {
            let frame = try Wire.decode(line)
            guard let method = frame["method"] as? String, let params = frame["params"] as? WireObject,
                  try codexTurnID(method, params) == id else { continue }
            // Invalid notifications encountered before the binding cannot poison the matching response.
            var draft = self
            var staged = ChatExchange()
            do {
                try draft.codexNotification(method, params, line: line, into: &staged)
                self = draft
                exchange.append(staged)
            } catch ChatError.malformedLine {
                continue
            }
        }
        if state == .running {
            try active?.run(into: &exchange)
        } else if active != nil {
            try complete(state, into: &exchange)
        }
    }

    private mutating func codexItem(_ item: WireObject, completed: Bool, into exchange: inout ChatExchange) throws {
        let type = try Wire.id(item["type"])
        if type == "agentMessage" {
            let id = try Wire.id(item["id"])
            guard active?.activities[id] == nil, active?.messages[id]?.completed != true else { return }
            try active?.run(into: &exchange)
            try active?.startMessage(id)
            if completed {
                let text = try Wire.displayText(item["text"])
                try active?.finishMessage(id, text: text, into: &exchange)
            }
            return
        }

        let kind: ChatActivity.Kind
        switch type {
        case "commandExecution": kind = .command
        case "fileChange": kind = .fileEdit
        case "mcpToolCall", "dynamicToolCall": kind = .tool
        case "reasoning", "plan": kind = .thinking
        case "webSearch": kind = .search
        case "collabAgentToolCall": kind = .subagent
        default: return
        }
        let id = try Wire.id(item["id"])
        guard active?.messages[id] == nil else { return }
        if type == "collabAgentToolCall" {
            guard let session = nativeSessionID, try Wire.id(item["senderThreadId"]) == session else { return }
        }
        let state: ChatActivity.State
        switch (completed, item["status"] as? String) {
        case (false, nil), (false, "inProgress"): state = .running
        case (true, nil), (true, "completed"): state = .completed
        case (true, "interrupted"): state = .interrupted
        case (true, "failed"), (true, "declined"): state = .failed
        default: throw ChatError.malformedLine
        }
        try active?.run(into: &exchange)
        try active?.activity(id, kind: kind, state: state, into: &exchange)
    }

    mutating func codexPermission(_ method: String, id: WireID, params: WireObject, into exchange: inout ChatExchange) throws {
        let kind: ChatPermissionRequest.Kind
        let refusal: PermissionRefusal
        switch method {
        case "item/commandExecution/requestApproval": (kind, refusal) = (.command, .command)
        case "item/fileChange/requestApproval": (kind, refusal) = (.fileEdit, .fileEdit)
        case "item/permissions/requestApproval": (kind, refusal) = (.access, .access)
        case "mcpServer/elicitation/request": (kind, refusal) = (.elicitation, .elicitation)
        default:
            try refuse(id, using: .unknown, into: &exchange)
            return
        }
        guard let session = nativeSessionID, let turn = active?.nativeID,
              params["threadId"] as? String == session, params["turnId"] as? String == turn else {
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        let item = try? Wire.id(params["itemId"])
        if params["itemId"] != nil, item == nil {
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        try registerPermission(id, kind: kind, refusal: refusal, item: item, into: &exchange)
    }

    func codexHistoryMatch(_ messageID: UUID, in result: WireObject) -> ChatTurn.State? {
        guard let turns = result["data"] as? [WireObject], turns.count <= 5 else { return nil }
        var found: ChatTurn.State?
        for turn in turns {
            guard let items = turn["items"] as? [WireObject], items.count <= ActiveTurn.maximumItems else { return nil }
            for item in items where item["type"] as? String == "userMessage" {
                guard let clientID = item["clientId"] as? String, UUID(uuidString: clientID) == messageID else { continue }
                guard found == nil, (try? Wire.id(turn["id"])) != nil, let state = codexState(turn["status"]) else { return nil }
                found = state
            }
        }
        return found
    }

    private func codexState(_ status: Any?) -> ChatTurn.State? {
        switch status as? String {
        case "inProgress": .running
        case "completed": .completed
        case "failed": .failed
        case "interrupted": .interrupted
        default: nil
        }
    }
}
