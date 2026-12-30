#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

enum ConversationReader {
    // MARK: - Claude Code

    private static let claudeKnownIgnoredTypes: Set<String> = [
        "attachment", "system", "last-prompt", "api-request-blob", "api-request-route",
        "api-request", "api-request-shape", "queue-operation", "atis-latch", "cost-state",
        "declined-call", "mode", "permission-mode", "tools-used", "file-history-snapshot",
        "call-started", "progress", "summary", "custom-title", "agent-name", "pr-link",
    ]
    private static let claudeUserIgnoredBlocks: Set<String> = ["tool_result", "image", "document"]
    private static let claudeAssistantIgnoredBlocks: Set<String> = [
        "thinking", "redacted_thinking", "tool_use", "server_tool_use", "web_search_tool_result",
    ]
    private static let claudeZeroUUID = "00000000-0000-0000-0000-000000000000"

    private struct AssistantFragment {
        let uuid: String
        let parentUUID: String?
        let text: String?
        let startOffset: Int64
        let ignoredKinds: Set<String>
    }

    private struct ClaudePass {
        var entries: [ConversationEntry] = [] // oldest -> newest
        var ignoredKinds: Set<String> = []
        var omittedUncertain = 0
        var skippedOversized = 0
        var speechBytes = 0
        var matchedNodes = 0
        var usedLastPrompt = false
        var expectedUUID: String?
        var stoppedEarly = false
        var hitReadLimit = false
        var hasOlderUnread = false
        var fallbackLeaf: (endOffset: Int64, uuid: String)?
        var resumeAfterOversized: (endOffset: Int64, uuid: String)?

        func conversation(chainBroken: Bool = false) -> Conversation {
            Conversation(
                entries: entries, ignoredKinds: ignoredKinds, omittedUncertainCount: omittedUncertain,
                skippedOversizedLines: skippedOversized, chainBrokenBySkippedLine: chainBroken,
                hasOlderUnread: hasOlderUnread, hitReadByteLimit: hitReadLimit
            )
        }
    }

    static func claude(
        _ file: URL,
        speechBudget: Int = HandoffLimits.standard.maxPackageBytes,
        limits: HandoffLimits = .standard,
        expectedUID: uid_t = geteuid()
    ) throws(ConversationFailure) -> Conversation {
        let opened = try OpenedRegularFile(file, expectedUID: expectedUID)
        if opened.fileSize == 0 { return Conversation(entries: []) }
        let budget = max(0, speechBudget)

        var current = try scanClaude(opened: opened, from: opened.fileSize, expectedUUID: nil, allowLastPrompt: true, budget: budget, limits: limits)

        // Bloqueador 2: if `last-prompt` points to a record not yet written, fall back to the latest live leaf.
        if current.usedLastPrompt && current.matchedNodes == 0 {
            guard let fallback = current.fallbackLeaf else {
                return Conversation(
                    entries: [], ignoredKinds: current.ignoredKinds, skippedOversizedLines: current.skippedOversized,
                    hasOlderUnread: current.hitReadLimit, hitReadByteLimit: current.hitReadLimit
                )
            }
            let priorOversized = current.skippedOversized
            let priorIgnored = current.ignoredKinds
            current = try scanClaude(opened: opened, from: fallback.endOffset, expectedUUID: fallback.uuid, allowLastPrompt: false, budget: budget, limits: limits)
            current.skippedOversized += priorOversized
            current.ignoredKinds.formUnion(priorIgnored)
        }

        // Bloqueador 4: if a skipped oversized line broke the parent chain, continue from the readable point before it.
        if !current.stoppedEarly && current.expectedUUID != nil {
            guard current.skippedOversized > 0 else { throw .truncated }
            guard let resume = current.resumeAfterOversized, current.speechBytes < budget else {
                return current.conversation(chainBroken: true)
            }
            let older = try scanClaude(opened: opened, from: resume.endOffset, expectedUUID: resume.uuid, allowLastPrompt: false, budget: budget - current.speechBytes, limits: limits)
            if !older.stoppedEarly && older.expectedUUID != nil && older.skippedOversized == 0 { throw .truncated }
            return Conversation(
                entries: older.entries + current.entries,
                ignoredKinds: current.ignoredKinds.union(older.ignoredKinds),
                omittedUncertainCount: current.omittedUncertain + older.omittedUncertain,
                skippedOversizedLines: current.skippedOversized + older.skippedOversized,
                chainBrokenBySkippedLine: true,
                hasOlderUnread: older.hasOlderUnread,
                hitReadByteLimit: current.hitReadLimit || older.hitReadLimit
            )
        }

        return current.conversation()
    }

