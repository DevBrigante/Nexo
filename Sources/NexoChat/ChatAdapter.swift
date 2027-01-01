import Foundation

/// One adapter per CLI connection and chat. The caller owns framing, transport and serialization of calls.
public struct ChatAdapter: Sendable {
    public static let maximumLineBytes = 8 << 20

    static let maximumTurnBytes = 8 << 20
    static let maximumConnectionIDs = 4096

    enum Phase: Sendable {
        case fresh, opening, ready, closed
    }

    enum Request: Sendable {
        case initialize, configuration, openSession, send, interrupt(UUID), probe(HistoryProbe), acpSelection(ACPSelectionStep), compact
    }

    struct HistoryProbe: Sendable {
        let messageID: UUID
        var cursors: Set<String> = []
    }

    struct Opening: Sendable {
        let cwd: String
        let expectedID: String?
        let resume: Bool
    }

    public let chatID: UUID
    public let provider: ChatProvider
    public private(set) var nativeSessionID: String?
    public internal(set) var confirmedSelection: ChatSelection?

    let configurationRequired: Bool
    let controlEvidence: ChatControlEvidence?
    var requestedSelection: ChatSelection?
    var workingDirectory: String?
    var acpConfiguration = ACPConfiguration()
    var claudeSelectionRequest: (id: String, step: ClaudeSelectionStep)?
    var phase = Phase.fresh
    var opening: Opening?
    var active: ActiveTurn?
    var pending: (id: Int64, request: Request)?
    var nextRequestID: Int64 = 0
    var acpCanLoad = false
    var children = SubagentObserver()
    var claudeUnattributed: [(call: String, line: Data)] = []
    var claudeUnattributedBytes = 0
    var claudeDroppedCalls: Set<String> = []
    var earlyClaudeEnds: [ClaudeTaskRun: ClaudeTaskEnd] = [:]
    var lastClaudeTurnID: UUID?
    let observeACPSubagents: Bool
    var usedTurns: Set<UUID> = []
    var usedUserMessages: Set<UUID> = []
    var nativeTurns: Set<String> = []
    var claudeMessages: Set<String> = []
    var claudeSnapshots: Set<String> = []
    var claudeResults: Set<String> = []
    var serverRequests: Set<WireID> = []
    var ambiguousServerRequests: Set<WireID> = []
    var retiredServerRequests: Set<WireID> = []
    var compaction: ActiveCompaction?
    var hasCompacted = false
    var seenCompactions: Set<String> = []
    var lastUsage: ChatContextUsage?
    var contextReadings = 0
    var claudeContextRequest: String?
    var acpCanCompact = false
    /// `nil` only without a service: it always says which ones there are, also when there is none.
    let servers: ChatSessionServers?
    /// Why the session did not open: the configuration of the CLI already has these.
    package internal(set) var serverNamesTaken: Set<String> = []
    var acpTakesImages = false

    /// Unconfigured stream translator. Service sessions use the installation-bound initializer.
    public init(chatID: UUID, provider: ChatProvider, observeACPSubagents: Bool = false) {
        self.chatID = chatID
        self.provider = provider
        self.observeACPSubagents = observeACPSubagents
        configurationRequired = false
        controlEvidence = nil
        servers = nil
    }

    package init(
        chatID: UUID, provider: ChatProvider, version: String, accountID: String,
        evidence: ChatControlEvidence? = nil, observeACPSubagents: Bool = false, servers: ChatSessionServers? = nil
    ) {
        self.chatID = chatID
        self.provider = provider
        self.observeACPSubagents = observeACPSubagents
        self.servers = servers
        configurationRequired = true
        if let evidence, Wire.isID(version), Wire.isID(accountID), evidence.provider == provider,
           evidence.version == version, evidence.accountID == accountID {
            controlEvidence = evidence
        } else {
            controlEvidence = nil
        }
    }

