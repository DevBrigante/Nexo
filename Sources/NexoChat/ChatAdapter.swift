import Foundation

/// One adapter per CLI connection and chat. The caller owns framing, transport and serialization of calls.
public struct ChatAdapter: Sendable {
    public static let maximumLineBytes = 256 << 10

    static let maximumTurnBytes = 8 << 20
    static let maximumTurnLines = 8192
    static let maximumConnectionIDs = 4096

    enum Phase: Sendable {
        case fresh, opening, ready, closed
    }

    enum Request: Sendable {
        case initialize, openSession, send, interrupt(UUID), probe(UUID)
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
    var usedTurns: Set<UUID> = []
    var usedUserMessages: Set<UUID> = []
    var nativeTurns: Set<String> = []
    var claudeMessages: Set<String> = []
    var claudeFrames: Set<String> = []
    var serverRequests: Set<WireID> = []
    var readBytes = 0
    var readLines = 0

    public init(chatID: UUID, provider: ChatProvider) {
        self.chatID = chatID
        self.provider = provider
    }

    public var capabilities: ChatCapabilities {
        ChatCapabilities(
            resume: provider != .antigravity || acpCanLoad,
            interrupt: provider == .codex,
            reconcile: provider == .codex,
            multipleTurnsPerConnection: provider == .codex
        )
    }

    public mutating func apply(_ action: ChatAction) throws -> ChatExchange {
        var draft = self
        let exchange = try draft.encode(action)
        self = draft
        return exchange
    }

    /// Receives one line, with or without its closing LF. Invalid input leaves the state unchanged apart from the read budget.
    /// The caller can disconnect on a limit or transport failure to obtain the remaining turn state.
    public mutating func receive(_ line: Data) throws -> ChatExchange {
        guard phase != .closed else { return ChatExchange() }
        if phase == .opening || active != nil || pending != nil {
            guard line.count <= Self.maximumTurnBytes - readBytes, readLines < Self.maximumTurnLines else {
                throw ChatError.limitExceeded
            }
            readBytes += line.count
            readLines += 1
        }
        let frame = try Wire.decode(line)
        var draft = self
        var exchange = ChatExchange()
        if provider == .claudeCode {
            try draft.receiveClaude(frame, into: &exchange)
        } else {
            try draft.receiveRPC(frame, line: line, into: &exchange)
        }
        self = draft
        return exchange
    }

    /// Closes this adapter. Reconnecting requires a fresh adapter for the new transport.
    /// The service decides whether to recover a turn reported as unknown.
    public mutating func disconnect() throws(ChatError) -> ChatExchange {
        var exchange = ChatExchange()
        if phase == .opening { exchange.events.append(.sessionRejected) }
        if var turn = active {
            try turn.finish(.unknown, into: &exchange)
        }
        active = nil
        pending = nil
        opening = nil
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
            guard let permission = active?.permissions.removeValue(forKey: id) else { throw ChatError.invalidAction }
            try refuse(permission.id, using: permission.refusal, into: &exchange)
            exchange.events.append(.permissionResolved(id: id))
        case .probeTurn(let messageID):
            guard capabilities.reconcile else { throw ChatError.unsupported }
            guard phase == .ready, active == nil, pending == nil, let session = nativeSessionID else { throw ChatError.invalidAction }
            resetBudget()
            try request(.probe(messageID), "thread/turns/list", [
                "threadId": session, "limit": 5, "itemsView": "full", "sortDirection": "desc",
            ], into: &exchange)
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
        resetBudget()
        let client = ["name": "nexo", "title": "Nexo", "version": "1"]
        switch provider {
        case .claudeCode:
            // The launch arguments perform the handshake. Wait for system/init.
            break
        case .codex:
            try request(.initialize, "initialize", ["clientInfo": client, "capabilities": ["experimentalApi": false]], into: &exchange)
        case .antigravity:
            try request(.initialize, "initialize", ["protocolVersion": 1, "clientInfo": client, "clientCapabilities": [:]], into: &exchange)
        }
    }

    private mutating func send(turn: ChatTurn, text: String, into exchange: inout ChatExchange) throws {
        guard phase == .ready, pending == nil, active == nil, let session = nativeSessionID,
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
        usedTurns.insert(turn.id)
        usedUserMessages.insert(turn.userMessageID)
        active = ActiveTurn(turn: turn)
        resetBudget()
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

    mutating func resetBudget() {
        readBytes = 0
        readLines = 0
    }

    mutating func complete(_ state: ChatTurn.State, into exchange: inout ChatExchange) throws(ChatError) {
        try active?.finish(state, into: &exchange)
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
