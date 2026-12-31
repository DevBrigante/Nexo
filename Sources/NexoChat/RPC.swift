import Foundation

enum PermissionRefusal: Sendable {
    case unknown, command, fileEdit, access, elicitation, claude, acp(String?)
}

struct PendingPermission: Sendable {
    let model: ChatPermissionRequest
    let id: WireID
    let refusal: PermissionRefusal
}

extension ChatAdapter {
    mutating func receiveRPC(_ frame: WireObject, line: Data, into exchange: inout ChatExchange) throws {
        if provider == .antigravity || frame["jsonrpc"] != nil {
            guard frame["jsonrpc"] as? String == "2.0" else { throw ChatError.malformedLine }
        }
        if let rawMethod = frame["method"] {
            let method = try Wire.id(rawMethod)
            guard frame["result"] == nil, frame["error"] == nil else { throw ChatError.malformedLine }
            if let rawID = frame["id"] {
                guard let id = WireID(rawID) else { throw ChatError.malformedLine }
                try receiveServerRequest(method, id: id, params: frame["params"] as? WireObject ?? [:], into: &exchange)
            } else if let params = frame["params"] as? WireObject {
                if provider == .codex {
                    try codexNotification(method, params, line: line, into: &exchange)
                } else {
                    try acpNotification(method, params, into: &exchange)
                }
            }
            return
        }
        guard let rawID = frame["id"], let id = WireID(rawID) else { throw ChatError.malformedLine }
        guard let pending, id == .number(pending.id) else { return }
        let result = frame["result"] as? WireObject
        let error = frame["error"] as? WireObject
        guard (result != nil && frame["error"] == nil) || (error != nil && frame["result"] == nil) else {
            throw ChatError.malformedLine
        }
        self.pending = nil
        switch pending.request {
        case .initialize:
            if let result { try initialized(result, into: &exchange) }
            else { exchange.append(try disconnect()) }
        case .openSession:
            if let result { try opened(result, into: &exchange) }
            else { exchange.append(try disconnect()) }
        case .send:
            if let result {
                if provider == .codex { try codexPromptResult(result, into: &exchange) }
                else { try acpPromptResult(result, into: &exchange) }
            } else {
                // ACP can return a prompt error after streaming output. A Codex start error after early
                // notifications leaves delivery ambiguous because those notifications lacked a bound turn ID.
                let uncertain = provider == .codex && active?.codexEarlyFrames.isEmpty == false
                try complete(uncertain ? .unknown : .failed, into: &exchange)
            }
        case .interrupt(let turnID):
            if error != nil { exchange.events.append(.interruptionRejected(turnID: turnID)) }
        case .probe(let messageID):
            let evidence = result.flatMap { codexHistoryMatch(messageID, in: $0) }
            exchange.events.append(.historyMatch(userMessageID: messageID, state: evidence))
        }
    }

    private mutating func initialized(_ result: WireObject, into exchange: inout ChatExchange) throws {
        guard let opening else { throw ChatError.malformedLine }
        switch provider {
        case .codex:
            _ = try Wire.field(result["userAgent"], limit: 4096)
            try write(["method": "initialized"], into: &exchange)
            if opening.resume, let id = opening.expectedID {
                try request(.openSession, "thread/resume", [
                    "threadId": id, "cwd": opening.cwd, "excludeTurns": true,
                ], into: &exchange)
            } else {
                try request(.openSession, "thread/start", ["cwd": opening.cwd], into: &exchange)
            }
        case .antigravity:
            guard WireID(result["protocolVersion"]) == .number(1) else {
                exchange.append(try disconnect())
                return
            }
            let advertised = result["agentCapabilities"] as? WireObject
            acpCanLoad = Wire.flag(advertised?["loadSession"]) == true
            if opening.resume && !acpCanLoad {
                exchange.append(try disconnect())
                return
            }
            var params: WireObject = ["cwd": opening.cwd, "mcpServers": [String]()]
            if let id = opening.expectedID { params["sessionId"] = id }
            try request(.openSession, opening.resume ? "session/load" : "session/new", params, into: &exchange)
        case .claudeCode:
            throw ChatError.invalidAction
        }
    }

    private mutating func opened(_ result: WireObject, into exchange: inout ChatExchange) throws {
        let id: String
        if provider == .codex {
            let thread = result["thread"] as? WireObject
            id = try Wire.id(thread?["id"])
        } else if let expected = opening?.expectedID, result["sessionId"] == nil {
            // The ACP load response has no session ID. Its request already scoped it.
            id = expected
        } else {
            id = try Wire.id(result["sessionId"])
        }
        try sessionOpened(id, into: &exchange)
    }

    mutating func seeRequest(_ id: WireID) throws -> Bool {
        guard !serverRequests.contains(id) else { return false }
        guard serverRequests.count < Self.maximumConnectionIDs else { throw ChatError.limitExceeded }
        serverRequests.insert(id)
        return true
    }

    private mutating func receiveServerRequest(
        _ method: String, id: WireID, params: WireObject, into exchange: inout ChatExchange
    ) throws {
        guard try seeRequest(id) else { return }
        if provider == .antigravity, method == "session/request_permission" {
            try acpPermission(id, params: params, into: &exchange)
        } else if provider == .codex {
            try codexPermission(method, id: id, params: params, into: &exchange)
        } else {
            try refuse(id, using: .unknown, into: &exchange)
        }
    }

    mutating func registerPermission(
        _ id: WireID, kind: ChatPermissionRequest.Kind, refusal: PermissionRefusal, item: String?, into exchange: inout ChatExchange
    ) throws {
        guard let turn = active?.turn else {
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        let activityID = item.flatMap { active?.activities[$0]?.id }
        let model = ChatPermissionRequest(turnID: turn.id, activityID: activityID, kind: kind)
        try active?.addPermission(PendingPermission(model: model, id: id, refusal: refusal), into: &exchange)
    }

    func refuse(_ id: WireID, using refusal: PermissionRefusal, into exchange: inout ChatExchange) throws {
        let result: WireObject
        switch refusal {
        case .command, .fileEdit:
            result = ["decision": "decline"]
        case .access:
            result = ["permissions": WireObject(), "scope": "turn"]
        case .elicitation:
            result = ["action": "decline"]
        case .acp(let option):
            let outcome = option.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]
            result = ["outcome": outcome]
        case .claude:
            try write(["type": "control_response", "response": [
                "subtype": "success", "request_id": id.value,
                "response": ["behavior": "deny", "message": "Permission denied"],
            ] as WireObject], into: &exchange)
            return
        case .unknown:
            try write(["id": id.value, "error": ["code": -32601, "message": "Method not supported"] as WireObject], into: &exchange)
            return
        }
        try write(["id": id.value, "result": result], into: &exchange)
    }
}