    private static func scanClaude(
        opened: OpenedRegularFile,
        from startOffset: Int64,
        expectedUUID initialUUID: String?,
        allowLastPrompt: Bool,
        budget: Int,
        limits: HandoffLimits
    ) throws(ConversationFailure) -> ClaudePass {
        var reversed: [ConversationEntry] = []
        var pass = ClaudePass()
        pass.expectedUUID = initialUUID
        var locked = (initialUUID != nil)
        var visited: Set<String> = []
        var hitBudget = false
        var speechBytes = 0
        var pendingSiblings: [String: [AssistantFragment]] = [:]
        var pendingOrder: [String] = []
        var activeGroup: (id: String, fragments: [AssistantFragment])?

        func emit(_ kind: ConversationEntry.Kind, _ text: String) {
            let clipped: (text: String, wasCut: Bool) = if case .speech = kind {
                TextSanitizer.clipSingleSpeech(text, maxBytes: limits.maxSingleSpeechBytes)
            } else {
                (text, false)
            }
            reversed.append(ConversationEntry(kind: kind, text: clipped.text, wasMiddleCut: clipped.wasCut))
            speechBytes += clipped.text.utf8.count
        }

        func flushGroup() {
            guard let group = activeGroup else { return }
            activeGroup = nil
            let texts = group.fragments.sorted { $0.startOffset < $1.startOffset }.compactMap(\.text).filter { !$0.isEmpty }
            if !texts.isEmpty { emit(.speech(.agent), texts.joined(separator: "\n\n")) }
        }

        var sawOversizedWhileTracking = false

        let summary = try opened.scanBackward(from: startOffset, maxBytesToScan: limits.maxBytesReadPerSource, maxLineBytes: limits.maxLineBytes) { item throws(ConversationFailure) -> ScanControl in
            switch item {
            case .oversized:
                pass.skippedOversized += 1
                if locked { sawOversizedWhileTracking = true }
                return .continueScanning

            case .line(let data, let lineStart, let lineEnd, let isFinalNoNL):
                return try withScopedAutoreleasePool { () throws(ConversationFailure) -> ScanControl in
                    guard let record = try JSONLineParser.parseObject(data, allowTruncated: isFinalNoNL) else { return .continueScanning }
                    guard let type = record["type"] as? String, !type.isEmpty else { throw .unknownFormat }
                    if try optionalBool(record["isSidechain"]) { return .continueScanning }

                    if type == "last-prompt" {
                        if allowLastPrompt, !locked, let leaf = try optionalString(record["leafUuid"]), !leaf.isEmpty, leaf != claudeZeroUUID {
                            pass.expectedUUID = leaf; locked = true; pass.usedLastPrompt = true
                        }
                        return .continueScanning
                    }

                    let uuid = try optionalString(record["uuid"])
                    let parentUUID = try optionalString(record["parentUuid"])
                    let logicalParentUUID = try optionalString(record["logicalParentUuid"])
                    let isQueuedAtt = (type == "attachment") && ((record["attachment"] as? [String: Any])?["type"] as? String == "queued_command")

                    if type == "user" || type == "assistant" {
                        guard let validUUID = uuid, !validUUID.isEmpty else { throw .unknownFormat }
                        if pass.fallbackLeaf == nil { pass.fallbackLeaf = (lineEnd, validUUID) }
                        if sawOversizedWhileTracking && pass.resumeAfterOversized == nil { pass.resumeAfterOversized = (lineEnd, validUUID) }
                        if !locked { pass.expectedUUID = validUUID; locked = true }
                    } else if isQueuedAtt, let validUUID = uuid, !validUUID.isEmpty {
                        if pass.fallbackLeaf == nil { pass.fallbackLeaf = (lineEnd, validUUID) }
                        if sawOversizedWhileTracking && pass.resumeAfterOversized == nil { pass.resumeAfterOversized = (lineEnd, validUUID) }
                        if !locked { pass.expectedUUID = validUUID; locked = true }
                    } else if !locked {
                        if !claudeKnownIgnoredTypes.contains(type) { pass.ignoredKinds.insert(type) }
                        return .continueScanning
                    }

                    guard let targetUUID = pass.expectedUUID else { return .stop }
                    guard let nodeUUID = uuid, !nodeUUID.isEmpty else {
                        if !claudeKnownIgnoredTypes.contains(type) { pass.ignoredKinds.insert(type) }
                        return .continueScanning
                    }

                    if nodeUUID != targetUUID {
                        if type == "assistant" {
                            let isErr = try optionalBool(record["isApiErrorMessage"])
                            let msg = try requireObject(record["message"])
                            let msgID = try optionalString(msg["id"])
                            var localIgnored: Set<String> = []
                            let extracted = try extractClaudeBlocks(msg["content"], knownIgnored: claudeAssistantIgnoredBlocks, ignoredKinds: &localIgnored)
                            if !isErr, let msgID, !msgID.isEmpty {
                                let clean = TextSanitizer.cleanAndNeutralizeSpeech(extracted.text).trimmingCharacters(in: .whitespacesAndNewlines)
                                if pendingSiblings[msgID] == nil {
                                    pendingOrder.append(msgID)
                                    if pendingOrder.count > 64 { pendingSiblings.removeValue(forKey: pendingOrder.removeFirst()) }
                                }
                                pendingSiblings[msgID, default: []].append(AssistantFragment(
                                    uuid: nodeUUID, parentUUID: parentUUID, text: clean.isEmpty ? nil : clean, startOffset: lineStart, ignoredKinds: localIgnored
                                ))
                            }
                        }
                        return .continueScanning
                    }

                    guard visited.insert(nodeUUID).inserted else { throw .unknownFormat }
                    let nextParent: String?
                    if type == "system", try optionalString(record["subtype"]) == "compact_boundary" {
                        guard let link = parentUUID ?? logicalParentUUID, !link.isEmpty else { throw .truncated }
                        nextParent = link
                    } else {
                        nextParent = parentUUID ?? logicalParentUUID
                    }

                    switch type {
                    case "assistant":
                        let isErr = try optionalBool(record["isApiErrorMessage"])
                        let msg = try requireObject(record["message"])
                        let msgID = try optionalString(msg["id"])
                        var localIgnored: Set<String> = []
                        let extracted = try extractClaudeBlocks(msg["content"], knownIgnored: claudeAssistantIgnoredBlocks, ignoredKinds: &localIgnored)
                        if !isErr {
                            pass.ignoredKinds.formUnion(localIgnored)
                            let clean = TextSanitizer.cleanAndNeutralizeSpeech(extracted.text).trimmingCharacters(in: .whitespacesAndNewlines)
                            let frag = AssistantFragment(uuid: nodeUUID, parentUUID: nextParent, text: clean.isEmpty ? nil : clean, startOffset: lineStart, ignoredKinds: [])
                            if let msgID, !msgID.isEmpty {
                                if activeGroup?.id != msgID { flushGroup(); activeGroup = (msgID, []) }
                                activeGroup?.fragments.append(frag)
                                if let buffered = pendingSiblings.removeValue(forKey: msgID) {
                                    let connected = connectedDescendants(of: nodeUUID, in: buffered)
                                    for c in connected { pass.ignoredKinds.formUnion(c.ignoredKinds) }
                                    activeGroup?.fragments.append(contentsOf: connected)
                                }
                            } else {
                                flushGroup()
                                if !clean.isEmpty { emit(.speech(.agent), clean) }
                            }
                        } else {
                            flushGroup()
                        }

                    case "user":
                        flushGroup()
                        try handleClaudeUser(record, ignoredKinds: &pass.ignoredKinds, omittedUncertain: &pass.omittedUncertain, emit: emit)

                    case "attachment":
                        flushGroup()
                        try handleClaudeAttachment(record, ignoredKinds: &pass.ignoredKinds, omittedUncertain: &pass.omittedUncertain, emit: emit)

                    default:
                        flushGroup()
                        if !claudeKnownIgnoredTypes.contains(type) { pass.ignoredKinds.insert(type) }
                    }

                    pass.expectedUUID = nextParent
                    if pass.expectedUUID == nil { flushGroup(); return .stop }
                    if activeGroup == nil && budget > 0 && speechBytes >= budget { hitBudget = true; return .stop }
                    return .continueScanning
                }
            }
        }

        flushGroup()
        pass.entries = Array(reversed.reversed())
        pass.speechBytes = speechBytes
        pass.matchedNodes = visited.count
        pass.stoppedEarly = hitBudget || summary.stoppedByByteBudget
        pass.hitReadLimit = summary.stoppedByByteBudget
        pass.hasOlderUnread = pass.stoppedEarly && pass.expectedUUID != nil
        return pass
    }

