import Foundation

struct CodexPermission: Sendable {
    let id: WireID
    let turnID: String
    let kind: ChatPermissionRequest.Kind
    let refusal: PermissionRefusal
    let item: String?
    let details: ChatPermissionRequest.Details
}

enum CodexEarlyFrame: Sendable {
    case notification(Data)
    case finish(turnID: String, state: ChatTurn.State, reason: ChatTurn.FailureReason?)
    case permission(CodexPermission)
    case resolved(WireID)
}

extension ChatAdapter {
    private static let codexTurnNotifications: Set<String> = [
        "turn/started", "turn/completed", "item/started", "item/completed", "item/agentMessage/delta",
    ]

    mutating func codexNotification(
        _ method: String, _ params: WireObject, line: Data, into exchange: inout ChatExchange
    ) throws {
        if method == "serverRequest/resolved" {
            guard let session = try? Wire.id(params["threadId"]),
                  let id = WireID(params["requestId"]) else { return }
            let request = active?.permissions.values.first { $0.id == id }
            let owner = children.byID[session]?.model.id
            if let source = request?.sourceThread {
                guard source == session else { return }
            } else {
                guard session == nativeSessionID || owner != nil, request?.model.subagentID == owner else { return }
            }
            if let active, active.nativeID == nil, serverRequests.contains(id) {
                try deferCodexControl(.resolved(id))
            } else {
                resolveServerPermission(id, into: &exchange)
            }
            return
        }
        guard Self.codexTurnNotifications.contains(method), let session = nativeSessionID, let active,
              try Wire.id(params["threadId"]) == session else { return }
        let turnID = try codexTurnID(method, params)
        if method == "turn/completed" {
            guard let turn = params["turn"] as? WireObject, let state = codexState(turn["status"]), !state.isActive else {
                throw ChatError.malformedLine
            }
            let reason = state == .failed ? codexFailure(turn["error"] as? WireObject) : nil
            if active.nativeID == turnID {
                try complete(state, reason: reason, into: &exchange)
            } else if active.nativeID == nil, !nativeTurns.contains(turnID) {
                try deferCodexControl(.finish(turnID: turnID, state: state, reason: reason))
            }
            return
        }
        if active.nativeID == nil {
            // Turn notifications are broadcasts. Only our start response can bind the native ID.
            let cost = line.count + 128
            guard !nativeTurns.contains(turnID), cost <= Self.maximumTurnBytes - active.codexEarlyBytes else { return }
            self.active?.codexEarlyFrames.append(.notification(line))
            self.active?.codexEarlyNotificationCount += 1
            self.active?.codexEarlyBytes += cost
            return
        }
        guard active.nativeID == turnID else { return }
        switch method {
        case "turn/started":
            guard (params["turn"] as? WireObject)?["status"] as? String == "inProgress" else { throw ChatError.malformedLine }
            try self.active?.run(into: &exchange)
        case "item/agentMessage/delta":
            let id = try Wire.id(params["itemId"])
            guard active.messages[id]?.completed == false else { return }
            let text = try Wire.displayText(params["delta"])
            try self.active?.run(into: &exchange)
            try self.active?.delta(text, for: id, into: &exchange)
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
        for frame in early {
            switch frame {
            case .notification(let line):
                let frame = try Wire.decode(line)
                guard let method = frame["method"] as? String, let params = frame["params"] as? WireObject,
                      try codexTurnID(method, params) == id else { continue }
                // Invalid early output cannot poison the start response or prevent a queued control frame.
                var draft = self
                var staged = ChatExchange()
                do {
                    try draft.codexNotification(method, params, line: line, into: &staged)
                    self = draft
                    exchange.append(staged)
                } catch ChatError.malformedLine, ChatError.limitExceeded {
                    continue
                }
            case .finish(let turnID, let state, let reason):
                if active?.nativeID == turnID { try complete(state, reason: reason, into: &exchange) }
            case .permission(let permission):
                try deliverCodexPermission(permission, into: &exchange)
            case .resolved(let requestID):
                resolveServerPermission(requestID, into: &exchange)
            }
        }
        if state == .running {
            try active?.run(into: &exchange)
        } else if active != nil {
            let reason = state == .failed ? codexFailure(turn["error"] as? WireObject) : nil
            try complete(state, reason: reason, into: &exchange)
        }
    }

    private mutating func deferCodexControl(_ frame: CodexEarlyFrame) throws {
        guard let active, active.codexEarlyFrames.count - active.codexEarlyNotificationCount < ActiveTurn.maximumItems else {
            throw ChatError.limitExceeded
        }
        self.active?.codexEarlyFrames.append(frame)
    }

    mutating func refuseDeferredCodexPermissions(into exchange: inout ChatExchange) throws {
        for frame in active?.codexEarlyFrames ?? [] {
            if case .permission(let permission) = frame { try refuse(permission.id, using: permission.refusal, into: &exchange) }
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
        if type == "collabAgentToolCall", let session = nativeSessionID {
            if item["tool"] as? String == "wait" {
                if completed {
                    active?.codexChildWaits.removeValue(forKey: id)
                } else if active?.activities[id]?.state == .running,
                          let ids = item["receiverThreadIds"] as? [String], ids.count <= 128,
                          (active?.codexChildWaits.count ?? 0) < 128 {
                    active?.codexChildWaits[id] = ids.filter { children.byID[$0] != nil }
                }
            }
            observeCodexCollaboration(item, sender: session, turn: active?.turn, into: &exchange)
        }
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
        let session = try? Wire.id(params["threadId"])
        let child = session.flatMap { children.edit($0) }
        guard let session, let active,
              let turnID = try? Wire.id(params["turnId"]),
              !nativeTurns.contains(turnID) || (session == nativeSessionID && active.nativeID == turnID) else {
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        let item = try? Wire.id(params["itemId"])
        if params["itemId"] != nil, item == nil {
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        var options = [permissionOption("decline", .rejectOnce)]
        if kind == .command || kind == .fileEdit {
            options.append(permissionOption("accept", .allowOnce))
            options.append(permissionOption("cancel", .cancel))
        }
        let command = params["command"] as? String
        let cwd = params["cwd"] as? String
        let operation = params["kind"]
        let actions = params["commandActions"]
        let complete = kind == .command && command?.isEmpty == false && cwd?.hasPrefix("/") == true
            && (operation == nil || operation is NSNull || operation as? String == "command")
            && (actions == nil || actions is NSNull || (actions as? [Any])?.isEmpty == true)
            && Wire.hasOnlyFields(params, [
                "threadId", "turnId", "itemId", "startedAtMs", "command", "cwd", "reason", "kind", "commandActions", "toolName",
            ])
            && Wire.isOptionalText(params["reason"]) && Wire.isOptionalText(params["toolName"])
        let details = ChatPermissionRequest.Details(
            toolName: params["toolName"] as? String, command: command, changeSummary: params["reason"] as? String,
            workingDirectory: cwd ?? params["grantRoot"] as? String,
            options: options, isIncomplete: !complete || (session != nativeSessionID && child == nil)
        )
        if var child {
            guard !child.model.state.isTerminal, adoptCodexRun(turnID, child: &child) else {
                try refuse(id, using: refusal, into: &exchange)
                return
            }
            children.save(child, into: &exchange)
            try registerPermission(id, kind: kind, refusal: refusal, item: item, details: details, child: child, into: &exchange)
            return
        }
        if session != nativeSessionID {
            try registerPermission(id, kind: kind, refusal: refusal, item: nil, details: details, sourceThread: session, into: &exchange)
            return
        }
        let permission = CodexPermission(id: id, turnID: turnID, kind: kind, refusal: refusal, item: item, details: details)
        if active.nativeID == nil {
            if active.codexEarlyFrames.count - active.codexEarlyNotificationCount < ActiveTurn.maximumItems, trackServerRequest(id) {
                try deferCodexControl(.permission(permission))
            } else {
                try refuse(id, using: refusal, into: &exchange)
            }
        } else {
            try deliverCodexPermission(permission, into: &exchange)
        }
    }

    private mutating func deliverCodexPermission(_ permission: CodexPermission, into exchange: inout ChatExchange) throws {
        guard active?.nativeID == permission.turnID else {
            try refuse(permission.id, using: permission.refusal, into: &exchange)
            return
        }
        try registerPermission(
            permission.id, kind: permission.kind, refusal: permission.refusal, item: permission.item,
            details: permission.details, into: &exchange
        )
    }

    mutating func requestHistory(_ probe: HistoryProbe, cursor: String?, into exchange: inout ChatExchange) throws {
        guard let session = nativeSessionID else { throw ChatError.invalidAction }
        var params: WireObject = ["threadId": session, "limit": 1, "itemsView": "full", "sortDirection": "desc"]
        if let cursor { params["cursor"] = cursor }
        try request(.probe(probe), "thread/turns/list", params, into: &exchange)
    }

    mutating func finishHistoryPage(_ result: WireObject?, probe: HistoryProbe, into exchange: inout ChatExchange) throws {
        var evidence: ChatTurn.State?
        if let turns = result?["data"] as? [WireObject], turns.count == 1,
           let turn = turns.first, let items = turn["items"] as? [WireObject], items.count <= ActiveTurn.maximumItems {
            let matches = items.filter { item in
                item["type"] as? String == "userMessage" && (item["clientId"] as? String).flatMap(UUID.init(uuidString:)) == probe.messageID
            }
            if matches.isEmpty, let cursor = try? Wire.id(result?["nextCursor"]), probe.cursors.count < 4 {
                var next = probe
                if next.cursors.insert(cursor).inserted {
                    try requestHistory(next, cursor: cursor, into: &exchange)
                    return
                }
            } else if matches.count == 1, (try? Wire.id(turn["id"])) != nil {
                evidence = codexState(turn["status"])
            }
        }
        exchange.events.append(.historyMatch(userMessageID: probe.messageID, state: evidence))
    }

    func codexFailure(_ error: WireObject?) -> ChatTurn.FailureReason {
        switch error?["codexErrorInfo"] as? String {
        case "unauthorized": return .authentication
        case "contextWindowExceeded", "sessionBudgetExceeded", "usageLimitExceeded", "apiKeySpendLimitExceeded",
             "projectSpendLimitExceeded", "organizationSpendLimitExceeded", "gatewaySpendLimitExceeded", "rateLimitExceeded":
            return .limit
        default: return .other
        }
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