    public var capabilities: ChatCapabilities {
        let evidence = phase == .closed ? nil : controlEvidence
        let modes = evidence?.permissionModes ?? []
        return ChatCapabilities(
            resume: provider != .antigravity || acpCanLoad,
            interrupt: evidence?.interrupt == true,
            reconcile: provider == .codex,
            multipleTurnsPerConnection: provider == .codex,
            subagentCapability: ChatSubagentCapability(
                evidence: provider == .claudeCode ? .measured : .unverified,
                transcript: provider == .claudeCode ? .messageSnapshots : .streaming
            ),
            interactivePermissions: evidence?.permissionReplies == true,
            allowOnce: evidence?.permissionReplies == true ? evidence?.allowOnce ?? [] : [],
            permissionModes: provider == .antigravity ? supportedACPModes.intersection(acpConfiguration.permissionModes) : modes,
            modelSelection: evidence?.modelSelection == true && (provider != .antigravity || acpConfiguration.model != nil),
            effortSelection: evidence?.effortSelection == true && (provider != .antigravity || acpConfiguration.effort != nil),
            contextUsage: evidence?.contextUsage == true,
            compaction: evidence?.compaction == true && (provider != .antigravity || acpCanCompact),
            // Only Claude Code has a way that is of one process.
            autoCompactControl: evidence?.autoCompactControl == true && provider == .claudeCode,
            // What only the open session of Antigravity tells is not known before.
            imageAttachments: evidence?.images == true && (provider != .antigravity || phase == .fresh || acpTakesImages),
            usage: evidence?.usage == true,
            skills: evidence?.skills == true,
            serverTransports: evidence?.serverTransports ?? [],
            artifacts: evidence?.artifacts == true
        )
    }

    package var canOpenControlledSession: Bool {
        guard phase != .closed, capabilities.interactivePermissions else { return false }
        // It has no known way to keep the servers of the project out. Without a proof that they stay there, nothing opens.
        guard provider != .antigravity || servers == nil || controlEvidence?.isolatesServers == true else { return false }
        let modes = provider == .antigravity ? supportedACPModes : capabilities.permissionModes
        return modes.contains(.ask)
    }

    /// Children the main turn is explicitly waiting on, in provider calls still open.
    public var awaitedSubagentIDs: Set<UUID> {
        guard let active else { return [] }
        switch provider {
        case .claudeCode:
            return Set(children.byID.values.compactMap { child in
                guard child.model.parentID == nil, child.model.isBackground == false, !child.model.state.isTerminal,
                      let call = child.claudeCall, active.activities[call]?.state == .running else { return nil }
                return child.model.id
            })
        case .codex:
            return Set(active.codexChildWaits.values.joined().compactMap {
                guard let child = children.byID[$0], !child.model.state.isTerminal else { return nil }
                return child.model.id
            })
        case .antigravity:
            return []
        }
    }

    public mutating func apply(_ action: ChatAction) throws -> ChatExchange {
        var draft = self
        let exchange = try draft.encode(action)
        self = draft
        return exchange
    }

    /// Receives one line, with or without its closing LF. An oversized line is discarded whole.
    /// Keep reading at the next delimiter. A missing terminal event still needs the service's timeout or EOF handling.
    public mutating func receive(_ line: Data) throws -> ChatExchange {
        guard phase != .closed else { return ChatExchange() }
        guard line.count <= Self.maximumLineBytes else { return discardOversizedLine() }
        var draft = self
        var exchange = ChatExchange()
        do {
            let frame = try Wire.decode(line)
            if provider == .claudeCode {
                if try !draft.observeClaudeChild(frame, line: line, into: &exchange) {
                    try draft.receiveClaude(frame, into: &exchange)
                }
            } else {
                try draft.receiveRPC(frame, line: line, into: &exchange)
            }
        } catch {
            // On an idle history connection a corrupt record may be the only reply to the lookup.
            guard case .probe = pending?.request else { throw error }
            var abandoned = ChatExchange()
            abandonHistoryProbe(into: &abandoned)
            return abandoned
        }
        if draft.phase != .closed, draft.capabilities != capabilities || (configurationRequired && phase == .opening && draft.phase == .ready) {
            exchange.events.append(.capabilitiesChanged(draft.capabilities))
        }
        self = draft
        return exchange
    }

    /// Call after the framer discards an oversized line through its delimiter, without buffering the line.
    /// A history probe whose response may have been discarded ends without evidence.
    public mutating func discardOversizedLine() -> ChatExchange {
        guard phase != .closed else { return ChatExchange() }
        var exchange = ChatExchange(events: [.oversizedLineDiscarded])
        abandonHistoryProbe(into: &exchange)
        return exchange
    }

