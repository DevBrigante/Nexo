import Foundation

enum ACPSelectionStep: String, Sendable {
    case mode, model, effort = "thought_level"
}

struct ACPConfiguration: Sendable {
    struct Option: Sendable {
        let id: String
        let current: String
        let values: Set<String>
    }

    private var options: [ACPSelectionStep: Option] = [:]

    init(_ raw: Any? = nil) {
        guard let fields = raw as? [WireObject], fields.count <= 32 else { return }
        var seenIDs: Set<String> = []
        var seenCategories: Set<ACPSelectionStep> = []
        for field in fields {
            guard let id = try? Wire.id(field["id"]), seenIDs.insert(id).inserted else {
                options = [:]
                return
            }
            guard let category = field["category"] as? String, let step = ACPSelectionStep(rawValue: category) else { continue }
            guard seenCategories.insert(step).inserted else {
                options = [:]
                return
            }
            guard field["type"] as? String == "select", let current = try? Wire.id(field["currentValue"]),
                  let choices = field["options"] as? [WireObject], let values = Self.choiceValues(choices),
                  values.contains(current) else { continue }
            options[step] = Option(id: id, current: current, values: values)
        }
    }

    private static func choiceValues(_ choices: [WireObject]) -> Set<String>? {
        guard choices.count <= 128 else { return nil }
        var values: Set<String> = []
        for choice in choices {
            let entries: [WireObject]
            if let nested = choice["options"] as? [WireObject] {
                guard choice["value"] == nil else { return nil }
                entries = nested
            } else {
                entries = [choice]
            }
            guard entries.count <= 128 - values.count else { return nil }
            for entry in entries {
                guard let value = try? Wire.id(entry["value"]), values.insert(value).inserted else { return nil }
            }
        }
        return values
    }

    var model: Option? { options[.model] }
    var effort: Option? { options[.effort] }
    subscript(step: ACPSelectionStep) -> Option? { options[step] }

    var permissionModes: Set<ChatPermissionMode> {
        let values = options[.mode]?.values ?? []
        var modes: Set<ChatPermissionMode> = []
        if values.contains("default") { modes.insert(.ask) }
        if values.contains("accept-edits") { modes.insert(.acceptEdits) }
        return modes
    }

    func modeID(_ mode: ChatPermissionMode) -> String? {
        switch mode {
        case .ask: "default"
        case .acceptEdits: "accept-edits"
        case .fullAccess: nil
        }
    }
}

extension ChatAdapter {
    var supportedACPModes: Set<ChatPermissionMode> {
        guard let controlEvidence else { return [] }
        // This version let write_file run in default without a permission request.
        if controlEvidence.version == "1.6.5" { return [] }
        return controlEvidence.permissionModes.intersection([.ask, .acceptEdits])
    }

    mutating func advanceACPSelection(after completed: ACPSelectionStep? = nil, into exchange: inout ChatExchange) throws {
        guard let requestedSelection, let session = nativeSessionID,
              let mode = acpConfiguration.modeID(requestedSelection.permissionMode) else { throw ChatError.invalidAction }
        let desired: [(ACPSelectionStep, String?)] = [
            (.model, requestedSelection.modelID), (.effort, requestedSelection.effort), (.mode, mode),
        ]
        var alreadyApplied = completed != nil
        for (step, value) in desired {
            if let value {
                guard let option = acpConfiguration[step], option.values.contains(value) else {
                    finishSelection(nil, into: &exchange)
                    return
                }
                if option.current != value {
                    guard !alreadyApplied else {
                        finishSelection(nil, into: &exchange)
                        return
                    }
                    try request(.acpSelection(step), "session/set_config_option", [
                        "sessionId": session, "configId": option.id, "value": value,
                    ], into: &exchange)
                    return
                }
            }
            if step == completed { alreadyApplied = false }
        }
        let effective = ChatSelection(modelID: acpConfiguration.model?.current, effort: acpConfiguration.effort?.current,
                                      permissionMode: requestedSelection.permissionMode)
        finishSelection(effective.isValid ? effective : nil, into: &exchange)
    }

