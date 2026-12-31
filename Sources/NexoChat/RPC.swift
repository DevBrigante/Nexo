import Foundation

enum PermissionRefusal: Sendable {
    case unknown, command, fileEdit, access, elicitation, claude, acp(String?)
}

struct PendingPermission: Sendable {
    let model: ChatPermissionRequest
    let id: WireID
    let refusal: PermissionRefusal
    var sent = false
    var sourceThread: String?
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
                    if !observeCodexChild(method, params, into: &exchange) {
                        try codexNotification(method, params, line: line, into: &exchange)
                    }
                } else {
                    if !observeACPChild(method, params, into: &exchange) {
                        try acpNotification(method, params, into: &exchange)
                    }
                }
            }
            return
        }
        guard let rawID = frame["id"], let id = WireID(rawID) else { throw ChatError.malformedLine }
        guard let pending, id == .number(pending.id) else { return }
        let result = frame["result"] as? WireObject
        let error = frame["error"] as? WireObject
        let validResult = result != nil && frame["error"] == nil
        let validError = error != nil && frame["result"] == nil
        guard validResult || validError else { throw ChatError.malformedLine }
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
                if provider == .codex { try refuseDeferredCodexPermissions(into: &exchange) }
                try complete(uncertain ? .unknown : .failed, reason: rpcFailure(error), into: &exchange)
            }
        case .interrupt(let turnID):
            if error != nil { exchange.events.append(.interruptionRejected(turnID: turnID)) }
        case .probe(let probe):
            try finishHistoryPage(result, probe: probe, into: &exchange)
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

    func hasSeenRequest(_ id: WireID) -> Bool {
        serverRequests.contains(id) || recentServerReplies.contains(id)
    }

    mutating func trackServerRequest(_ id: WireID) -> Bool {
        guard serverRequests.contains(id) || serverRequests.count < Self.maximumConnectionIDs else { return false }
        serverRequests.insert(id)
        return true
    }

    /// Keep a bounded replay window without charging settled requests against the live limit.
    mutating func retireServerRequest(_ id: WireID) {
        serverRequests.remove(id)
        guard recentServerReplies.insert(id).inserted else { return }
        if serverReplyOrder.count == Self.maximumConnectionIDs {
            recentServerReplies.remove(serverReplyOrder[serverReplyCursor])
            serverReplyOrder[serverReplyCursor] = id
            serverReplyCursor = (serverReplyCursor + 1) % Self.maximumConnectionIDs
        } else {
            serverReplyOrder.append(id)
        }
    }

    mutating func resolveServerPermission(
        _ id: WireID, requireSent: Bool = false, outcome: ChatPermissionRequest.Resolution? = nil, into exchange: inout ChatExchange
    ) {
        if active?.resolvePermission(id, requireSent: requireSent, outcome: outcome, into: &exchange) == true {
            retireServerRequest(id)
        }
    }

    private mutating func receiveServerRequest(
        _ method: String, id: WireID, params: WireObject, into exchange: inout ChatExchange
    ) throws {
        guard !hasSeenRequest(id) else { return }
        if provider == .antigravity, method == "session/request_permission" {
            try acpPermission(id, params: params, into: &exchange)
        } else if provider == .codex {
            try codexPermission(method, id: id, params: params, into: &exchange)
        } else {
            try refuse(id, using: .unknown, into: &exchange)
        }
    }

    mutating func registerPermission(
        _ id: WireID, kind: ChatPermissionRequest.Kind, refusal: PermissionRefusal, item: String?,
        details: ChatPermissionRequest.Details, child: SubagentObserver.Child? = nil, sourceThread: String? = nil, into exchange: inout ChatExchange
    ) throws {
        guard let active, active.permissions.count < ActiveTurn.maximumItems, trackServerRequest(id) else {
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        let activityID = item.flatMap { key in
            if let child { return child.tools[key]?.id }
            return active.activities[key]?.id
        }
        let model = ChatPermissionRequest(turnID: active.turn.id, activityID: activityID, subagentID: child?.model.id, kind: kind, details: details)
        self.active?.addPermission(PendingPermission(model: model, id: id, refusal: refusal, sourceThread: sourceThread), into: &exchange)
    }

    func permissionOption(
        _ id: String, _ kind: ChatPermissionRequest.Option.Kind, label: String? = nil
    ) -> ChatPermissionRequest.Option {
        ChatPermissionRequest.Option(id: id, label: label, kind: kind)
    }

    private func rpcFailure(_ error: WireObject?) -> ChatTurn.FailureReason {
        if provider == .codex, let details = error?["data"] as? WireObject, details["codexErrorInfo"] != nil {
            return codexFailure(details)
        }
        switch WireID(error?["code"]) {
        case .number(401), .number(403): return .authentication
        case .number(429): return .limit
        case .number(-32700), .number(-32600), .number(-32601), .number(-32602): return .protocolViolation
        default: return .other
        }
    }

    mutating func refuse(_ id: WireID, using refusal: PermissionRefusal, into exchange: inout ChatExchange) throws {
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
            retireServerRequest(id)
            return
        case .unknown:
            try write(["id": id.value, "error": ["code": -32601, "message": "Method not supported"] as WireObject], into: &exchange)
            retireServerRequest(id)
            return
        }
        try write(["id": id.value, "result": result], into: &exchange)
        retireServerRequest(id)
    }
}