    private mutating func abandonHistoryProbe(into exchange: inout ChatExchange) {
        if case .probe(let probe) = pending?.request {
            pending = nil
            exchange.events.append(.historyMatch(userMessageID: probe.messageID, state: nil))
        }
    }

    /// Closes this adapter. Reconnecting requires a fresh adapter for the new transport.
    /// The service decides whether to recover a turn reported as unknown.
    public mutating func disconnect(reason: ChatTurn.FailureReason = .processExited) throws(ChatError) -> ChatExchange {
        var exchange = ChatExchange()
        if phase == .opening { exchange.events.append(.sessionRejected) }
        if let requestedSelection { exchange.events.append(.selectionRejected(requestedSelection)) }
        if var turn = active {
            try turn.finish(.unknown, reason: reason, into: &exchange)
        }
        abandonCompaction(into: &exchange)
        flushClaudeUnattributed(into: &exchange)
        children.disconnected(into: &exchange)
        active = nil
        pending = nil
        claudeSelectionRequest = nil
        claudeContextRequest = nil
        opening = nil
        confirmedSelection = nil
        requestedSelection = nil
        serverRequests = []
        ambiguousServerRequests = []
        retiredServerRequests = []
        phase = .closed
        return exchange
    }

    private mutating func encode(_ action: ChatAction) throws -> ChatExchange {
        var exchange = ChatExchange()
        switch action {
        case .open(let cwd, let sessionID, let resume):
            try open(cwd: cwd, sessionID: sessionID, resume: resume, into: &exchange)
        case .send(let turn, let text, let attachments):
            try send(turn: turn, text: text, attachments: attachments, into: &exchange)
        case .interrupt(let turnID):
            try interrupt(turnID, into: &exchange)
        case .denyPermission(let id):
            guard !configurationRequired, let permission = active?.permissions[id], !permission.sent else { throw ChatError.invalidAction }
            try refuse(permission.id, using: permission.refusal, into: &exchange)
            permissionResponseSent(id, option: .rejectOnce, into: &exchange)
        case .replyToPermission(let turnID, let id, let optionID):
            try replyToPermission(turnID: turnID, id: id, optionID: optionID, into: &exchange)
        case .applySelection(let selection, let fullAccessConfirmed):
            try applySelection(selection, fullAccessConfirmed: fullAccessConfirmed, into: &exchange)
        case .compact(let id):
            try compact(id, into: &exchange)
        case .probeTurn(let messageID):
            guard capabilities.reconcile else { throw ChatError.unsupported }
            guard phase == .ready, active == nil, compaction == nil, pending == nil else { throw ChatError.invalidAction }
            try requestHistory(HistoryProbe(messageID: messageID), cursor: nil, into: &exchange)
        }
        return exchange
    }

    private mutating func interrupt(_ turnID: UUID, into exchange: inout ChatExchange) throws {
        guard capabilities.interrupt else { throw ChatError.unsupported }
        if active == nil, usedTurns.contains(turnID) { return }
        guard let active, active.turn.id == turnID else { throw ChatError.invalidAction }
        guard !active.interruptionRequested else { return }
        self.active?.interruptionRequested = true
        switch provider {
        case .codex:
            // A click before turn/start replies is bound only once the native ID is known.
            try sendCodexInterrupt(into: &exchange)
        case .claudeCode:
            try sendClaudeInterrupt(into: &exchange)
        case .antigravity:
            guard let session = nativeSessionID else { throw ChatError.invalidAction }
            try write(["method": "session/cancel", "params": ["sessionId": session]], into: &exchange)
            for id in active.permissionOrder {
                guard let permission = active.permissions[id], !permission.sent else { continue }
                try refuse(permission.id, using: .acp(nil), into: &exchange)
            }
        }
    }

