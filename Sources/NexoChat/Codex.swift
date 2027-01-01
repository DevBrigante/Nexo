import Foundation

struct CodexPermission: Sendable {
    let id: WireID
    let turnID: String
    let kind: ChatPermissionRequest.Kind
    let refusal: PermissionRefusal
    let item: String?
    let fileRequest: Bool
    let details: ChatPermissionRequest.Details
}

enum CodexEarlyFrame: Sendable {
    case notification(Data)
    case finish(turnID: String, state: ChatTurn.State, reason: ChatTurn.FailureReason?)
    case permission(CodexPermission)
    case resolved(WireID)
}

extension ChatAdapter {
    mutating func sendCodexInterrupt(into exchange: inout ChatExchange) throws {
        guard let active, active.interruptionRequested, let turn = active.nativeID,
              let session = nativeSessionID, pending == nil else { return }
        try request(.interrupt(active.turn.id), "turn/interrupt", ["threadId": session, "turnId": turn], into: &exchange)
    }

    private func codexPolicy(_ mode: ChatPermissionMode) -> (approval: String, sandbox: String, turnSandbox: String) {
        switch mode {
        case .ask: ("untrusted", "read-only", "readOnly")
        case .acceptEdits: ("on-request", "workspace-write", "workspaceWrite")
        case .fullAccess: ("never", "danger-full-access", "dangerFullAccess")
        }
    }

    func codexThreadSettings(_ selection: ChatSelection) -> WireObject {
        let policy = codexPolicy(selection.permissionMode)
        var params: WireObject = [
            "approvalPolicy": policy.approval, "approvalsReviewer": "user", "sandbox": policy.sandbox,
        ]
        params["model"] = selection.modelID
        var config: WireObject = [:]
        config["model_reasoning_effort"] = selection.effort
        if selection.permissionMode == .acceptEdits {
            config["sandbox_workspace_write"] = [
                "network_access": false, "writable_roots": [String](), "exclude_tmpdir_env_var": true, "exclude_slash_tmp": true,
            ] as WireObject
        }
        if !config.isEmpty { params["config"] = config }
        return params
    }

    func codexTurnSettings(_ selection: ChatSelection, cwd: String) -> WireObject {
        let policy = codexPolicy(selection.permissionMode)
        var sandbox: WireObject = ["type": policy.turnSandbox]
        if selection.permissionMode != .fullAccess { sandbox["networkAccess"] = false }
        if selection.permissionMode == .acceptEdits {
            sandbox["writableRoots"] = [cwd]
            sandbox["excludeTmpdirEnvVar"] = true
            sandbox["excludeSlashTmp"] = true
        }
        var params: WireObject = [
            "cwd": cwd, "approvalPolicy": policy.approval, "approvalsReviewer": "user", "sandboxPolicy": sandbox,
        ]
        params["model"] = selection.modelID
        params["effort"] = selection.effort
        return params
    }

