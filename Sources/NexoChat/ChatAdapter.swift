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
        case initialize, openSession, send, interrupt(UUID), probe(HistoryProbe)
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
    var recentServerReplies: Set<WireID> = []
    var serverReplyOrder: [WireID] = []
    var serverReplyCursor = 0

    public init(chatID: UUID, provider: ChatProvider, observeACPSubagents: Bool = false) {
        self.chatID = chatID
        self.provider = provider
        self.observeACPSubagents = observeACPSubagents
    }

    public var capabilities: ChatCapabilities {
        ChatCapabilities(
            resume: provider != .antigravity || acpCanLoad,
            interrupt: provider == .codex,
            reconcile: provider == .codex,
            multipleTurnsPerConnection: provider == .codex,
            subagentCapability: ChatSubagentCapability(
                evidence: provider == .claudeCode ? .measured : .unverified,
                transcript: provider == .claudeCode ? .messageSnapshots : .streaming
            )
        )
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
        if var turn = active {
            try turn.finish(.unknown, reason: reason, into: &exchange)
        }
        flushClaudeUnattributed(into: &exchange)
        children.disconnected(into: &exchange)
        active = nil
        pending = nil
        opening = nil
        serverRequests = []
        recentServerReplies = []
        serverReplyOrder = []
        phase = .closed
        return exchange
    }

    private mutating func encode(_ action: ChatAction) throws -> ChatExchange {
        var exchange = ChatExchange()
        switch action {
        case .open(let cwd, let sessionID, let resume):
            try open(cwd: cwd, sessionID: sessionID, resume: resume, into: &exchange)
        case .send(let turn, let text):
            try send(turn: turn, text: text, into: &exchange)
        case .interrupt(let turnID):
            guard capabilities.interrupt else { throw ChatError.unsupported }
            guard let active, active.turn.id == turnID, let turn = active.nativeID, let session = nativeSessionID,
                  pending == nil else { throw ChatError.invalidAction }
            try request(.interrupt(turnID), "turn/interrupt", ["threadId": session, "turnId": turn], into: &exchange)
        case .denyPermission(let id):
            guard let permission = active?.permissions[id], !permission.sent else { throw ChatError.invalidAction }
            try refuse(permission.id, using: permission.refusal, into: &exchange)
            active?.permissions[id]?.sent = true
            exchange.events.append(.permissionResponseSent(id: id))
        case .probeTurn(let messageID):
            guard capabilities.reconcile else { throw ChatError.unsupported }
            guard phase == .ready, active == nil, pending == nil else { throw ChatError.invalidAction }
            try requestHistory(HistoryProbe(messageID: messageID), cursor: nil, into: &exchange)
        }
        return exchange
    }

    private mutating func open(cwd: String, sessionID: String?, resume: Bool, into exchange: inout ChatExchange) throws {
        guard phase == .fresh, cwd.hasPrefix("/"), cwd.utf8.count <= 4096, !cwd.utf8.contains(0) else {
            throw ChatError.invalidAction
        }
        if provider == .claudeCode {
            guard let sessionID, UUID(uuidString: sessionID) != nil else { throw ChatError.invalidAction }
        } else {
            guard resume == (sessionID != nil), sessionID.map(Wire.isID) ?? true else { throw ChatError.invalidAction }
        }
        opening = Opening(cwd: cwd, expectedID: sessionID, resume: resume)
        phase = .opening
        let client = ["name": "nexo", "title": "Nexo", "version": "1"]
        switch provider {
        case .claudeCode:
            // system/init confirms the launch's session ID after the first message.
            break
        case .codex:
            try request(.initialize, "initialize", ["clientInfo": client, "capabilities": ["experimentalApi": false]], into: &exchange)
        case .antigravity:
            let capabilities: WireObject = observeACPSubagents ? ["subagents": WireObject()] : [:]
            try request(.initialize, "initialize", ["protocolVersion": 1, "clientInfo": client, "clientCapabilities": capabilities], into: &exchange)
        }
    }

    private mutating func send(turn: ChatTurn, text: String, into exchange: inout ChatExchange) throws {
        let waitingForClaudeInit = phase == .opening && provider == .claudeCode
        guard phase == .ready || waitingForClaudeInit, pending == nil, active == nil,
              let session = nativeSessionID ?? (waitingForClaudeInit ? opening?.expectedID : nil),
              turn.chatID == chatID, turn.state == .submitted, !usedTurns.contains(turn.id),
              !usedUserMessages.contains(turn.userMessageID), !text.isEmpty, !text.utf8.contains(0) else {
            throw ChatError.invalidAction
        }
        // Claude results and ACP updates have no per-turn ID on their respective streams.
        guard capabilities.multipleTurnsPerConnection || usedTurns.isEmpty else { throw ChatError.unsupported }
        guard text.utf8.count <= Wire.textLimit, usedTurns.count < Self.maximumConnectionIDs else { throw ChatError.limitExceeded }
        let messageID = turn.userMessageID.uuidString.lowercased()
        let content = ["type": "text", "text": text]
        switch provider {
        case .claudeCode:
            try write([
                "type": "user", "uuid": messageID, "session_id": session, "parent_tool_use_id": NSNull(),
                "message": ["role": "user", "content": [content]] as WireObject,
            ], into: &exchange)
        case .codex:
            var input: WireObject = content
            input["text_elements"] = [String]()
            try request(.send, "turn/start", [
                "threadId": session, "clientUserMessageId": messageID, "input": [input],
            ], into: &exchange)
        case .antigravity:
            try request(.send, "session/prompt", ["sessionId": session, "prompt": [content]], into: &exchange)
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
        flushClaudeUnattributed(into: &exchange)
        children.endObservationAtParentBoundary(into: &exchange)
        let permissions = active.map { turn in turn.permissionOrder.compactMap { turn.permissions[$0] } } ?? []
        for permission in permissions {
            if (permission.model.subagentID != nil || permission.sourceThread != nil) && !permission.sent {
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