    mutating func finishACPSelection(_ step: ACPSelectionStep, result: WireObject?, into exchange: inout ChatExchange) throws {
        acpConfiguration = ACPConfiguration(result?["configOptions"])
        guard acpConfiguration[step] != nil else {
            finishSelection(nil, into: &exchange)
            return
        }
        try advanceACPSelection(after: step, into: &exchange)
    }

    mutating func acpNotification(_ method: String, _ params: WireObject, into exchange: inout ChatExchange) throws {
        guard method == "session/update" else { return }
        // The commands may come before the answer that opens the session.
        if let update = params["update"] as? WireObject, update["sessionUpdate"] as? String == "available_commands_update",
           let session = params["sessionId"] as? String, session == nativeSessionID ?? opening?.expectedID {
            acpCommands(update)
            if controlEvidence?.skills == true, let list = ChatSkillList.acp(update) { exchange.events.append(.skillsAnnounced(list)) }
            return
        }
        guard let session = nativeSessionID, try Wire.id(params["sessionId"]) == session else { return }
        guard let update = params["update"] as? WireObject else { throw ChatError.malformedLine }
        let type = try Wire.id(update["sessionUpdate"])
        if type == "usage_update" {
            readUsage(used: update["used"], total: update["size"], into: &exchange)
            return
        }
        if type == "compaction_update" {
            acpCompaction(update, into: &exchange)
            return
        }
        if type == "config_option_update" {
            guard requestedSelection == nil else { return }
            acpConfiguration = ACPConfiguration(update["configOptions"])
            if let current = confirmedSelection, !acpMatches(current) {
                confirmedSelection = nil
                exchange.events.append(.selectionRejected(current))
            }
            return
        }
        // session/load can replay prompts and raw tool results. Only updates during our own prompt are used.
        guard active != nil else { return }
        switch type {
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

    private func acpMatches(_ selection: ChatSelection) -> Bool {
        acpConfiguration[.mode]?.current == acpConfiguration.modeID(selection.permissionMode)
            && acpConfiguration.model?.current == selection.modelID && acpConfiguration.effort?.current == selection.effort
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
        let rawInput = tool["rawInput"] as? WireObject
        let input = rawInput ?? [:]
        let command = input["command"] as? String
        let cwd = input["cwd"] as? String
        let server = try? Wire.id(input["ServerName"])
        let mcpTool = try? Wire.id(input["ToolName"])
        let mcp = kind == .tool && server != nil && mcpTool != nil && input["Arguments"] is WireObject
            && Wire.hasOnlyFields(input, ["ServerName", "ToolName", "Arguments"])
        let knownCommand = kind == .command && tool["kind"] as? String == "execute"
            && command?.isEmpty == false && cwd?.hasPrefix("/") == true && cwd.map(ChatLimits.isPlain) == true
            && Wire.hasOnlyFields(input, ["command", "cwd"])
        let complete = (knownCommand || mcp)
            && Wire.hasOnlyFields(params, ["sessionId", "toolCall", "options"])
            && Wire.hasOnlyFields(tool, ["toolCallId", "kind", "title", "toolName", "rawInput", "status"])
            && Wire.isOptionalText(tool["title"]) && Wire.isOptionalText(tool["toolName"])
            && !choices.isEmpty && choices.count == options.count && options.allSatisfy {
                Wire.hasOnlyFields($0, ["optionId", "kind", "name"])
                    && ($0["name"] as? String)?.isEmpty == false
                    && !Wire.permissionPreview($0["name"] as? String, limit: 256).wasCut
            }
        let arguments = rawInput.flatMap {
            try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes])
        }.map { String(decoding: $0, as: UTF8.self) }
        let details = ChatPermissionRequest.Details(
            toolName: tool["toolName"] as? String, command: command, changeSummary: tool["title"] as? String,
            workingDirectory: cwd, options: choices, isIncomplete: !complete || arguments == nil, input: arguments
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
