import Foundation

enum PermissionRefusal: Sendable {
    case unknown, command, fileEdit, codexDecision(String?), access, elicitation, claude, acp(String?)
}

struct PendingPermission: Sendable {
    let model: ChatPermissionRequest
    let id: WireID
    let refusal: PermissionRefusal
    var codexFileItem: String?
    var input: Data?
    var sentOption: ChatPermissionRequest.Option.Kind?
    var sourceThread: String?

    var sent: Bool { sentOption != nil }

    var bytes: Int {
        let details = model.details
        let fields = [details.command, details.workingDirectory, details.toolName, details.changeSummary, details.input]
        let choices = details.options.reduce(0) { $0 + $1.id.utf8.count + ($1.label?.utf8.count ?? 0) }
        return 256 + fields.compactMap { $0 }.reduce(0) { $0 + $1.utf8.count } + choices + (input?.count ?? 0)
    }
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
        case .configuration: try codexConfigured(result, into: &exchange)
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
        case .compact:
            if let error { finishRequestedCompaction(reason: rpcFailure(error), into: &exchange) }
            else if let result, provider == .antigravity { acpCompactionResult(result, into: &exchange) }
        case .acpSelection(let step):
            try finishACPSelection(step, result: result, into: &exchange)
        }
    }

    private mutating func initialized(_ result: WireObject, into exchange: inout ChatExchange) throws {
        guard let opening else { throw ChatError.malformedLine }
        switch provider {
        case .codex:
            _ = try Wire.field(result["userAgent"], limit: 4096)
            try write(["method": "initialized"], into: &exchange)
            if servers == nil { try openCodexThread(servers: [:], into: &exchange) } else { try readCodexServers(into: &exchange) }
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
            acpTakesImages = Wire.flag((advertised?["promptCapabilities"] as? WireObject)?["image"]) == true
            guard let given = (servers ?? .none).acpServers(advertised: advertised?["mcpCapabilities"] as? WireObject) else {
                exchange.append(try disconnect())
                return
            }
            var params: WireObject = ["cwd": opening.cwd, "mcpServers": given]
            if let id = opening.expectedID { params["sessionId"] = id }
            try request(.openSession, opening.resume ? "session/load" : "session/new", params, into: &exchange)
        case .claudeCode:
            throw ChatError.invalidAction
        }
    }

    mutating func openCodexThread(servers: WireObject, into exchange: inout ChatExchange) throws {
        guard let opening else { throw ChatError.malformedLine }
        var params: WireObject = ["cwd": opening.cwd]
        if let requestedSelection {
            params.merge(codexThreadSettings(requestedSelection)) { _, value in value }
        }
        if !servers.isEmpty {
            var config = params["config"] as? WireObject ?? [:]
            config["mcp_servers"] = servers
            params["config"] = config
        }
        if let id = opening.expectedID {
            params["threadId"] = id
            params["excludeTurns"] = true
        }
        try request(.openSession, opening.resume ? "thread/resume" : "thread/start", params, into: &exchange)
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
        if provider == .codex, let requestedSelection, let workingDirectory {
            finishSelection(codexEffectiveSelection(result, requested: requestedSelection, cwd: workingDirectory), into: &exchange)
        } else if provider == .antigravity {
            acpConfiguration = ACPConfiguration(result["configOptions"])
        }
    }

    mutating func trackServerRequest(_ id: WireID) throws {
        // Reusing an ID could let a delayed confirmation settle a different request.
        guard serverRequests.count + retiredServerRequests.count < Self.maximumConnectionIDs * 4 else {
            throw ChatError.limitExceeded
        }
        serverRequests.insert(id)
    }

    mutating func retireServerRequest(_ id: WireID) {
        serverRequests.remove(id)
        ambiguousServerRequests.remove(id)
        retiredServerRequests.insert(id)
    }

    mutating func isRepeatedServerRequest(_ id: WireID) -> Bool {
        if serverRequests.contains(id) {
            ambiguousServerRequests.insert(id)
            return true
        }
        return retiredServerRequests.contains(id)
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
        guard !isRepeatedServerRequest(id) else { return }
        try trackServerRequest(id)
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
        details: ChatPermissionRequest.Details, input: Data? = nil, codexFileItem: String? = nil, child: SubagentObserver.Child? = nil,
        sourceThread: String? = nil, into exchange: inout ChatExchange
    ) throws {
        guard let active, !active.interruptionRequested, active.permissions.count < ActiveTurn.maximumItems else {
            if provider == .antigravity, active?.interruptionRequested == true {
                try refuse(id, using: .acp(nil), into: &exchange)
                return
            }
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        let activityID = item.flatMap { key in
            if let child { return child.tools[key]?.id }
            return active.activities[key]?.id
        }
        let displayed = configurationRequired ? ChatPermissionRequest.Details(
            toolName: details.toolName, command: details.command, changeSummary: details.changeSummary,
            workingDirectory: details.workingDirectory, options: details.options.filter { option in
                switch option.kind {
                case .rejectAlways, .allowAlways:
                    false
                case .allowOnce:
                    !details.isIncomplete && capabilities.allowOnce.contains(kind) && child == nil && sourceThread == nil
                        && kind != .access && kind != .elicitation
                case .rejectOnce, .cancel:
                    capabilities.interactivePermissions
                }
            }, isIncomplete: details.isIncomplete, input: details.input
        ) : details
        let model = ChatPermissionRequest(
            turnID: active.turn.id, activityID: activityID, subagentID: child?.model.id, kind: kind, details: displayed
        )
        let permission = PendingPermission(model: model, id: id, refusal: refusal, codexFileItem: codexFileItem,
                                           input: input, sourceThread: sourceThread)
        guard permission.bytes <= Self.maximumTurnBytes - active.retainedPermissionBytes else {
            try refuse(id, using: refusal, into: &exchange)
            return
        }
        self.active?.addPermission(permission, into: &exchange)
    }

    mutating func replyToPermission(turnID: UUID, id: UUID, optionID: String, into exchange: inout ChatExchange) throws {
        guard capabilities.interactivePermissions else { throw ChatError.unsupported }
        guard let active, active.turn.id == turnID, !active.interruptionRequested,
              let permission = active.permissions[id], !permission.sent,
              let option = permission.model.details.options.first(where: { $0.id == optionID }) else {
            throw ChatError.invalidAction
        }
        switch option.kind {
        case .rejectAlways, .allowAlways:
            throw ChatError.unsupported
        case .allowOnce:
            guard capabilities.allowOnce.contains(permission.model.kind) else { throw ChatError.unsupported }
            guard confirmedSelection != nil, !permission.model.details.isIncomplete, !ambiguousServerRequests.contains(permission.id),
                  permission.sourceThread == nil, permission.model.subagentID == nil,
                  permission.model.kind != .access, permission.model.kind != .elicitation else { throw ChatError.invalidAction }
            if let item = permission.codexFileItem {
                guard let changes = active.codexFileChanges[item], changes == permission.model.details.input else {
                    throw ChatError.invalidAction
                }
            }
        case .rejectOnce, .cancel:
            break
        }
        switch permission.refusal {
        case .command, .fileEdit, .codexDecision:
            try reply(permission.id, result: ["decision": option.id], into: &exchange)
        case .acp:
            try reply(permission.id, result: ["outcome": ["outcome": "selected", "optionId": option.id]], into: &exchange)
        case .claude where option.kind == .allowOnce:
            guard let input = permission.input, let arguments = try JSONSerialization.jsonObject(with: input) as? WireObject else {
                throw ChatError.invalidAction
            }
            try write(["type": "control_response", "response": [
                "subtype": "success", "request_id": permission.id.value,
                "response": ["behavior": "allow", "updatedInput": arguments] as WireObject,
            ] as WireObject], into: &exchange)
        default:
            try refuse(permission.id, using: permission.refusal, into: &exchange)
        }
        permissionResponseSent(id, option: option.kind, into: &exchange)
    }

    mutating func permissionResponseSent(_ id: UUID, option: ChatPermissionRequest.Option.Kind, into exchange: inout ChatExchange) {
        active?.permissions[id]?.sentOption = option
        exchange.events.append(.permissionResponseSent(id: id))
    }

    private func reply(_ id: WireID, result: WireObject, into exchange: inout ChatExchange) throws {
        try write(["id": id.value, "result": result], into: &exchange)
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
        case .codexDecision(let decision):
            guard let decision else {
                try refuse(id, using: .unknown, into: &exchange)
                return
            }
            result = ["decision": decision]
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