    private mutating func applySelection(
        _ selection: ChatSelection, fullAccessConfirmed: Bool, into exchange: inout ChatExchange
    ) throws {
        guard selection.isValid, phase == .fresh || phase == .ready, active == nil, compaction == nil, pending == nil,
              selection.permissionMode != .fullAccess || fullAccessConfirmed else { throw ChatError.invalidAction }
        let replacing = confirmedSelection != nil || requestedSelection != nil
        confirmedSelection = nil
        requestedSelection = nil
        guard capabilities.permissionModes.contains(selection.permissionMode),
              selection.modelID == nil || capabilities.modelSelection,
              selection.effort == nil || capabilities.effortSelection else {
            if replacing || (phase == .ready && configurationRequired) {
                exchange.events.append(.selectionRejected(selection))
                return
            }
            throw ChatError.unsupported
        }
        if provider == .antigravity {
            guard phase == .ready else { throw ChatError.invalidAction }
            requestedSelection = selection
            try advanceACPSelection(into: &exchange)
        } else {
            // Apply launch and thread overrides before any user message on a fresh connection.
            if phase == .ready {
                exchange.events.append(.selectionRejected(selection))
                return
            }
            requestedSelection = selection
        }
    }

    mutating func finishSelection(_ effective: ChatSelection?, into exchange: inout ChatExchange) {
        guard let requestedSelection else { return }
        confirmedSelection = effective
        self.requestedSelection = nil
        exchange.events.append(effective.map(ChatEvent.selectionConfirmed) ?? .selectionRejected(requestedSelection))
    }

    private mutating func open(cwd: String, sessionID: String?, resume: Bool, into exchange: inout ChatExchange) throws {
        guard phase == .fresh, cwd.hasPrefix("/"), cwd.utf8.count <= 4096, !cwd.utf8.contains(0) else {
            throw ChatError.invalidAction
        }
        if configurationRequired {
            guard canOpenControlledSession else { throw ChatError.unsupported }
            guard provider == .antigravity || requestedSelection != nil else { throw ChatError.invalidAction }
        }
        if provider == .claudeCode {
            guard let sessionID, UUID(uuidString: sessionID) != nil else { throw ChatError.invalidAction }
        } else {
            guard resume == (sessionID != nil), sessionID.map(Wire.isID) ?? true else { throw ChatError.invalidAction }
        }
        opening = Opening(cwd: cwd, expectedID: sessionID, resume: resume)
        workingDirectory = cwd
        phase = .opening
        let client = ["name": "nexo", "title": "Nexo", "version": "1"]
        switch provider {
        case .claudeCode:
            if configurationRequired { try initializeClaude(into: &exchange) }
            break
        case .codex:
            try request(.initialize, "initialize", ["clientInfo": client, "capabilities": ["experimentalApi": false]], into: &exchange)
        case .antigravity:
            var capabilities = acpCompactionCapability
            if observeACPSubagents { capabilities["subagents"] = WireObject() }
            try request(.initialize, "initialize", ["protocolVersion": 1, "clientInfo": client, "clientCapabilities": capabilities], into: &exchange)
        }
    }