    private static func connectedDescendants(of rootUUID: String, in candidates: [AssistantFragment]) -> [AssistantFragment] {
        var ids: Set<String> = [rootUUID]
        var result: [AssistantFragment] = []
        var changed = true
        while changed {
            changed = false
            for f in candidates where !ids.contains(f.uuid) {
                if let p = f.parentUUID, ids.contains(p) { ids.insert(f.uuid); result.append(f); changed = true }
            }
        }
        return result
    }

    private static func handleClaudeAttachment(
        _ record: [String: Any],
        ignoredKinds: inout Set<String>,
        omittedUncertain: inout Int,
        emit: (ConversationEntry.Kind, String) -> Void
    ) throws(ConversationFailure) {
        guard let att = record["attachment"] as? [String: Any],
              try optionalString(att["type"]) == "queued_command",
              try optionalString(att["commandMode"]) == "prompt"
        else { return }
        guard try parseOriginKind(att["origin"]) == "human" else { omittedUncertain += 1; return }
        let extracted = try extractClaudeBlocks(att["prompt"], knownIgnored: claudeUserIgnoredBlocks, ignoredKinds: &ignoredKinds)
        let cleaned = formatSpeech(extracted.text, isPerson: true)
        if !cleaned.isEmpty { emit(.speech(.person), cleaned) }
        else if extracted.sawImage { emit(.speech(.person), "[A pessoa enviou uma imagem]") }
    }

