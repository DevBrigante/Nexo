import Foundation

public enum ConversationReader {
    /// Upper bound for reading a single conversation file or payload (32 MiB).
    public static let maximumFileBytes = 32 * 1024 * 1024

    public static func claude(_ file: URL) throws(ConversationFailure) -> Conversation {
        try claude(file, maxBytes: maximumFileBytes)
    }

    public static func antigravity(_ file: URL) throws(ConversationFailure) -> Conversation {
        try antigravity(file, maxBytes: maximumFileBytes)
    }

    public static func codex(turns: Data) throws(ConversationFailure) -> Conversation {
        try codex(turns: turns, maxBytes: maximumFileBytes)
    }

    // MARK: - Claude Code

    private static let claudeKnownIgnoredTypes: Set<String> = [
        "attachment",
        "system",
        "last-prompt",
        "api-request-blob",
        "api-request-route",
        "api-request",
        "api-request-shape",
        "queue-operation",
        "atis-latch",
        "cost-state",
        "mode",
        "permission-mode",
        "tools-used",
        "file-history-snapshot",
        "call-started",
        "progress",
        "summary",
        "custom-title",
        "agent-name",
        "pr-link",
    ]

    private static let claudeKnownIgnoredUserBlocks: Set<String> = [
        "tool_result",
        "image",
        "document",
    ]

    private static let claudeKnownIgnoredAssistantBlocks: Set<String> = [
        "thinking",
        "redacted_thinking",
        "tool_use",
        "server_tool_use",
        "web_search_tool_result",
    ]

    private struct ClaudeNode {
        let lineIndex: Int
        let uuid: String?
        let parentUUID: String?
        let type: String
        let isSidechain: Bool
        let isMeta: Bool
        let isCompactSummary: Bool
        let isAPIErrorMessage: Bool
        let date: Date?
        let entries: [ConversationEntry]
    }

    static func claude(_ file: URL, maxBytes: Int) throws(ConversationFailure) -> Conversation {
        let data = try SafeFileReader.readRegularFile(file, maxBytes: maxBytes)
        let records = try JSONLines.parse(data)

        var cliVersion: String?
        var ignoredKinds: Set<String> = []
        var nodes: [ClaudeNode] = []
        var nodesByUUID: [String: ClaudeNode] = [:]
        var lastPromptLeaf: (lineIndex: Int, uuid: String)?
        var sawAnyUUID = false

        for (lineIndex, record) in records.enumerated() {
            guard let type = record["type"] as? String, !type.isEmpty else {
                throw .unknownFormat
            }

            if let version = record["version"] as? String, !version.isEmpty {
                cliVersion = version
            }

            if type == "last-prompt" {
                if let leaf = record["leafUuid"] as? String, !leaf.isEmpty {
                    lastPromptLeaf = (lineIndex: lineIndex, uuid: leaf)
                }
                continue
            }

            let isSidechain = (record["isSidechain"] as? Bool) ?? false
            let isMeta = (record["isMeta"] as? Bool) ?? false
            let isCompactSummary = (record["isCompactSummary"] as? Bool) ?? false
            let isAPIErrorMessage = (record["isApiErrorMessage"] as? Bool) ?? false
            let uuid = nonEmptyString(record["uuid"])
            let parentUUID = nonEmptyString(record["parentUuid"]) ?? nonEmptyString(record["logicalParentUuid"])
            let date = nonEmptyString(record["timestamp"]).flatMap(TextFilters.parseISO8601)

            if uuid != nil, !isSidechain {
                sawAnyUUID = true
            }

            var parsedEntries: [ConversationEntry] = []

            switch type {
            case "user":
                let message = try requireObject(record["message"])
                let contentValue = message["content"]
                guard contentValue != nil else {
                    throw .unknownFormat
                }
                if !isSidechain && !isMeta && !isCompactSummary {
                    let text = try extractClaudeUserText(contentValue, ignoredKinds: &ignoredKinds)
                    if !text.isEmpty {
                        parsedEntries.append(ConversationEntry(speaker: .person, text: text, date: date))
                    }
                } else {
                    // Still validate structure of skipped user records when they are not sidechains.
                    try validateClaudeUserContent(contentValue)
                }

            case "assistant":
                let message = try requireObject(record["message"])
                let contentValue = message["content"]
                guard contentValue != nil else {
                    throw .unknownFormat
                }
                if !isSidechain && !isAPIErrorMessage {
                    let text = try extractClaudeAssistantText(contentValue, ignoredKinds: &ignoredKinds)
                    if !text.isEmpty {
                        parsedEntries.append(ConversationEntry(speaker: .agent, text: text, date: date))
                    }
                } else {
                    try validateClaudeAssistantContent(contentValue)
                }

            default:
                if !claudeKnownIgnoredTypes.contains(type) {
                    ignoredKinds.insert(type)
                }
            }

            guard !isSidechain else { continue }

            let node = ClaudeNode(
                lineIndex: lineIndex,
                uuid: uuid,
                parentUUID: parentUUID,
                type: type,
                isSidechain: isSidechain,
                isMeta: isMeta,
                isCompactSummary: isCompactSummary,
                isAPIErrorMessage: isAPIErrorMessage,
                date: date,
                entries: parsedEntries
            )
            nodes.append(node)
            if let uuid {
                nodesByUUID[uuid] = node
            }
        }

        if !sawAnyUUID {
            let entries = nodes.flatMap(\.entries)
            return Conversation(entries: entries, cliVersion: cliVersion, ignoredKinds: ignoredKinds)
        }

        // If the file uses the UUID graph, every main user/assistant record must have a UUID.
        for node in nodes where node.type == "user" || node.type == "assistant" {
            if node.uuid == nil {
                throw .unknownFormat
            }
        }

        guard let leafUUID = resolveClaudeLiveLeaf(nodes: nodes, nodesByUUID: nodesByUUID, lastPromptLeaf: lastPromptLeaf) else {
            return Conversation(entries: [], cliVersion: cliVersion, ignoredKinds: ignoredKinds)
        }

        var chain: [ClaudeNode] = []
        var visited: Set<String> = []
        var currentUUID: String? = leafUUID

        while let uuid = currentUUID {
            guard visited.insert(uuid).inserted else {
                // Cycle in parentUuid graph.
                throw .unknownFormat
            }
            guard let node = nodesByUUID[uuid] else {
                // Broken ancestor chain: history before this point is missing.
                throw .truncated
            }
            chain.append(node)
            currentUUID = node.parentUUID
        }

        let orderedEntries = chain.reversed().flatMap(\.entries)
        return Conversation(entries: orderedEntries, cliVersion: cliVersion, ignoredKinds: ignoredKinds)
    }