    private mutating func send(
        turn: ChatTurn, text: String, attachments: [ChatAttachmentContent], into exchange: inout ChatExchange
    ) throws {
        let waitingForClaudeInit = phase == .opening && provider == .claudeCode
        guard phase == .ready || waitingForClaudeInit, pending == nil, active == nil, compaction == nil,
              let session = nativeSessionID ?? (waitingForClaudeInit ? opening?.expectedID : nil),
              turn.chatID == chatID, turn.state == .submitted, !usedTurns.contains(turn.id),
              !usedUserMessages.contains(turn.userMessageID), !text.utf8.contains(0), !text.isEmpty || !attachments.isEmpty else {
            throw ChatError.invalidAction
        }
        guard !configurationRequired || confirmedSelection != nil else { throw ChatError.invalidAction }
        // Claude results and ACP updates have no per-turn ID on their respective streams.
        guard capabilities.multipleTurnsPerConnection || (usedTurns.isEmpty && !hasCompacted) else { throw ChatError.unsupported }
        guard text.utf8.count <= Wire.textLimit, usedTurns.count < Self.maximumConnectionIDs else { throw ChatError.limitExceeded }
        let messageID = turn.userMessageID.uuidString.lowercased()
        guard attachments.isEmpty || capabilities.imageAttachments,
              attachments.allSatisfy({ ChatAttachmentContent.imageTypes.contains($0.mediaType) }) else { throw ChatError.unsupported }
        guard attachments.count <= ChatLimits.attachmentsPerMessage,
              attachments.reduce(0, { $0 + $1.data.count }) <= ChatAttachmentContent.maximumBytes else { throw ChatError.limitExceeded }
        var content: [WireObject] = []
        if !text.isEmpty { content.append(["type": "text", "text": text]) }
        switch provider {
        case .claudeCode:
            try write([
                "type": "user", "uuid": messageID, "session_id": session, "parent_tool_use_id": NSNull(),
                "message": ["role": "user", "content": content + attachments.map { image in
                    ["type": "image", "source": ["type": "base64", "media_type": image.mediaType, "data": image.data.base64EncodedString()]]
                } as [WireObject]] as WireObject,
            ], into: &exchange)
        case .codex:
            var params: WireObject = [
                "threadId": session, "clientUserMessageId": messageID,
                "input": content.map { text in
                    var input = text
                    input["text_elements"] = [String]()
                    return input
                } + attachments.map { ["type": "localImage", "path": $0.file.path] },
            ]
            if let confirmedSelection, let workingDirectory {
                for (key, value) in codexTurnSettings(confirmedSelection, cwd: workingDirectory) { params[key] = value }
            }
            try request(.send, "turn/start", params, into: &exchange)
        case .antigravity:
            let images: [WireObject] = attachments.map { ["type": "image", "mimeType": $0.mediaType, "data": $0.data.base64EncodedString()] }
            try request(.send, "session/prompt", ["sessionId": session, "prompt": content + images], into: &exchange)
        }
        if provider == .claudeCode { lastClaudeTurnID = turn.id }
        children.pruneClosedChildren()
        usedTurns.insert(turn.id)
        usedUserMessages.insert(turn.userMessageID)
        active = ActiveTurn(turn: turn)
        exchange.events.append(.turnChanged(turn))
    }

    mutating func sessionOpened(_ id: String, into exchange: inout ChatExchange) throws {
        guard phase == .opening else { throw ChatError.malformedLine }
        if let expected = opening?.expectedID {
            let matches = provider == .claudeCode ? UUID(uuidString: expected) == UUID(uuidString: id) : expected == id
            guard matches else { throw ChatError.malformedLine }
        }
        nativeSessionID = id
        opening = nil
        phase = .ready
        exchange.events.append(.sessionOpened(nativeID: id))
    }

    mutating func flushClaudeUnattributed(into exchange: inout ChatExchange) {
        if !claudeUnattributed.isEmpty, let turn = active?.turn {
            exchange.events.append(.unattributedSubagentActivity(turnID: turn.id))
        }
        claudeUnattributed.removeAll()
        claudeUnattributedBytes = 0
        claudeDroppedCalls.removeAll()
        earlyClaudeEnds.removeAll()
    }

    mutating func complete(
        _ state: ChatTurn.State, reason: ChatTurn.FailureReason? = nil, into exchange: inout ChatExchange
    ) throws(ChatError) {
        try active?.finish(state, reason: reason, into: &exchange)
        // One that the CLI did by itself does not outlive the turn.
        abandonCompaction(into: &exchange)
        flushClaudeUnattributed(into: &exchange)
        children.endObservationAtParentBoundary(into: &exchange)
        let permissions = active.map { turn in turn.permissionOrder.compactMap { turn.permissions[$0] } } ?? []
        for permission in permissions {
            if (permission.model.subagentID != nil || permission.sourceThread != nil) && !permission.sent
                && !retiredServerRequests.contains(permission.id) {
                do { try refuse(permission.id, using: permission.refusal, into: &exchange) }
                catch { throw .invalidAction }
            }
            retireServerRequest(permission.id)
        }
        active = nil
        if case .interrupt = pending?.request { pending = nil }
    }

    mutating func request(_ kind: Request, _ method: String, _ params: WireObject, into exchange: inout ChatExchange) throws {
        nextRequestID += 1
        try write(["id": nextRequestID, "method": method, "params": params], into: &exchange)
        pending = (nextRequestID, kind)
    }

    func write(_ fields: WireObject, into exchange: inout ChatExchange) throws {
        var object = fields
        if provider == .antigravity { object["jsonrpc"] = "2.0" }
        exchange.writes.append(try Wire.encode(object))
    }
}