    private static func handleClaudeUser(
        _ record: [String: Any],
        ignoredKinds: inout Set<String>,
        omittedUncertain: inout Int,
        emit: (ConversationEntry.Kind, String) -> Void
    ) throws(ConversationFailure) {
        let isMeta = try optionalBool(record["isMeta"])
        let isCompact = try optionalBool(record["isCompactSummary"])
        let msg = try requireObject(record["message"])
        guard let content = msg["content"] else { throw .unknownFormat }
        var dummyIgnored: Set<String> = []
        if isMeta || isCompact {
            _ = try extractClaudeBlocks(content, knownIgnored: claudeUserIgnoredBlocks, ignoredKinds: &dummyIgnored)
            return
        }

        let originKind = try parseOriginKind(record["origin"])
        let promptSource = try optionalString(record["promptSource"])

        if let feedback = try optionalString(record["userFeedback"]), !feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let cleaned = formatSpeech(feedback, isPerson: true)
            if !cleaned.isEmpty { emit(.speech(.person), cleaned) }
            return
        }
        if let answers = extractAskUserAnswers(from: record["toolUseResult"]) {
            emit(.speech(.person), answers); return
        }
        if try optionalBool(record["holdsPersonsWords"]),
           let perm = record["permissionDecision"] as? [String: Any],
           try optionalString(perm["decision"]) == "reject"
        {
            if let reason = try extractToolResultText(content) {
                let cleaned = formatSpeech(reason, isPerson: true)
                if !cleaned.isEmpty { emit(.speech(.person), cleaned) }
            }
            return
        }

        let extracted = try extractClaudeBlocks(content, knownIgnored: claudeUserIgnoredBlocks, ignoredKinds: &ignoredKinds)
        let sanitizedRaw = TextSanitizer.sanitizeMultiline(extracted.text)
        let trimmedRaw = sanitizedRaw.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedRaw.isEmpty {
            if extracted.sawImage {
                if originKind == "human" || (originKind == nil && (promptSource == "typed" || promptSource == "queued")) {
                    emit(.speech(.person), "[A pessoa enviou uma imagem]")
                } else if originKind == nil && promptSource == "sdk" {
                    emit(.speech(.program), "[Um programa enviou uma imagem]")
                }
            }
            return
        }

        if promptSource == "system" || originKind == "task-notification" { return }

        if originKind == nil && promptSource == nil {
            if trimmedRaw == "[Request interrupted by user]" || trimmedRaw == "[Request interrupted by user for tool use]" {
                emit(.interruption, "A pessoa interrompeu o agente"); return
            }
            if let lead = TextSanitizer.leadingTagName(of: trimmedRaw) {
                if TextSanitizer.claudeLocalOutputTags.contains(lead) { return }
                if lead == "command-name" || lead == "command-message" || lead == "command-args" {
                    if let cmd = extractSlashCommand(from: sanitizedRaw, includeNameOnly: false) { emit(.speech(.person), cmd) }
                    return
                }
            }
        }

        if originKind == "human" || (originKind == nil && (promptSource == "typed" || promptSource == "queued")) {
            if let lead = TextSanitizer.leadingTagName(of: trimmedRaw),
               (lead == "command-name" || lead == "command-message" || lead == "command-args"),
               trimmedRaw.range(of: "<command-name>", options: [.caseInsensitive]) != nil
            {
                if let cmd = extractSlashCommand(from: sanitizedRaw, includeNameOnly: originKind == "human") { emit(.speech(.person), cmd) }
                return
            }
            let cleaned = formatSpeech(extracted.text, isPerson: true)
            if !cleaned.isEmpty { emit(.speech(.person), cleaned) }
            return
        }