    private static func resolveClaudeLiveLeaf(
        nodes: [ClaudeNode],
        nodesByUUID: [String: ClaudeNode],
        lastPromptLeaf: (lineIndex: Int, uuid: String)?
    ) -> String? {
        let lastGraphNode = nodes.last { $0.uuid != nil }
        if let lastPromptLeaf,
           nodesByUUID[lastPromptLeaf.uuid] != nil,
           lastGraphNode == nil || lastGraphNode!.lineIndex < lastPromptLeaf.lineIndex
        {
            return lastPromptLeaf.uuid
        }
        return lastGraphNode?.uuid
    }

    private static func extractClaudeUserText(
        _ content: Any?,
        ignoredKinds: inout Set<String>
    ) throws(ConversationFailure) -> String {
        if let string = content as? String {
            return TextFilters.stripSystemBlocks(from: string)
        }
        guard let blocks = content as? [Any] else {
            throw .unknownFormat
        }
        var parts: [String] = []
        for rawBlock in blocks {
            let block = try requireObject(rawBlock)
            guard let blockType = block["type"] as? String, !blockType.isEmpty else {
                throw .unknownFormat
            }
            switch blockType {
            case "text":
                guard let text = block["text"] as? String else {
                    throw .unknownFormat
                }
                let cleaned = TextFilters.stripSystemBlocks(from: text)
                if !cleaned.isEmpty {
                    parts.append(cleaned)
                }
            default:
                if !claudeKnownIgnoredUserBlocks.contains(blockType) {
                    ignoredKinds.insert(blockType)
                }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private static func validateClaudeUserContent(_ content: Any?) throws(ConversationFailure) {
        if content is String {
            return
        }
        guard let blocks = content as? [Any] else {
            throw .unknownFormat
        }
        for rawBlock in blocks {
            let block = try requireObject(rawBlock)
            guard let blockType = block["type"] as? String, !blockType.isEmpty else {
                throw .unknownFormat
            }
            if blockType == "text", !(block["text"] is String) {
                throw .unknownFormat
            }
        }
    }

    private static func extractClaudeAssistantText(
        _ content: Any?,
        ignoredKinds: inout Set<String>
    ) throws(ConversationFailure) -> String {
        if let string = content as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let blocks = content as? [Any] else {
            throw .unknownFormat
        }
        var parts: [String] = []
        for rawBlock in blocks {
            let block = try requireObject(rawBlock)
            guard let blockType = block["type"] as? String, !blockType.isEmpty else {
                throw .unknownFormat
            }
            switch blockType {
            case "text":
                guard let text = block["text"] as? String else {
                    throw .unknownFormat
                }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append(trimmed)
                }
            default:
                if !claudeKnownIgnoredAssistantBlocks.contains(blockType) {
                    ignoredKinds.insert(blockType)
                }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private static func validateClaudeAssistantContent(_ content: Any?) throws(ConversationFailure) {
        if content is String {
            return
        }
        guard let blocks = content as? [Any] else {
            throw .unknownFormat
        }
        for rawBlock in blocks {
            let block = try requireObject(rawBlock)
            guard let blockType = block["type"] as? String, !blockType.isEmpty else {
                throw .unknownFormat
            }
            if blockType == "text", !(block["text"] is String) {
                throw .unknownFormat
            }
        }
    }

    // MARK: - Codex (`thread/turns/list` response)

    private static let codexKnownIgnoredItems: Set<String> = [
        "hookPrompt",
        "functionCallOutput",
        "plan",
        "reasoning",
        "commandExecution",
        "fileChange",
        "mcpToolCall",
        "dynamicToolCall",
        "collabAgentToolCall",
        "subAgentActivity",
        "webSearch",
        "imageView",
        "sleep",
        "imageGeneration",
        "enteredReviewMode",
        "exitedReviewMode",
        "contextCompaction",
    ]

    private static let codexKnownIgnoredUserInputs: Set<String> = [
        "image",
        "localImage",
        "audio",
        "localAudio",
        "skill",
        "mention",
    ]

    static func codex(turns data: Data, maxBytes: Int) throws(ConversationFailure) -> Conversation {
        guard data.count <= maxBytes else {
            throw .tooLarge
        }
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw .unknownFormat
        }
        guard let root = parsed as? [String: Any],
              let turns = root["data"] as? [Any]
        else {
            throw .unknownFormat
        }

        var entries: [ConversationEntry] = []
        var ignoredKinds: Set<String> = []

        for rawTurn in turns {
            let turn = try requireObject(rawTurn)
            guard let id = turn["id"] as? String, !id.isEmpty,
                  let status = turn["status"] as? String, !status.isEmpty,
                  let items = turn["items"] as? [Any]
            else {
                throw .unknownFormat
            }

            if let itemsView = turn["itemsView"] {
                if !(itemsView is NSNull) {
                    guard let viewName = itemsView as? String else {
                        throw .unknownFormat
                    }
                    switch viewName {
                    case "full":
                        break
                    case "notLoaded", "summary":
                        throw .truncated
                    default:
                        throw .unknownFormat
                    }
                }
            }

            let startedAt = parseUnixSeconds(turn["startedAt"])
            let completedAt = parseUnixSeconds(turn["completedAt"])

            for rawItem in items {
                let item = try requireObject(rawItem)
                guard let itemType = item["type"] as? String, !itemType.isEmpty,
                      let itemID = item["id"] as? String, !itemID.isEmpty
                else {
                    throw .unknownFormat
                }

                switch itemType {
                case "userMessage":
                    guard let content = item["content"] as? [Any] else {
                        throw .unknownFormat
                    }
                    var parts: [String] = []
                    for rawInput in content {
                        let input = try requireObject(rawInput)
                        guard let inputType = input["type"] as? String, !inputType.isEmpty else {
                            throw .unknownFormat
                        }
                        switch inputType {
                        case "text":
                            guard let text = input["text"] as? String else {
                                throw .unknownFormat
                            }
                            let cleaned = TextFilters.stripSystemBlocks(from: text)
                            if !cleaned.isEmpty {
                                parts.append(cleaned)
                            }
                        default:
                            if !codexKnownIgnoredUserInputs.contains(inputType) {
                                ignoredKinds.insert(inputType)
                            }
                        }
                    }
                    let joined = parts.joined(separator: "\n\n")
                    if !joined.isEmpty {
                        entries.append(ConversationEntry(speaker: .person, text: joined, date: startedAt))
                    }

                case "agentMessage":
                    guard let text = item["text"] as? String else {
                        throw .unknownFormat
                    }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        entries.append(ConversationEntry(speaker: .agent, text: trimmed, date: completedAt ?? startedAt))
                    }

                default:
                    if !codexKnownIgnoredItems.contains(itemType) {
                        ignoredKinds.insert(itemType)
                    }
                }
            }
        }

        return Conversation(entries: entries, cliVersion: nil, ignoredKinds: ignoredKinds)
    }

    // MARK: - Antigravity (`transcript.jsonl`)

    private static let antigravityKnownIgnoredTypes: Set<String> = [
        "GENERIC",
        "SYSTEM_MESSAGE",
        "CHECKPOINT",
        "ERROR_MESSAGE",
        "EPHEMERAL_MESSAGE",
        "COMMAND_STATUS",
        "RUN_COMMAND",
        "VIEW_FILE",
        "WRITE_TO_FILE",
        "REPLACE_FILE_CONTENT",
        "TOOL_CALL",
        "TOOL_RESULT",
    ]

    static func antigravity(_ file: URL, maxBytes: Int) throws(ConversationFailure) -> Conversation {
        let data = try SafeFileReader.readRegularFile(file, maxBytes: maxBytes)
        let records = try JSONLines.parse(data)

        var entries: [ConversationEntry] = []
        var ignoredKinds: Set<String> = []
        var cliVersion: String?

        for record in records {
            guard let type = record["type"] as? String, !type.isEmpty else {
                throw .unknownFormat
            }
            if let version = record["cli_version"] as? String, !version.isEmpty {
                cliVersion = version
            }

            let date = nonEmptyString(record["created_at"]).flatMap(TextFilters.parseISO8601)
            let truncatedFields = try parseTruncatedFields(record["truncated_fields"])

            switch type {
            case "USER_INPUT":
                if truncatedFields.contains("content") {
                    throw .truncated
                }
                guard let content = record["content"] as? String else {
                    throw .unknownFormat
                }
                if let source = record["source"] as? String, source == "SYSTEM" {
                    continue
                }
                let cleaned = TextFilters.stripSystemBlocks(from: content)
                if !cleaned.isEmpty {
                    entries.append(ConversationEntry(speaker: .person, text: cleaned, date: date))
                }

            case "PLANNER_RESPONSE":
                guard let rawContent = record["content"], !(rawContent is NSNull) else {
                    // Planner responses with only thinking or tool_calls carry no user-facing reply.
                    continue
                }
                guard let content = rawContent as? String else {
                    throw .unknownFormat
                }
                if truncatedFields.contains("content") {
                    throw .truncated
                }
                let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    entries.append(ConversationEntry(speaker: .agent, text: trimmed, date: date))
                }

            default:
                if !antigravityKnownIgnoredTypes.contains(type) {
                    ignoredKinds.insert(type)
                }
            }
        }

        return Conversation(entries: entries, cliVersion: cliVersion, ignoredKinds: ignoredKinds)
    }

    // MARK: - Helpers

    private static func requireObject(_ value: Any?) throws(ConversationFailure) -> [String: Any] {
        guard let object = value as? [String: Any] else {
            throw .unknownFormat
        }
        return object
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let string = value as? String, !string.isEmpty else {
            return nil
        }
        return string
    }

    private static func parseUnixSeconds(_ value: Any?) -> Date? {
        guard let value, !(value is NSNull) else {
            return nil
        }
        #if canImport(Darwin)
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        return nil
        #else
        if value is Bool {
            return nil
        }
        if let intValue = value as? Int64 {
            return Date(timeIntervalSince1970: Double(intValue))
        }
        if let intValue = value as? Int {
            return Date(timeIntervalSince1970: Double(intValue))
        }
        if let doubleValue = value as? Double {
            return Date(timeIntervalSince1970: doubleValue)
        }
        if let number = value as? NSNumber {
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        return nil
        #endif
    }

    private static func parseTruncatedFields(_ value: Any?) throws(ConversationFailure) -> Set<String> {
        guard let value, !(value is NSNull) else {
            return []
        }
        guard let array = value as? [Any] else {
            throw .unknownFormat
        }
        var set: Set<String> = []
        for element in array {
            guard let field = element as? String else {
                throw .unknownFormat
            }
            set.insert(field)
        }
        return set
    }
}
