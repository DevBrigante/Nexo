#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public enum ConversationReader {
    /// Default maximum extracted speech text per preparation (256 KiB).
    public static let defaultTextBudget = 256 * 1024
    /// Default maximum raw file bytes scanned backward per source (32 MiB).
    public static let defaultMaxBytesRead = 32 * 1024 * 1024
    /// Default maximum bytes allowed for a single JSONL line or Codex page (16 MiB).
    public static let defaultMaxLineBytes = 16 * 1024 * 1024

    public static func claude(
        _ file: URL,
        textBudget: Int = defaultTextBudget,
        maxBytesRead: Int = defaultMaxBytesRead
    ) throws(ConversationFailure) -> Conversation {
        try claude(
            file,
            textBudget: textBudget,
            maxBytesRead: maxBytesRead,
            maxLineBytes: defaultMaxLineBytes,
            expectedUID: geteuid()
        )
    }

    public static func antigravity(
        _ file: URL,
        textBudget: Int = defaultTextBudget,
        maxBytesRead: Int = defaultMaxBytesRead
    ) throws(ConversationFailure) -> Conversation {
        try antigravity(
            file,
            textBudget: textBudget,
            maxBytesRead: maxBytesRead,
            maxLineBytes: defaultMaxLineBytes,
            expectedUID: geteuid()
        )
    }

    public static func codex(
        fetchPage: @Sendable (CodexTurnsRequest) throws -> Data,
        textBudget: Int = defaultTextBudget,
        maxPages: Int = 100
    ) throws(ConversationFailure) -> Conversation {
        try codex(
            fetchPage: fetchPage,
            textBudget: textBudget,
            maxPages: maxPages,
            maxPageBytes: defaultMaxLineBytes
        )
    }

    // MARK: - Claude Code (backward tail reader)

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
        "declined-call",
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

    private static let claudeZeroUUID = "00000000-0000-0000-0000-000000000000"

    private struct AssistantFragment {
        let uuid: String
        let parentUUID: String?
        let text: String?
        let date: Date?
        let lineStartOffset: Int64
        let ignoredKinds: Set<String>
    }

    private struct ActiveAssistantGroup {
        let messageID: String
        var fragments: [AssistantFragment]
    }

    static func claude(
        _ file: URL,
        textBudget: Int,
        maxBytesRead: Int,
        maxLineBytes: Int,
        expectedUID: uid_t
    ) throws(ConversationFailure) -> Conversation {
        let opened = try OpenedRegularFile(file, expectedUID: expectedUID)
        if opened.fileSize == 0 {
            return Conversation(entries: [])
        }

        let effectiveTextBudget = max(0, textBudget)
        var reversedEntries: [ConversationEntry] = []
        var collectedTextBytes = 0
        var cliVersion: String?
        var ignoredKinds: Set<String> = []
        var omittedUncertainCount = 0

        // Live-branch tracking walking backward from EOF.
        var expectedUUID: String?
        var seenLiveBranchStart = false
        var visitedUUIDs: Set<String> = []
        var hitTextBudget = false

        // Parallel tool sibling buffer (M1): assistant blocks sharing a `message.id`
        // that appeared later in the file before we reached an ancestor block on the live branch.
        var pendingSiblingsByMsgID: [String: [AssistantFragment]] = [:]
        var pendingMsgIDOrder: [String] = []
        let maxBufferedMessageGroups = 64
        var activeGroup: ActiveAssistantGroup?

        func recordPendingSibling(messageID: String, fragment: AssistantFragment) {
            if pendingSiblingsByMsgID[messageID] == nil {
                pendingMsgIDOrder.append(messageID)
                if pendingMsgIDOrder.count > maxBufferedMessageGroups {
                    let evicted = pendingMsgIDOrder.removeFirst()
                    pendingSiblingsByMsgID.removeValue(forKey: evicted)
                }
            }
            pendingSiblingsByMsgID[messageID, default: []].append(fragment)
        }

        func flushActiveAssistantGroup() {
            guard let group = activeGroup else { return }
            activeGroup = nil
            // Sort by file offset ascending so multiple text blocks in one API message stay in original order.
            let ordered = group.fragments.sorted { $0.lineStartOffset < $1.lineStartOffset }
            let texts = ordered.compactMap(\.text).filter { !$0.isEmpty }
            guard !texts.isEmpty else { return }
            let combined = texts.joined(separator: "\n\n")
            let primaryID = ordered.first?.uuid
            let date = ordered.last?.date ?? ordered.first?.date
            let entry = ConversationEntry(id: primaryID, kind: .speech(.agent), text: combined, date: date)
            reversedEntries.append(entry)
            collectedTextBytes += combined.utf8.count
        }

        func appendLiveEntry(_ entry: ConversationEntry) {
            flushActiveAssistantGroup()
            reversedEntries.append(entry)
            collectedTextBytes += entry.text.utf8.count
        }

        let summary = try opened.scanBackward(
            from: opened.fileSize,
            maxBytesToScan: maxBytesRead,
            maxLineBytes: maxLineBytes
        ) { line throws(ConversationFailure) -> ScanControl in
            try withScopedAutoreleasePool { () throws(ConversationFailure) -> ScanControl in
                guard let record = try JSONLineParser.parseObject(line.data, allowTruncated: line.isFinalLineWithoutNewline) else {
                    return .continueScanning
                }

                guard let type = record["type"] as? String, !type.isEmpty else {
                    throw .unknownFormat
                }

                if let version = try optionalString(record["version"]), !version.isEmpty, cliVersion == nil {
                    cliVersion = version
                }

                let isSidechain = try optionalBool(record["isSidechain"])
                if isSidechain {
                    return .continueScanning
                }

                // Handle `last-prompt` before we have locked onto a user/assistant live leaf.
                if type == "last-prompt" {
                    if !seenLiveBranchStart,
                       let leaf = try optionalString(record["leafUuid"]),
                       !leaf.isEmpty,
                       leaf != claudeZeroUUID
                    {
                        expectedUUID = leaf
                        seenLiveBranchStart = true
                    }
                    return .continueScanning
                }

                let uuid = try optionalString(record["uuid"])
                let parentUUID = try optionalString(record["parentUuid"])
                let logicalParentUUID = try optionalString(record["logicalParentUuid"])
                let date = try optionalString(record["timestamp"]).flatMap(TextSanitizer.parseISO8601)

                // Every non-sidechain user/assistant record must have a UUID so abandoned branches cannot leak in (G8).
                if type == "user" || type == "assistant" {
                    guard let validUUID = uuid, !validUUID.isEmpty else {
                        throw .unknownFormat
                    }
                    if !seenLiveBranchStart {
                        // Lock the live leaf strictly to user/assistant records (ignoring delayed system/attachment tails: M2).
                        expectedUUID = validUUID
                        seenLiveBranchStart = true
                    }
                } else if !seenLiveBranchStart {
                    // Before seeing any user/assistant or valid last-prompt, track unknown types only.
                    if !claudeKnownIgnoredTypes.contains(type) {
                        ignoredKinds.insert(type)
                    }
                    return .continueScanning
                }

                // If we already reached the root (expectedUUID == nil), nothing older belongs to the live branch.
                guard let targetUUID = expectedUUID else {
                    return .stop
                }

                guard let nodeUUID = uuid, !nodeUUID.isEmpty else {
                    if !claudeKnownIgnoredTypes.contains(type) {
                        ignoredKinds.insert(type)
                    }
                    return .continueScanning
                }

                // Not the expected live node yet: buffer potential parallel assistant siblings (M1) and skip abandoned branches.
                if nodeUUID != targetUUID {
                    if type == "assistant" {
                        let isAPIError = try optionalBool(record["isApiErrorMessage"])
                        let message = try requireObject(record["message"])
                        guard message["content"] != nil else { throw .unknownFormat }
                        let msgID = try optionalString(message["id"])
                        if !isAPIError, let msgID, !msgID.isEmpty {
                            var localIgnored: Set<String> = []
                            let text = try extractClaudeAssistantText(message["content"], ignoredKinds: &localIgnored)
                            recordPendingSibling(
                                messageID: msgID,
                                fragment: AssistantFragment(
                                    uuid: nodeUUID,
                                    parentUUID: parentUUID,
                                    text: text.isEmpty ? nil : text,
                                    date: date,
                                    lineStartOffset: line.lineStartOffset,
                                    ignoredKinds: localIgnored
                                )
                            )
                        } else {
                            try validateClaudeAssistantContent(message["content"])
                        }
                    }
                    return .continueScanning
                }

                // Matched the live branch node!
                guard visitedUUIDs.insert(nodeUUID).inserted else {
                    throw .unknownFormat
                }

                let nextParent: String?
                if type == "system", try optionalString(record["subtype"]) == "compact_boundary" {
                    // Compaction without logicalParentUuid cannot guarantee full history (G8).
                    guard let link = parentUUID ?? logicalParentUUID, !link.isEmpty else {
                        throw .truncated
                    }
                    nextParent = link
                } else {
                    nextParent = parentUUID ?? logicalParentUUID
                }

                switch type {
                case "assistant":
                    let isAPIError = try optionalBool(record["isApiErrorMessage"])
                    let message = try requireObject(record["message"])
                    guard message["content"] != nil else { throw .unknownFormat }
                    let msgID = try optionalString(message["id"])

                    if !isAPIError {
                        let text = try extractClaudeAssistantText(message["content"], ignoredKinds: &ignoredKinds)
                        let fragment = AssistantFragment(
                            uuid: nodeUUID,
                            parentUUID: nextParent,
                            text: text.isEmpty ? nil : text,
                            date: date,
                            lineStartOffset: line.lineStartOffset,
                            ignoredKinds: []
                        )

                        if let msgID, !msgID.isEmpty {
                            if activeGroup?.messageID != msgID {
                                flushActiveAssistantGroup()
                                activeGroup = ActiveAssistantGroup(messageID: msgID, fragments: [])
                            }
                            activeGroup?.fragments.append(fragment)

                            // Attach any later sibling fragments of the same `message.id` that descend from this live node (M1).
                            if let buffered = pendingSiblingsByMsgID.removeValue(forKey: msgID) {
                                let connected = connectedDescendants(of: nodeUUID, in: buffered)
                                for frag in connected {
                                    ignoredKinds.formUnion(frag.ignoredKinds)
                                }
                                activeGroup?.fragments.append(contentsOf: connected)
                            }
                        } else {
                            flushActiveAssistantGroup()
                            if !text.isEmpty {
                                appendLiveEntry(ConversationEntry(id: nodeUUID, kind: .speech(.agent), text: text, date: date))
                            }
                        }
                    } else {
                        flushActiveAssistantGroup()
                        try validateClaudeAssistantContent(message["content"])
                    }

                case "user":
                    flushActiveAssistantGroup()
                    try handleClaudeLiveUserRecord(
                        record,
                        uuid: nodeUUID,
                        date: date,
                        ignoredKinds: &ignoredKinds,
                        omittedUncertainCount: &omittedUncertainCount,
                        emit: appendLiveEntry
                    )

                case "attachment":
                    flushActiveAssistantGroup()
                    try handleClaudeLiveAttachment(
                        record,
                        uuid: nodeUUID,
                        date: date,
                        emit: appendLiveEntry
                    )

                default:
                    flushActiveAssistantGroup()
                    if !claudeKnownIgnoredTypes.contains(type) {
                        ignoredKinds.insert(type)
                    }
                }

                expectedUUID = nextParent

                if expectedUUID == nil {
                    flushActiveAssistantGroup()
                    return .stop
                }

                // Stop once we have filled the text budget and closed any active multi-block assistant message.
                if activeGroup == nil && effectiveTextBudget > 0 && collectedTextBytes >= effectiveTextBudget {
                    hitTextBudget = true
                    return .stop
                }

                return .continueScanning
            }
        }

        flushActiveAssistantGroup()

        let stoppedEarly = hitTextBudget || summary.stoppedByByteBudget
        if !stoppedEarly && expectedUUID != nil {
            // Reached byte 0 of the file while still expecting an ancestor UUID: history is truncated.
            throw .truncated
        }

        return Conversation(
            entries: Array(reversedEntries.reversed()),
            cliVersion: cliVersion,
            ignoredKinds: ignoredKinds,
            omittedUncertainCount: omittedUncertainCount,
            hasOlderUnread: stoppedEarly && expectedUUID != nil
        )
    }

    /// Returns fragments from `candidates` whose `parentUUID` chain reaches `rootUUID` (directly or via other candidates).
    private static func connectedDescendants(of rootUUID: String, in candidates: [AssistantFragment]) -> [AssistantFragment] {
        var connectedIDs: Set<String> = [rootUUID]
        var result: [AssistantFragment] = []
        var progress = true
        while progress {
            progress = false
            for frag in candidates where !connectedIDs.contains(frag.uuid) {
                if let p = frag.parentUUID, connectedIDs.contains(p) {
                    connectedIDs.insert(frag.uuid)
                    result.append(frag)
                    progress = true
                }
            }
        }
        return result
    }

    private static func handleClaudeLiveAttachment(
        _ record: [String: Any],
        uuid: String,
        date: Date?,
        emit: (ConversationEntry) -> Void
    ) throws(ConversationFailure) {
        guard let attachment = record["attachment"] as? [String: Any] else {
            return
        }
        guard let attType = try optionalString(attachment["type"]), attType == "queued_command" else {
            return
        }
        let commandMode = try optionalString(attachment["commandMode"])
        let originKind = try parseOriginKind(attachment["origin"])
        guard commandMode == "prompt", originKind == "human" else {
            return
        }
        guard let prompt = try optionalString(attachment["prompt"]) else {
            throw .unknownFormat
        }
        let cleaned = formatPersonOrProgramText(prompt)
        if !cleaned.isEmpty {
            emit(ConversationEntry(id: uuid, kind: .speech(.person), text: cleaned, date: date))
        }
    }

    private static func handleClaudeLiveUserRecord(
        _ record: [String: Any],
        uuid: String,
        date: Date?,
        ignoredKinds: inout Set<String>,
        omittedUncertainCount: inout Int,
        emit: (ConversationEntry) -> Void
    ) throws(ConversationFailure) {
        let isMeta = try optionalBool(record["isMeta"])
        let isCompactSummary = try optionalBool(record["isCompactSummary"])
        let message = try requireObject(record["message"])
        guard let contentValue = message["content"] else {
            throw .unknownFormat
        }

        if isMeta || isCompactSummary {
            try validateClaudeUserContent(contentValue)
            return
        }

        let originKind = try parseOriginKind(record["origin"])
        let promptSource = try optionalString(record["promptSource"])
        let holdsPersonsWords = try optionalBool(record["holdsPersonsWords"])
        let userFeedback = try optionalString(record["userFeedback"])

        // 1. Explicit tool rejection feedback written by the person (`userFeedback`).
        if let userFeedback, !userFeedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cleaned = formatPersonOrProgramText(userFeedback)
            if !cleaned.isEmpty {
                emit(ConversationEntry(id: uuid, kind: .speech(.person), text: cleaned, date: date))
            }
            return
        }

        // 2. Answers to `AskUserQuestion` in `toolUseResult.answers`, paired with the question text.
        if let answersText = try extractAskUserAnswers(from: record["toolUseResult"]) {
            emit(ConversationEntry(id: uuid, kind: .speech(.person), text: answersText, date: date))
            return
        }

        // 3. Rejection reason carried inside `tool_result` with `holdsPersonsWords: true` and `permissionDecision.decision == "reject"`.
        if holdsPersonsWords,
           let perm = record["permissionDecision"] as? [String: Any],
           try optionalString(perm["decision"]) == "reject"
        {
            if let reason = try extractToolResultText(contentValue) {
                let cleaned = formatPersonOrProgramText(reason)
                if !cleaned.isEmpty {
                    emit(ConversationEntry(id: uuid, kind: .speech(.person), text: cleaned, date: date))
                }
            }
            return
        }

        // Extract raw text from `message.content` (ignoring `tool_result`, `image`, `document` blocks).
        let extracted = try extractClaudeRawUserText(contentValue, ignoredKinds: &ignoredKinds)
        if extracted.onlyToolResultsOrMedia {
            return
        }

        let sanitizedRaw = TextSanitizer.sanitizeMultiline(extracted.text)
        let trimmedRaw = sanitizedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedRaw.isEmpty {
            return
        }

        // 4. Known CLI system origin (`promptSource == "system"` or `origin.kind == "task-notification"`): drop entire record.
        if promptSource == "system" || originKind == "task-notification" {
            return
        }

        // 5. User interruption markers (not speech): emit explicit interruption marker.
        if originKind == nil && promptSource == nil && isInterruptionMarker(trimmedRaw) {
            emit(ConversationEntry(id: uuid, kind: .interruption, text: "A pessoa interrompeu o agente", date: date))
            return
        }

        // 6. Local `!command` and local CLI output records (without human origin/promptSource): drop entire record (B1, B2).
        if originKind == nil && promptSource == nil {
            if let lead = TextSanitizer.leadingTagName(of: trimmedRaw) {
                if TextSanitizer.claudeLocalOutputTags.contains(lead) {
                    return
                }
                if lead == "command-name" || lead == "command-message" || lead == "command-args" {
                    // Local command (e.g. `/compact` with empty args): keep only if non-empty `<command-args>` exists.
                    if let cmdText = extractSlashCommandPrompt(from: sanitizedRaw) {
                        emit(ConversationEntry(id: uuid, kind: .speech(.person), text: cmdText, date: date))
                    }
                    return
                }
            }
        }

        // 7. Proven human authorship: `origin.kind == "human"` OR (`origin == nil` and `promptSource` in `typed`/`queued`).
        if originKind == "human" || (originKind == nil && (promptSource == "typed" || promptSource == "queued")) {
            // Custom `/command` with `<command-name>` / `<command-args>`: extract only the command + user args.
            if let lead = TextSanitizer.leadingTagName(of: trimmedRaw),
               lead == "command-name" || lead == "command-message" || lead == "command-args",
               trimmedRaw.range(of: "<command-args>", options: [.caseInsensitive]) != nil
            {
                if let cmdText = extractSlashCommandPrompt(from: sanitizedRaw) {
                    emit(ConversationEntry(id: uuid, kind: .speech(.person), text: cmdText, date: date))
                }
                return
            }

            // Preserve all text typed or pasted by the person, unwrapping `<pasted_content>` and neutralizing tags (B3, G9).
            let cleaned = formatPersonOrProgramText(extracted.text)
            if !cleaned.isEmpty {
                emit(ConversationEntry(id: uuid, kind: .speech(.person), text: cleaned, date: date))
            }
            return
        }

        // 8. Proven program prompt (`origin == nil` and `promptSource == "sdk"`): third speaker `.program`.
        if originKind == nil && promptSource == "sdk" {
            let cleaned = formatPersonOrProgramText(extracted.text)
            if !cleaned.isEmpty {
                emit(ConversationEntry(id: uuid, kind: .speech(.program), text: cleaned, date: date))
            }
            return
        }

        // 9. Uncertain authorship: never guess it was the person; omit AND warn (Decision 1).
        omittedUncertainCount += 1
    }

    private static func formatPersonOrProgramText(_ raw: String) -> String {
        let sanitized = TextSanitizer.sanitizeMultiline(raw)
        let unwrapped = TextSanitizer.unwrapPastedContent(sanitized)
        return TextSanitizer.neutralizeSystemTags(unwrapped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractSlashCommandPrompt(from sanitized: String) -> String? {
        guard let rawArgs = TextSanitizer.extractTagContent("command-args", from: sanitized) else {
            return nil
        }
        let args = TextSanitizer.neutralizeSystemTags(
            TextSanitizer.unwrapPastedContent(rawArgs)
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !args.isEmpty else { return nil }

        if let rawName = TextSanitizer.extractTagContent("command-name", from: sanitized)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawName.isEmpty
        {
            return "\(TextSanitizer.neutralizeSystemTags(rawName)): \(args)"
        }
        return args
    }

    private static func isInterruptionMarker(_ trimmed: String) -> Bool {
        trimmed == "[Request interrupted by user]"
            || trimmed == "[Request interrupted by user for tool use]"
    }

    private static func extractAskUserAnswers(from rawToolUseResult: Any?) throws(ConversationFailure) -> String? {
        guard let result = rawToolUseResult as? [String: Any],
              let rawAnswers = result["answers"],
              !(rawAnswers is NSNull)
        else {
            return nil
        }
        guard let answers = rawAnswers as? [String: Any], !answers.isEmpty else {
            return nil
        }

        // Follow question order from `questions` array when present; fall back to sorted keys for determinism.
        var orderedQuestions: [String] = []
        if let questions = result["questions"] as? [Any] {
            for item in questions {
                if let qObj = item as? [String: Any], let q = qObj["question"] as? String, !q.isEmpty {
                    if !orderedQuestions.contains(q) {
                        orderedQuestions.append(q)
                    }
                }
            }
        }
        for key in answers.keys.sorted() where !orderedQuestions.contains(key) {
            orderedQuestions.append(key)
        }

        var blocks: [String] = []
        for question in orderedQuestions {
            guard let rawAnswer = answers[question] else { continue }
            let answerString: String
            if let str = rawAnswer as? String {
                answerString = str
            } else if let arr = rawAnswer as? [String] {
                answerString = arr.joined(separator: ", ")
            } else {
                continue
            }
            let cleanQ = TextSanitizer.cleanAndNeutralizeSpeech(question).trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanA = TextSanitizer.cleanAndNeutralizeSpeech(answerString).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanA.isEmpty {
                blocks.append("Pergunta: \(cleanQ)\nResposta: \(cleanA)")
            }
        }

        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }

    private static func extractToolResultText(_ content: Any) throws(ConversationFailure) -> String? {
        guard let blocks = content as? [Any] else { return nil }
        var parts: [String] = []
        for rawBlock in blocks {
            let block = try requireObject(rawBlock)
            guard let blockType = block["type"] as? String, !blockType.isEmpty else {
                throw .unknownFormat
            }
            guard blockType == "tool_result" else { continue }
            if let str = block["content"] as? String, !str.isEmpty {
                parts.append(str)
            } else if let subBlocks = block["content"] as? [Any] {
                for rawSub in subBlocks {
                    if let sub = rawSub as? [String: Any],
                       sub["type"] as? String == "text",
                       let txt = sub["text"] as? String, !txt.isEmpty
                    {
                        parts.append(txt)
                    }
                }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func extractClaudeRawUserText(
        _ content: Any,
        ignoredKinds: inout Set<String>
    ) throws(ConversationFailure) -> (text: String, onlyToolResultsOrMedia: Bool) {
        if let string = content as? String {
            return (string, false)
        }
        guard let blocks = content as? [Any] else {
            throw .unknownFormat
        }
        var parts: [String] = []
        var sawTextBlock = false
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
                sawTextBlock = true
                parts.append(text)
            default:
                if !claudeKnownIgnoredUserBlocks.contains(blockType) {
                    ignoredKinds.insert(blockType)
                }
            }
        }
        return (parts.joined(separator: "\n\n"), !sawTextBlock)
    }

    private static func validateClaudeUserContent(_ content: Any) throws(ConversationFailure) {
        if content is String { return }
        guard let blocks = content as? [Any] else { throw .unknownFormat }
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
            return TextSanitizer.cleanAndNeutralizeSpeech(string).trimmingCharacters(in: .whitespacesAndNewlines)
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
                let cleaned = TextSanitizer.cleanAndNeutralizeSpeech(text).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    parts.append(cleaned)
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
        if content is String { return }
        guard let blocks = content as? [Any] else { throw .unknownFormat }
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

    // MARK: - Codex (`thread/turns/list` descending page fetcher)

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

    static func codex(
        fetchPage: @Sendable (CodexTurnsRequest) throws -> Data,
        textBudget: Int,
        maxPages: Int,
        maxPageBytes: Int
    ) throws(ConversationFailure) -> Conversation {
        let effectiveTextBudget = max(0, textBudget)
        var reversedEntries: [ConversationEntry] = []
        var collectedTextBytes = 0
        var ignoredKinds: Set<String> = []
        var seenCursors: Set<String> = []
        var currentCursor: String?
        var previousStartedAt: Int64?
        var pagesFetched = 0
        var hasOlderUnread = false

        while true {
            if pagesFetched >= maxPages {
                hasOlderUnread = true
                break
            }

            let request = CodexTurnsRequest(cursor: currentCursor, sortDirection: .descending, itemsView: "full")
            let pageData: Data
            do {
                pageData = try fetchPage(request)
            } catch let failure as ConversationFailure {
                throw failure
            } catch {
                throw .fetchFailed
            }
            pagesFetched += 1

            guard pageData.count <= maxPageBytes else {
                throw .tooLarge
            }

            let nextCursor: String? = try withScopedAutoreleasePool { () throws(ConversationFailure) -> String? in
                let root = try JSONLineParser.parsePayloadObject(pageData)
                guard let turns = root["data"] as? [Any] else {
                    throw .unknownFormat
                }

                let pageNextCursor: String?
                if let rawNext = root["nextCursor"], !(rawNext is NSNull) {
                    guard let str = rawNext as? String, !str.isEmpty else {
                        throw .unknownFormat
                    }
                    pageNextCursor = str
                } else {
                    pageNextCursor = nil
                }

                for (turnIndex, rawTurn) in turns.enumerated() {
                    let turn = try requireObject(rawTurn)
                    guard let turnID = turn["id"] as? String, !turnID.isEmpty,
                          let status = turn["status"] as? String, !status.isEmpty,
                          let items = turn["items"] as? [Any]
                    else {
                        throw .unknownFormat
                    }

                    // Validate `itemsView`: must be absent/null or `"full"`.
                    if let rawView = turn["itemsView"], !(rawView is NSNull) {
                        guard let viewName = rawView as? String else {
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

                    // Verify descending turn order via `startedAt` (G5).
                    let startedAtSeconds = try optionalInt64(turn["startedAt"])
                    if let started = startedAtSeconds {
                        if let previous = previousStartedAt, started > previous {
                            throw .unknownFormat
                        }
                        previousStartedAt = started
                    }
                    let startedDate = startedAtSeconds.map { Date(timeIntervalSince1970: Double($0)) }
                    let completedDate = try optionalInt64(turn["completedAt"]).map { Date(timeIntervalSince1970: Double($0)) }

                    // Items within a turn are chronological (user -> agent), so collect in turn order then append reversed.
                    var turnEntries: [ConversationEntry] = []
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
                                    // Clean BEFORE stripping balanced CLI wrappers, then neutralize remaining tags (G9, M4).
                                    let sanitized = TextSanitizer.sanitizeMultiline(text)
                                    let stripped = TextSanitizer.stripBalancedTagBlocks(sanitized, tags: TextSanitizer.codexSystemWrapperTags)
                                    let neutralized = TextSanitizer.neutralizeSystemTags(stripped)
                                        .trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !neutralized.isEmpty {
                                        parts.append(neutralized)
                                    }
                                default:
                                    if !codexKnownIgnoredUserInputs.contains(inputType) {
                                        ignoredKinds.insert(inputType)
                                    }
                                }
                            }
                            let joined = parts.joined(separator: "\n\n")
                            if !joined.isEmpty {
                                turnEntries.append(ConversationEntry(
                                    id: "\(turnID)/\(itemID)",
                                    kind: .speech(.person),
                                    text: joined,
                                    date: startedDate
                                ))
                            }

                        case "agentMessage":
                            guard let text = item["text"] as? String else {
                                throw .unknownFormat
                            }
                            let cleaned = TextSanitizer.cleanAndNeutralizeSpeech(text)
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if !cleaned.isEmpty {
                                turnEntries.append(ConversationEntry(
                                    id: "\(turnID)/\(itemID)",
                                    kind: .speech(.agent),
                                    text: cleaned,
                                    date: completedDate ?? startedDate
                                ))
                            }

                        default:
                            if !codexKnownIgnoredItems.contains(itemType) {
                                ignoredKinds.insert(itemType)
                            }
                        }
                    }

                    // Append this turn's entries newest-first, stopping cleanly if text budget is reached.
                    for entry in turnEntries.reversed() {
                        reversedEntries.append(entry)
                        collectedTextBytes += entry.text.utf8.count
                    }
                    if effectiveTextBudget > 0 && collectedTextBytes >= effectiveTextBudget {
                        if turnIndex < turns.count - 1 || pageNextCursor != nil {
                            hasOlderUnread = true
                        }
                        return nil
                    }
                }

                return pageNextCursor
            }

            if hasOlderUnread {
                break
            }

            guard let nextCursor else {
                break
            }
            guard seenCursors.insert(nextCursor).inserted else {
                // Server returned a repeated cursor: reject infinite pagination loop (G5).
                throw .unknownFormat
            }
            currentCursor = nextCursor
        }

        return Conversation(
            entries: Array(reversedEntries.reversed()),
            cliVersion: nil,
            ignoredKinds: ignoredKinds,
            omittedUncertainCount: 0,
            hasOlderUnread: hasOlderUnread
        )
    }

    // MARK: - Antigravity (`transcript.jsonl`, backward tail reader)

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

    static func antigravity(
        _ file: URL,
        textBudget: Int,
        maxBytesRead: Int,
        maxLineBytes: Int,
        expectedUID: uid_t
    ) throws(ConversationFailure) -> Conversation {
        let opened = try OpenedRegularFile(file, expectedUID: expectedUID)
        if opened.fileSize == 0 {
            return Conversation(entries: [])
        }

        let effectiveTextBudget = max(0, textBudget)
        var reversedEntries: [ConversationEntry] = []
        var collectedTextBytes = 0
        var cliVersion: String?
        var ignoredKinds: Set<String> = []
        var omittedUncertainCount = 0

        // Backward rewind/update tracking (G6, updated with real `/rewind` sample):
        // - Walking backward, `lowestKeptStep` is the smallest `step_index` accepted on the live timeline so far.
        // - If `lowestKeptWasUserInput` is true, earlier records with `step_index >= lowestKeptStep` belong to a
        //   rewound branch and are discarded until we drop below `lowestKeptStep`.
        // - A repeated `PLANNER_RESPONSE` at the exact same `step_index` whose earlier record has `status == "ACTIVE"`
        //   (while the newer accepted record is `PLANNER_RESPONSE`) is an in-place update: keep only the newest.
        // - Any other repeated or backwards `step_index` is rejected with `.unknownFormat`.
        var lowestKeptStep: Int?
        var lowestKeptWasUserInput = false
        var lastAcceptedStep: (index: Int, type: String, status: String?)?
        var hitTextBudget = false

        let summary = try opened.scanBackward(
            from: opened.fileSize,
            maxBytesToScan: maxBytesRead,
            maxLineBytes: maxLineBytes
        ) { line throws(ConversationFailure) -> ScanControl in
            try withScopedAutoreleasePool { () throws(ConversationFailure) -> ScanControl in
                guard let record = try JSONLineParser.parseObject(line.data, allowTruncated: line.isFinalLineWithoutNewline) else {
                    return .continueScanning
                }

                guard let type = record["type"] as? String, !type.isEmpty else {
                    throw .unknownFormat
                }

                guard let stepIndex = try optionalInt(record["step_index"]), stepIndex >= 0 else {
                    throw .unknownFormat
                }

                let status = try optionalString(record["status"])

                if let lowest = lowestKeptStep {
                    if stepIndex >= lowest {
                        if lowestKeptWasUserInput {
                            // Discarded rewound branch replaced by a newer USER_INPUT at `lowest`.
                            return .continueScanning
                        }
                        if stepIndex == lowest,
                           type == "PLANNER_RESPONSE",
                           let last = lastAcceptedStep,
                           last.index == stepIndex,
                           last.type == "PLANNER_RESPONSE",
                           status == "ACTIVE"
                        {
                            // Earlier streaming update (`ACTIVE`) superseded by the newer record at the same step.
                            return .continueScanning
                        }
                        throw .unknownFormat
                    }
                }

                lowestKeptStep = stepIndex
                lowestKeptWasUserInput = (type == "USER_INPUT")
                lastAcceptedStep = (index: stepIndex, type: type, status: status)

                if let version = try optionalString(record["cli_version"]), !version.isEmpty, cliVersion == nil {
                    cliVersion = version
                }

                let date = try optionalString(record["created_at"]).flatMap(TextSanitizer.parseISO8601)
                let truncatedFields = try parseTruncatedFields(record["truncated_fields"])
                let source = try optionalString(record["source"])

                switch type {
                case "USER_INPUT":
                    if truncatedFields.contains("content") {
                        throw .truncated
                    }
                    guard let content = record["content"] as? String else {
                        throw .unknownFormat
                    }
                    if let status, status != "DONE" {
                        return .continueScanning
                    }
                    // Only `USER_EXPLICIT` is accepted as person speech; any other origin is omitted with notice.
                    if source == "USER_EXPLICIT" {
                        let cleaned = cleanAntigravityUserInput(content)
                        if !cleaned.isEmpty {
                            let entry = ConversationEntry(
                                id: "step:\(stepIndex)",
                                kind: .speech(.person),
                                text: cleaned,
                                date: date
                            )
                            reversedEntries.append(entry)
                            collectedTextBytes += cleaned.utf8.count
                        }
                    } else {
                        omittedUncertainCount += 1
                    }

                case "PLANNER_RESPONSE":
                    guard let rawContent = record["content"], !(rawContent is NSNull) else {
                        return .continueScanning
                    }
                    guard let content = rawContent as? String else {
                        throw .unknownFormat
                    }
                    if truncatedFields.contains("content") {
                        throw .truncated
                    }
                    if let status, status != "DONE" {
                        return .continueScanning
                    }
                    // Only `MODEL` is accepted as agent speech; any other origin is omitted with notice.
                    if source == "MODEL" {
                        let cleaned = TextSanitizer.cleanAndNeutralizeSpeech(content)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            let entry = ConversationEntry(
                                id: "step:\(stepIndex)",
                                kind: .speech(.agent),
                                text: cleaned,
                                date: date
                            )
                            reversedEntries.append(entry)
                            collectedTextBytes += cleaned.utf8.count
                        }
                    } else {
                        omittedUncertainCount += 1
                    }

                default:
                    if !antigravityKnownIgnoredTypes.contains(type) {
                        ignoredKinds.insert(type)
                    }
                }

                if effectiveTextBudget > 0 && collectedTextBytes >= effectiveTextBudget {
                    hitTextBudget = true
                    return .stop
                }

                return .continueScanning
            }
        }

        let hasOlderUnread = (hitTextBudget || summary.stoppedByByteBudget) && !summary.reachedStartOfFile

        return Conversation(
            entries: Array(reversedEntries.reversed()),
            cliVersion: cliVersion,
            ignoredKinds: ignoredKinds,
            omittedUncertainCount: omittedUncertainCount,
            hasOlderUnread: hasOlderUnread
        )
    }

    private static func cleanAntigravityUserInput(_ raw: String) -> String {
        let sanitized = TextSanitizer.sanitizeMultiline(raw)
        // Real Antigravity `USER_INPUT` wraps user text in `<USER_REQUEST>...</USER_REQUEST>` alongside
        // `<ADDITIONAL_METADATA>` and `<USER_SETTINGS_CHANGE>`. Keep ONLY the `<USER_REQUEST>` content.
        if let outer = TextSanitizer.extractTagContent("user_request", from: sanitized) {
            let stripped = TextSanitizer.stripBalancedTagBlocks(outer, tags: TextSanitizer.antigravityWrapperTags)
            // Some harnesses nest a lowercase `<user_request>` inside `<USER_REQUEST>`.
            let body = TextSanitizer.extractTagContent("user_request", from: stripped) ?? stripped
            return TextSanitizer.neutralizeSystemTags(body).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let stripped = TextSanitizer.stripBalancedTagBlocks(sanitized, tags: TextSanitizer.antigravityWrapperTags)
        return TextSanitizer.neutralizeSystemTags(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Strict JSON Field Helpers

    private static func requireObject(_ value: Any?) throws(ConversationFailure) -> [String: Any] {
        guard let object = value as? [String: Any] else {
            throw .unknownFormat
        }
        return object
    }

    private static func optionalString(_ value: Any?) throws(ConversationFailure) -> String? {
        guard let value, !(value is NSNull) else {
            return nil
        }
        guard let string = value as? String else {
            throw .unknownFormat
        }
        return string
    }

    private static func isJSONBoolean(_ number: NSNumber) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        return type(of: number) == type(of: NSNumber(value: true))
        #endif
    }

    private static func optionalBool(_ value: Any?) throws(ConversationFailure) -> Bool {
        guard let value, !(value is NSNull) else {
            return false
        }
        if let number = value as? NSNumber {
            guard isJSONBoolean(number) else {
                throw .unknownFormat
            }
            return number.boolValue
        }
        if type(of: value) == Bool.self, let boolValue = value as? Bool {
            return boolValue
        }
        throw .unknownFormat
    }

    private static func optionalInt(_ value: Any?) throws(ConversationFailure) -> Int? {
        guard let value, !(value is NSNull) else {
            return nil
        }
        if let number = value as? NSNumber {
            guard !isJSONBoolean(number) else {
                throw .unknownFormat
            }
            let doubleVal = number.doubleValue
            guard doubleVal.isFinite, doubleVal == floor(doubleVal),
                  doubleVal >= Double(Int.min), doubleVal <= Double(Int.max)
            else {
                throw .unknownFormat
            }
            return Int(doubleVal)
        }
        if type(of: value) == Int.self, let intValue = value as? Int {
            return intValue
        }
        throw .unknownFormat
    }

    private static func optionalInt64(_ value: Any?) throws(ConversationFailure) -> Int64? {
        guard let value, !(value is NSNull) else {
            return nil
        }
        if let number = value as? NSNumber {
            guard !isJSONBoolean(number) else {
                throw .unknownFormat
            }
            let doubleVal = number.doubleValue
            guard doubleVal.isFinite, doubleVal == floor(doubleVal) else {
                throw .unknownFormat
            }
            return number.int64Value
        }
        if type(of: value) == Int64.self, let int64Value = value as? Int64 {
            return int64Value
        }
        if type(of: value) == Int.self, let intValue = value as? Int {
            return Int64(intValue)
        }
        throw .unknownFormat
    }

    private static func parseOriginKind(_ value: Any?) throws(ConversationFailure) -> String? {
        guard let value, !(value is NSNull) else {
            return nil
        }
        guard let obj = value as? [String: Any] else {
            throw .unknownFormat
        }
        return try optionalString(obj["kind"])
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