        if originKind == nil && promptSource == "sdk" {
            let cleaned = formatSpeech(extracted.text, isPerson: false)
            if !cleaned.isEmpty { emit(.speech(.program), cleaned) }
            return
        }

        omittedUncertain += 1
    }

    private static func formatSpeech(_ raw: String, isPerson: Bool) -> String {
        TextSanitizer.neutralizeSystemTags(
            TextSanitizer.unwrapPastedContent(TextSanitizer.sanitizeMultiline(raw), isPerson: isPerson)
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractSlashCommand(from sanitized: String, includeNameOnly: Bool) -> String? {
        let name = TextSanitizer.extractOuterTag("command-name", from: sanitized)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = TextSanitizer.extractOuterTag("command-args", from: sanitized)
            .map { TextSanitizer.neutralizeSystemTags(TextSanitizer.unwrapPastedContent($0, isPerson: true)).trimmingCharacters(in: .whitespacesAndNewlines) }
        if let args, !args.isEmpty {
            return (name.map { !$0.isEmpty } == true) ? "\(TextSanitizer.neutralizeSystemTags(name!)): \(args)" : args
        }
        return (includeNameOnly && name.map { !$0.isEmpty } == true) ? TextSanitizer.neutralizeSystemTags(name!) : nil
    }

    private static func extractAskUserAnswers(from raw: Any?) -> String? {
        guard let result = raw as? [String: Any],
              let questions = result["questions"] as? [Any], !questions.isEmpty,
              let answers = result["answers"] as? [String: Any], !answers.isEmpty
        else { return nil }

        let annotations = result["annotations"] as? [String: Any]
        var ordered: [String] = []
        for item in questions {
            if let q = (item as? [String: Any])?["question"] as? String, !q.isEmpty, !ordered.contains(q) { ordered.append(q) }
        }
        for k in answers.keys.sorted() where !ordered.contains(k) { ordered.append(k) }

        var blocks: [String] = []
        for q in ordered {
            guard let rawA = answers[q] else { continue }
            let aStr = (rawA as? String) ?? (rawA as? [String])?.joined(separator: ", ")
            guard let aStr else { continue }
            let cleanQ = TextSanitizer.cleanAndNeutralizeSpeech(q).trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanA = TextSanitizer.cleanAndNeutralizeSpeech(aStr).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanA.isEmpty else { continue }
            var block = "Pergunta: \(cleanQ)\nResposta: \(cleanA)"
            if let rawNotes = (annotations?[q] as? [String: Any])?["notes"] as? String {
                let notes = TextSanitizer.cleanAndNeutralizeSpeech(rawNotes).trimmingCharacters(in: .whitespacesAndNewlines)
                if !notes.isEmpty { block.append("\nObservação: \(notes)") }
            }
            blocks.append(block)
        }
        return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
    }

    private static func extractToolResultText(_ content: Any) throws(ConversationFailure) -> String? {
        guard let blocks = content as? [Any] else { return nil }
        var parts: [String] = []
        for raw in blocks {
            let block = try requireObject(raw)
            guard let t = block["type"] as? String, !t.isEmpty else { throw .unknownFormat }
            guard t == "tool_result" else { continue }
            if let s = block["content"] as? String, !s.isEmpty { parts.append(s) }
            else if let subs = block["content"] as? [Any] {
                for sub in subs {
                    if let obj = sub as? [String: Any], obj["type"] as? String == "text", let txt = obj["text"] as? String, !txt.isEmpty {
                        parts.append(txt)
                    }
                }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func extractClaudeBlocks(
        _ content: Any?,
        knownIgnored: Set<String>,
        ignoredKinds: inout Set<String>
    ) throws(ConversationFailure) -> (text: String, sawImage: Bool) {
        if let string = content as? String { return (string, false) }
        guard let blocks = content as? [Any] else { throw .unknownFormat }
        var parts: [String] = []
        var sawImage = false
        for raw in blocks {
            let block = try requireObject(raw)
            guard let t = block["type"] as? String, !t.isEmpty else { throw .unknownFormat }
            switch t {
            case "text":
                guard let txt = block["text"] as? String else { throw .unknownFormat }
                parts.append(txt)
            case "image":
                sawImage = true
            default:
                if !knownIgnored.contains(t) { ignoredKinds.insert(t) }
            }
        }
        return (parts.joined(separator: "\n\n"), sawImage)
    }

    // MARK: - Codex (`thread/turns/list` descending page fetcher)

    private static let codexKnownIgnoredItems: Set<String> = [
        "hookPrompt", "functionCallOutput", "plan", "reasoning", "commandExecution", "fileChange",
        "mcpToolCall", "dynamicToolCall", "collabAgentToolCall", "subAgentActivity", "webSearch",
        "imageView", "sleep", "imageGeneration", "enteredReviewMode", "exitedReviewMode", "contextCompaction",
    ]
    private static let codexKnownIgnoredInputs: Set<String> = ["image", "localImage", "audio", "localAudio", "skill", "mention"]

    static func codex(
        fetchPage: @Sendable (CodexTurnsRequest) throws -> Data,
        speechBudget: Int = HandoffLimits.standard.maxPackageBytes,
        limits: HandoffLimits = .standard
    ) throws(ConversationFailure) -> Conversation {
        let budget = max(0, speechBudget)
        var reversed: [ConversationEntry] = []
        var speechBytes = 0
        var ignoredKinds: Set<String> = []
        var seenCursors: Set<String> = []
        var cursor: String?
        var prevStartedAt: Int64?
        var pages = 0
        var hasOlderUnread = false

        while true {
            if pages >= limits.maxCodexPages { hasOlderUnread = true; break }
            let data: Data
            do { data = try fetchPage(CodexTurnsRequest(cursor: cursor)) }
            catch let f as ConversationFailure { throw f }
            catch { throw .fetchFailed }
            pages += 1
            guard data.count <= limits.maxLineBytes else { throw .tooLarge }

            let nextCursor: String? = try withScopedAutoreleasePool { () throws(ConversationFailure) -> String? in
                let root = try JSONLineParser.parsePayloadObject(data)
                guard let turns = root["data"] as? [Any] else { throw .unknownFormat }
                let pageNext: String?
                if let rawNext = root["nextCursor"], !(rawNext is NSNull) {
                    guard let s = rawNext as? String, !s.isEmpty else { throw .unknownFormat }
                    pageNext = s
                } else { pageNext = nil }

                for (idx, rawTurn) in turns.enumerated() {
                    let turn = try requireObject(rawTurn)
                    guard let id = turn["id"] as? String, !id.isEmpty,
                          let status = turn["status"] as? String, !status.isEmpty,
                          let items = turn["items"] as? [Any]
                    else { throw .unknownFormat }

                    if let view = try optionalString(turn["itemsView"]) {
                        if view == "notLoaded" || view == "summary" { throw .truncated }
                        if view != "full" { throw .unknownFormat }
                    }
                    if let started = try optionalInt64(turn["startedAt"]) {
                        if let prev = prevStartedAt, started > prev { throw .unknownFormat }
                        prevStartedAt = started
                    }

                    var turnEntries: [ConversationEntry] = []
                    for rawItem in items {
                        let item = try requireObject(rawItem)
                        guard let itemType = item["type"] as? String, !itemType.isEmpty,
                              let itemID = item["id"] as? String, !itemID.isEmpty
                        else { throw .unknownFormat }

                        switch itemType {
                        case "userMessage":
                            guard let content = item["content"] as? [Any] else { throw .unknownFormat }
                            var parts: [String] = []; var sawImage = false
                            for rawInput in content {
                                let inp = try requireObject(rawInput)
                                guard let t = inp["type"] as? String, !t.isEmpty else { throw .unknownFormat }
                                switch t {
                                case "text":
                                    guard let txt = inp["text"] as? String else { throw .unknownFormat }
                                    let sanitized = TextSanitizer.sanitizeMultiline(txt)
                                    if TextSanitizer.isWholeSystemBlock(sanitized, tags: TextSanitizer.codexWholeBlockTags) { continue }
                                    let out = TextSanitizer.neutralizeSystemTags(sanitized).trimmingCharacters(in: .whitespacesAndNewlines)
                                    if !out.isEmpty { parts.append(out) }
                                case "image", "localImage": sawImage = true
                                default: if !codexKnownIgnoredInputs.contains(t) { ignoredKinds.insert(t) }
                                }
                            }
                            let body = parts.isEmpty ? (sawImage ? "[A pessoa enviou uma imagem]" : "") : parts.joined(separator: "\n\n")
                            if !body.isEmpty {
                                let c = TextSanitizer.clipSingleSpeech(body, maxBytes: limits.maxSingleSpeechBytes)
                                turnEntries.append(ConversationEntry(kind: .speech(.person), text: c.text, wasMiddleCut: c.wasCut))
                            }

                        case "agentMessage":
                            guard let txt = item["text"] as? String else { throw .unknownFormat }
                            let clean = TextSanitizer.cleanAndNeutralizeSpeech(txt).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !clean.isEmpty {
                                let c = TextSanitizer.clipSingleSpeech(clean, maxBytes: limits.maxSingleSpeechBytes)
                                turnEntries.append(ConversationEntry(kind: .speech(.agent), text: c.text, wasMiddleCut: c.wasCut))
                            }

                        default:
                            if !codexKnownIgnoredItems.contains(itemType) { ignoredKinds.insert(itemType) }
                        }
                    }

                    for e in turnEntries.reversed() { reversed.append(e); speechBytes += e.text.utf8.count }
                    if budget > 0 && speechBytes >= budget {
                        if idx < turns.count - 1 || pageNext != nil { hasOlderUnread = true }
                        return nil
                    }
                }
                return pageNext
            }

            if hasOlderUnread { break }
            guard let nextCursor else { break }
            guard seenCursors.insert(nextCursor).inserted else { throw .unknownFormat }
            cursor = nextCursor
        }

        return Conversation(entries: Array(reversed.reversed()), ignoredKinds: ignoredKinds, hasOlderUnread: hasOlderUnread)
    }

    // MARK: - Antigravity (`transcript.jsonl`)

    private static let antigravityToolTypes: Set<String> = [
        "GENERIC", "COMMAND_STATUS", "RUN_COMMAND", "VIEW_FILE",
        "WRITE_TO_FILE", "REPLACE_FILE_CONTENT", "TOOL_CALL", "TOOL_RESULT",
    ]
    private static let antigravityKnownIgnoredTypes: Set<String> = antigravityToolTypes.union([
        "SYSTEM_MESSAGE", "CHECKPOINT", "ERROR_MESSAGE", "EPHEMERAL_MESSAGE",
    ])

    static func antigravity(
        _ file: URL,
        speechBudget: Int = HandoffLimits.standard.maxPackageBytes,
        limits: HandoffLimits = .standard,
        expectedUID: uid_t = geteuid()
    ) throws(ConversationFailure) -> Conversation {
        let opened = try OpenedRegularFile(file, expectedUID: expectedUID)
        if opened.fileSize == 0 { return Conversation(entries: []) }
        let budget = max(0, speechBudget)

        var reversed: [ConversationEntry] = []
        var speechBytes = 0
        var ignoredKinds: Set<String> = []
        var omittedUncertain = 0
        var incompleteStatus = 0
        var skippedOversized = 0
        var lowestStep: Int?
        var lowestWasUserInput = false
        var lastAccepted: (index: Int, type: String)?
        var hitBudget = false

        let summary = try opened.scanBackward(from: opened.fileSize, maxBytesToScan: limits.maxBytesReadPerSource, maxLineBytes: limits.maxLineBytes) { item throws(ConversationFailure) -> ScanControl in
            switch item {
            case .oversized:
                skippedOversized += 1
                return .continueScanning

            case .line(let data, _, _, let isFinalNoNL):
                return try withScopedAutoreleasePool { () throws(ConversationFailure) -> ScanControl in
                    guard let record = try JSONLineParser.parseObject(data, allowTruncated: isFinalNoNL) else { return .continueScanning }
                    guard let type = record["type"] as? String, !type.isEmpty else { throw .unknownFormat }
                    guard let stepIndex = try optionalInt(record["step_index"]), stepIndex >= 0 else { throw .unknownFormat }
                    let status = try optionalString(record["status"])

                    if let lowest = lowestStep, stepIndex >= lowest {
                        if lowestWasUserInput { return .continueScanning }
                        let isUpdate = stepIndex == lowest && lastAccepted?.index == stepIndex && lastAccepted?.type == type
                            && (status == "ACTIVE" || status == "RUNNING")
                            && (type == "PLANNER_RESPONSE" || antigravityToolTypes.contains(type))
                        if isUpdate { return .continueScanning }
                        throw .unknownFormat
                    }

                    lowestStep = stepIndex
                    lowestWasUserInput = (type == "USER_INPUT")
                    lastAccepted = (stepIndex, type)

                    let truncated = try parseTruncatedFields(record["truncated_fields"])
                    let source = try optionalString(record["source"])

                    switch type {
                    case "USER_INPUT":
                        if truncated.contains("content") { throw .truncated }
                        guard let content = record["content"] as? String else { throw .unknownFormat }
                        if let status, status != "DONE" { incompleteStatus += 1; return .continueScanning }
                        guard source == "USER_EXPLICIT" else { omittedUncertain += 1; return .continueScanning }
                        let sanitized = TextSanitizer.sanitizeMultiline(content)
                        guard let inner = TextSanitizer.extractOuterTag("user_request", from: sanitized) else {
                            omittedUncertain += 1; return .continueScanning
                        }
                        let text = TextSanitizer.neutralizeSystemTags(inner).trimmingCharacters(in: .whitespacesAndNewlines)
                        let hasMedia = (record["media"] as? [Any])?.isEmpty == false
                        let finalText = text.isEmpty ? (hasMedia ? "[A pessoa enviou uma imagem]" : "") : text
                        if !finalText.isEmpty {
                            let c = TextSanitizer.clipSingleSpeech(finalText, maxBytes: limits.maxSingleSpeechBytes)
                            reversed.append(ConversationEntry(kind: .speech(.person), text: c.text, wasMiddleCut: c.wasCut))
                            speechBytes += c.text.utf8.count
                        }

                    case "PLANNER_RESPONSE":
                        guard let raw = record["content"], !(raw is NSNull) else { return .continueScanning }
                        guard let content = raw as? String else { throw .unknownFormat }
                        if truncated.contains("content") { throw .truncated }
                        if let status, status != "DONE" { incompleteStatus += 1; return .continueScanning }
                        guard source == "MODEL" else { omittedUncertain += 1; return .continueScanning }
                        let clean = TextSanitizer.cleanAndNeutralizeSpeech(content).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            let c = TextSanitizer.clipSingleSpeech(clean, maxBytes: limits.maxSingleSpeechBytes)
                            reversed.append(ConversationEntry(kind: .speech(.agent), text: c.text, wasMiddleCut: c.wasCut))
                            speechBytes += c.text.utf8.count
                        }

                    default:
                        if !antigravityKnownIgnoredTypes.contains(type) { ignoredKinds.insert(type) }
                    }

                    if budget > 0 && speechBytes >= budget { hitBudget = true; return .stop }
                    return .continueScanning
                }
            }
        }

        return Conversation(
            entries: Array(reversed.reversed()),
            ignoredKinds: ignoredKinds,
            omittedUncertainCount: omittedUncertain,
            incompleteStatusCount: incompleteStatus,
            skippedOversizedLines: skippedOversized,
            hasOlderUnread: (hitBudget || summary.stoppedByByteBudget) && !summary.reachedStartOfFile,
            hitReadByteLimit: summary.stoppedByByteBudget
        )
    }

    // MARK: - Strict JSON Field Helpers

    private static func requireObject(_ value: Any?) throws(ConversationFailure) -> [String: Any] {
        guard let obj = value as? [String: Any] else { throw .unknownFormat }
        return obj
    }

    private static func optionalString(_ value: Any?) throws(ConversationFailure) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let s = value as? String else { throw .unknownFormat }
        return s
    }

    private static func isJSONBoolean(_ number: NSNumber) -> Bool {
        #if canImport(Darwin)
        CFGetTypeID(number) == CFBooleanGetTypeID()
        #else
        type(of: number) == type(of: NSNumber(value: true))
        #endif
    }

    private static func optionalBool(_ value: Any?) throws(ConversationFailure) -> Bool {
        guard let value, !(value is NSNull) else { return false }
        if let n = value as? NSNumber { guard isJSONBoolean(n) else { throw .unknownFormat }; return n.boolValue }
        if type(of: value) == Bool.self, let b = value as? Bool { return b }
        throw .unknownFormat
    }

    private static func optionalInt(_ value: Any?) throws(ConversationFailure) -> Int? {
        guard let i64 = try optionalInt64(value) else { return nil }
        guard let i = Int(exactly: i64) else { throw .unknownFormat }
        return i
    }

    private static func optionalInt64(_ value: Any?) throws(ConversationFailure) -> Int64? {
        guard let value, !(value is NSNull) else { return nil }
        if let n = value as? NSNumber {
            guard !isJSONBoolean(n) else { throw .unknownFormat }
            let d = n.doubleValue
            guard d.isFinite, d == floor(d) else { throw .unknownFormat }
            return n.int64Value
        }
        if type(of: value) == Int64.self, let v = value as? Int64 { return v }
        if type(of: value) == Int.self, let v = value as? Int { return Int64(v) }
        throw .unknownFormat
    }

    private static func parseOriginKind(_ value: Any?) throws(ConversationFailure) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        guard let obj = value as? [String: Any] else { throw .unknownFormat }
        return try optionalString(obj["kind"])
    }

    private static func parseTruncatedFields(_ value: Any?) throws(ConversationFailure) -> Set<String> {
        guard let value, !(value is NSNull) else { return [] }
        guard let arr = value as? [Any] else { throw .unknownFormat }
        var set: Set<String> = []
        for el in arr { guard let s = el as? String else { throw .unknownFormat }; set.insert(s) }
        return set
    }
}