    func codexEffectiveSelection(_ result: WireObject, requested: ChatSelection, cwd: String) -> ChatSelection? {
        let policy = codexPolicy(requested.permissionMode)
        guard let directory = result["cwd"] as? String, directory.utf8.elementsEqual(cwd.utf8),
              result["approvalPolicy"] as? String == policy.approval,
              result["approvalsReviewer"] as? String == "user", let sandbox = result["sandbox"] as? WireObject,
              sandbox["type"] as? String == policy.turnSandbox, let model = try? Wire.id(result["model"]),
              requested.modelID.map({ $0 == model }) ?? true else { return nil }
        let fields: Set<String>
        switch requested.permissionMode {
        case .ask:
            fields = ["type", "networkAccess"]
            guard sandbox["networkAccess"] == nil || Wire.flag(sandbox["networkAccess"]) == false else { return nil }
        case .acceptEdits:
            fields = ["type", "networkAccess", "writableRoots", "excludeTmpdirEnvVar", "excludeSlashTmp"]
            guard let roots = sandbox["writableRoots"] as? [String],
                  roots.isEmpty || (roots.count == 1 && roots[0].utf8.elementsEqual(cwd.utf8)),
                  Wire.flag(sandbox["networkAccess"]) == false, Wire.flag(sandbox["excludeTmpdirEnvVar"]) == true,
                  Wire.flag(sandbox["excludeSlashTmp"]) == true else { return nil }
        case .fullAccess:
            fields = ["type"]
        }
        guard Wire.hasOnlyFields(sandbox, fields) else { return nil }
        let effort = try? Wire.id(result["reasoningEffort"])
        guard result["reasoningEffort"] == nil || result["reasoningEffort"] is NSNull || effort != nil,
              requested.effort.map({ $0 == effort }) ?? true else { return nil }
        let effective = ChatSelection(modelID: model, effort: effort, permissionMode: requested.permissionMode)
        return effective.isValid ? effective : nil
    }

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
                let outcome: ChatPermissionRequest.Resolution? =
                    active?.interruptionRequested == true && request?.sent == true ? .unconfirmed : nil
                resolveServerPermission(id, outcome: outcome, into: &exchange)
            }
            return
        }
        if method == "thread/tokenUsage/updated" {
            codexUsage(params, into: &exchange)
            return
        }
        if compaction?.isRequested == true {
            guard Self.codexTurnNotifications.contains(method), let turnID = try? codexTurnID(method, params) else { return }
            codexCompaction(method, params, turnID: turnID, into: &exchange)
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
            try sendCodexInterrupt(into: &exchange)
        } else if active != nil, !configurationRequired {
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

        if type == "contextCompaction" {
            codexCompactionItem(item, isCompleted: completed, into: &exchange)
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
        if type == "fileChange" {
            if completed {
                active?.codexFileChanges.removeValue(forKey: id)
            } else {
                captureCodexFileChanges(item, id: id)
            }
        }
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

    private mutating func captureCodexFileChanges(_ item: WireObject, id: String) {
        guard let active else { return }
        let changes = codexFileChangeContent(item)
        if active.activities[id] != nil {
            if active.codexFileChanges[id] != changes { self.active?.codexFileChanges.removeValue(forKey: id) }
            return
        }
        guard let changes, changes.utf8.count <= Self.maximumTurnBytes - active.retainedBytes else { return }
        self.active?.codexFileChanges[id] = changes
        self.active?.retainedBytes += changes.utf8.count
    }

    private func codexFileChangeContent(_ item: WireObject) -> String? {
        guard Wire.hasOnlyFields(item, ["type", "id", "status", "changes"]),
              let changes = item["changes"] as? [WireObject], !changes.isEmpty, changes.count <= 128 else { return nil }
        for change in changes {
            guard Wire.hasOnlyFields(change, ["path", "diff", "kind"]), let path = change["path"] as? String,
                  !path.isEmpty, path.utf8.count <= 4096, ChatLimits.isPlain(path), let diff = change["diff"] as? String,
                  let operation = change["kind"] as? WireObject else { return nil }
            switch operation["type"] as? String {
            case "add", "delete":
                guard Wire.hasOnlyFields(operation, ["type"]) else { return nil }
            case "update":
                guard Wire.hasOnlyFields(operation, ["type", "move_path"]), Wire.isOptionalText(operation["move_path"]) else { return nil }
                if let moved = operation["move_path"] as? String {
                    guard !moved.isEmpty, moved.utf8.count <= 4096, ChatLimits.isPlain(moved) else { return nil }
                } else if diff.isEmpty {
                    return nil
                }
            default:
                return nil
            }
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: changes, options: [.sortedKeys, .withoutEscapingSlashes]),
              bytes.count <= 16 << 10 else { return nil }
        let preview = Wire.permissionPreview(String(decoding: bytes, as: UTF8.self), limit: 16 << 10)
        return preview.wasCut ? nil : preview.text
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
        let (options, safeRefusal, decisionsComplete) = codexApprovalChoices(declared: params["availableDecisions"], refusal: refusal)
        let session = try? Wire.id(params["threadId"])
        let child = session.flatMap { children.edit($0) }
        guard let session, let active,
              let turnID = try? Wire.id(params["turnId"]),
              !nativeTurns.contains(turnID) || (session == nativeSessionID && active.nativeID == turnID) else {
            try refuse(id, using: safeRefusal, into: &exchange)
            return
        }
        let item = try? Wire.id(params["itemId"])
        if params["itemId"] != nil, item == nil {
            try refuse(id, using: safeRefusal, into: &exchange)
            return
        }
        let command = params["command"] as? String
        let cwd = params["cwd"] as? String
        let operation = params["kind"]
        let actions = params["commandActions"]
        let approvalID = params["approvalId"]
        let complete = kind == .command && item != nil && command?.isEmpty == false && cwd?.hasPrefix("/") == true
            && cwd.map(ChatLimits.isPlain) == true
            && decisionsComplete
            && (operation == nil || operation is NSNull || operation as? String == "command")
            && (actions == nil || actions is NSNull || (actions as? [WireObject]).map { $0.count <= 128 } == true)
            && (approvalID == nil || approvalID is NSNull || (try? Wire.id(approvalID)) != nil)
            && Wire.hasOnlyFields(params, [
                "threadId", "turnId", "itemId", "approvalId", "startedAtMs", "command", "cwd", "reason", "kind",
                "commandActions", "toolName", "availableDecisions", "proposedExecpolicyAmendment",
            ])
            && Wire.isOptionalText(params["reason"]) && Wire.isOptionalText(params["toolName"])
        let fileRequest = session == nativeSessionID && child == nil && kind == .fileEdit && item != nil
            && decisionsComplete && Wire.isOptionalText(params["reason"])
            && (approvalID == nil || approvalID is NSNull || (try? Wire.id(approvalID)) != nil)
            && Wire.hasOnlyFields(params, ["threadId", "turnId", "itemId", "approvalId", "startedAtMs", "reason", "availableDecisions"])
        let mcpInput = kind == .elicitation ? (params["_meta"] as? WireObject)?["tool_params"] as? WireObject : nil
        let arguments = mcpInput.flatMap {
            try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
        }.map { String(decoding: $0, as: UTF8.self) }
        let details = ChatPermissionRequest.Details(
            toolName: params["toolName"] as? String ?? params["serverName"] as? String,
            command: command, changeSummary: params["reason"] as? String,
            workingDirectory: cwd ?? params["grantRoot"] as? String,
            options: options, isIncomplete: !(complete || fileRequest) || (session != nativeSessionID && child == nil),
            input: arguments
        )
        if var child {
            guard !child.model.state.isTerminal, adoptCodexRun(turnID, child: &child) else {
                try refuse(id, using: safeRefusal, into: &exchange)
                return
            }
            children.save(child, into: &exchange)
            try registerPermission(id, kind: kind, refusal: safeRefusal, item: item, details: details, child: child, into: &exchange)
            return
        }
        if session != nativeSessionID {
            try registerPermission(id, kind: kind, refusal: safeRefusal, item: nil, details: details, sourceThread: session, into: &exchange)
            return
        }
        let permission = CodexPermission(id: id, turnID: turnID, kind: kind, refusal: safeRefusal, item: item,
                                         fileRequest: fileRequest, details: details)
        if active.nativeID == nil {
            let cost = 256 + details.options.count * 64 + [details.command, details.workingDirectory, details.changeSummary,
                                                           details.toolName, details.input]
                .compactMap { $0 }.reduce(0) { $0 + $1.utf8.count }
            if active.codexEarlyFrames.count - active.codexEarlyNotificationCount < ActiveTurn.maximumItems,
               cost <= Self.maximumTurnBytes - active.codexEarlyBytes {
                try deferCodexControl(.permission(permission))
                self.active?.codexEarlyBytes += cost
            } else {
                try refuse(id, using: safeRefusal, into: &exchange)
            }
        } else {
            try deliverCodexPermission(permission, into: &exchange)
        }
    }

    private func codexApprovalChoices(
        declared: Any?, refusal: PermissionRefusal
    ) -> (choices: [ChatPermissionRequest.Option], refusal: PermissionRefusal, complete: Bool) {
        let reject = permissionOption("decline", .rejectOnce)
        switch refusal {
        case .command, .fileEdit: break
        default: return ([reject], refusal, true)
        }
        let options = [reject, permissionOption("accept", .allowOnce), permissionOption("cancel", .cancel)]
        guard let declared, !(declared is NSNull) else { return (options, refusal, true) }
        guard let advertised = declared as? [Any], !advertised.isEmpty, advertised.count <= 32 else { return ([], .unknown, false) }
        var ids: Set<String> = []
        for value in advertised {
            if let id = try? Wire.id(value) {
                guard ids.insert(id).inserted else { return ([], .unknown, false) }
            } else {
                guard let alternative = value as? WireObject, alternative.count == 1,
                      let name = alternative.keys.first, ["acceptWithExecpolicyAmendment", "applyNetworkPolicyAmendment"].contains(name),
                      ids.insert(name).inserted else { return ([], .unknown, false) }
            }
        }
        let choices = options.filter { ids.contains($0.id) }
        let rejection = choices.first { $0.kind != .allowOnce }
        return (choices, .codexDecision(rejection?.id), true)
    }

    private mutating func deliverCodexPermission(_ permission: CodexPermission, into exchange: inout ChatExchange) throws {
        guard active?.nativeID == permission.turnID else {
            try refuse(permission.id, using: permission.refusal, into: &exchange)
            return
        }
        let changes = permission.fileRequest ? permission.item.flatMap { active?.codexFileChanges[$0] } : nil
        let details = if permission.fileRequest {
            ChatPermissionRequest.Details(changeSummary: permission.details.changeSummary, workingDirectory: workingDirectory,
                                          options: permission.details.options,
                                          isIncomplete: permission.details.isIncomplete || changes == nil, input: changes)
        } else {
            permission.details
        }
        try registerPermission(
            permission.id, kind: permission.kind, refusal: permission.refusal, item: permission.item,
            details: details, codexFileItem: changes == nil ? nil : permission.item, into: &exchange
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
        case "contextWindowExceeded": return .contextFull
        case "usageLimitExceeded", "apiKeySpendLimitExceeded", "projectSpendLimitExceeded",
             "organizationSpendLimitExceeded", "gatewaySpendLimitExceeded":
            return .quota
        case "sessionBudgetExceeded", "rateLimitExceeded":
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
