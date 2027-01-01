import Foundation

/// How much of its window the model has in use, as the CLI said of the session that is open. Never a sum of what was spent before,
/// and never a quota.
public struct ChatContextUsage: Equatable, Sendable {
    /// More than any window. What passes it is not a count of tokens.
    static let maximumTokens = 1_000_000_000

    public let sessionID: String
    /// Which one it is of this connection. The CLIs do not say when they measured.
    public let reading: Int
    public let used: Int
    public let total: Int
    /// Where the CLI compacts by itself. Only from a version that was seen to tell it right.
    public let threshold: Int?

    /// `nil` for what cannot be an occupied part of a window.
    public init?(sessionID: String, reading: Int, used: Int, total: Int, threshold: Int? = nil) {
        guard (1...Self.maximumTokens).contains(total), (1...total).contains(used) else { return nil }
        self.sessionID = sessionID
        self.reading = reading
        self.used = used
        self.total = total
        self.threshold = threshold.flatMap { (1...total).contains($0) ? $0 : nil }
    }

    fileprivate func isSame(as other: Self?) -> Bool {
        sessionID == other?.sessionID && used == other?.used && total == other?.total && threshold == other?.threshold
    }
}

/// The CLI gave the model a summary in the place of what came before. What Nexo keeps of the conversation does not change.
public struct ChatCompaction: Codable, Equatable, Identifiable, Sendable {
    public enum Origin: String, Codable, Sendable {
        case manual, automatic
        /// The CLI did not say.
        case unknown
    }

    public enum State: String, Codable, Sendable {
        case running
        /// The CLI said that it did it.
        case completed
        /// It did not happen.
        case failed
        /// Nobody knows if it did. It is never tried again by itself.
        case unknown
    }

    /// The one of the request, when the person asked for it.
    public let id: UUID
    /// The turn that it happened in. `nil` between turns.
    public let turnID: UUID?
    public internal(set) var origin: Origin
    public package(set) var state: State
    /// Tokens, only as the CLI counted them.
    public internal(set) var before: Int?
    public internal(set) var after: Int?
    public package(set) var failureReason: ChatTurn.FailureReason?

    public init(
        id: UUID = UUID(), turnID: UUID? = nil, origin: Origin, state: State = .running, before: Int? = nil, after: Int? = nil,
        failureReason: ChatTurn.FailureReason? = nil
    ) {
        self.id = id
        self.turnID = turnID
        self.origin = origin
        self.state = state
        self.before = before
        self.after = after
        self.failureReason = failureReason
    }

    /// What the store takes, and gives back.
    var isMark: Bool {
        state == .completed && failureReason == nil
            && [before, after].compactMap(\.self).allSatisfy { (1...ChatContextUsage.maximumTokens).contains($0) }
    }
}

/// The one that is going on in a connection.
struct ActiveCompaction: Sendable {
    var model: ChatCompaction
    /// The person asked for it, and the connection does nothing else until it ends.
    let isRequested: Bool
    var nativeID: String?
    var nativeTurn: String?
    /// The CLI said that it did it, and did not finish the request yet.
    var isConfirmed = false
}

extension Wire {
    /// A whole number of tokens. `nil` for anything else, also for zero, which a CLI says when it did not measure.
    static func tokens(_ value: Any?) -> Int? {
        guard case .number(let number) = WireID(value), (1...Int64(ChatContextUsage.maximumTokens)).contains(number) else { return nil }
        return Int(number)
    }
}

extension ChatAdapter {
    private var readsContext: Bool { !configurationRequired || controlEvidence?.contextUsage == true }
    private var marksCompactions: Bool {
        !configurationRequired || controlEvidence?.compactionMarks == true || controlEvidence?.compaction == true
    }

    /// The last turn is over, and the CLI was asked how much of the window it left.
    package var isReadingContext: Bool { phase != .closed && claudeContextRequest != nil }

    /// What goes in the environment of the process that is about to start, and only there: the configuration of the person is not
    /// touched. Empty when the CLI does as it is configured, or when nothing proves that this version obeys.
    package func contextEnvironment(autoCompact: Bool) -> [String: String] {
        !autoCompact && capabilities.autoCompactControl ? ["DISABLE_AUTO_COMPACT": "1"] : [:]
    }

    // MARK: Usage

    mutating func readUsage(used: Any?, total: Any?, threshold: Any? = nil, into exchange: inout ChatExchange) {
        // While it compacts, the count may be of the call that makes the summary.
        guard readsContext, compaction == nil, let session = nativeSessionID, let used = Wire.tokens(used), let total = Wire.tokens(total),
              let usage = ChatContextUsage(
                sessionID: session, reading: contextReadings + 1, used: used, total: total,
                threshold: controlEvidence?.contextThreshold == true ? Wire.tokens(threshold) : nil
              ), !usage.isSame(as: lastUsage) else { return }
        contextReadings += 1
        lastUsage = usage
        exchange.events.append(.contextUsageUpdated(usage))
    }

    // MARK: Compaction

    mutating func compact(_ id: UUID, into exchange: inout ChatExchange) throws {
        guard capabilities.compaction else { throw ChatError.unsupported }
        let waitingForClaudeInit = phase == .opening && provider == .claudeCode
        guard phase == .ready || waitingForClaudeInit, pending == nil, active == nil, compaction == nil, confirmedSelection != nil,
              let session = nativeSessionID ?? (waitingForClaudeInit ? opening?.expectedID : nil) else { throw ChatError.invalidAction }
        guard capabilities.multipleTurnsPerConnection || (usedTurns.isEmpty && !hasCompacted) else { throw ChatError.unsupported }
        guard nativeTurns.count < Self.maximumConnectionIDs else { throw ChatError.limitExceeded }
        let command = ["type": "text", "text": "/compact"]
        switch provider {
        case .claudeCode:
            try write([
                "type": "user", "uuid": id.uuidString.lowercased(), "session_id": session, "parent_tool_use_id": NSNull(),
                "message": ["role": "user", "content": [command]] as WireObject,
            ], into: &exchange)
        case .codex: try request(.compact, "thread/compact/start", ["threadId": session], into: &exchange)
        case .antigravity: try request(.compact, "session/prompt", ["sessionId": session, "prompt": [command]], into: &exchange)
        }
        hasCompacted = true
        let model = ChatCompaction(id: id, origin: .manual)
        compaction = ActiveCompaction(model: model, isRequested: true)
        exchange.events.append(.compactionUpdated(model))
    }

    /// What the CLI says of one. Without a request it is of its own, in the middle of a turn.
    mutating func observeCompaction(
        _ nativeID: String?, _ state: ChatCompaction.State, origin: ChatCompaction.Origin = .unknown, before: Int? = nil,
        after: Int? = nil, into exchange: inout ChatExchange
    ) {
        guard marksCompactions, nativeID.map(seenCompactions.contains) != true else { return }
        if compaction?.isRequested == true {
            if let nativeID { compaction?.nativeID = nativeID }
            if state == .completed {
                compaction?.isConfirmed = true
                compaction?.model.before = before
                compaction?.model.after = after
            }
            return
        }
        // Another one that started before this one ended has no end.
        if let old = compaction?.nativeID, let nativeID, old != nativeID { abandonCompaction(into: &exchange) }
        let isNew = compaction == nil
        var current = compaction ?? ActiveCompaction(
            model: ChatCompaction(turnID: active?.turn.id, origin: origin), isRequested: false, nativeID: nativeID
        )
        // There is nothing that failed when nobody saw it start.
        guard !isNew || state != .failed else { return }
        guard isNew || state != .running else { return }
        current.model.state = state
        if origin != .unknown { current.model.origin = origin }
        current.model.before = before
        current.model.after = after
        compaction = current
        if state != .running { settleCompaction(nativeID) }
        exchange.events.append(.compactionUpdated(current.model))
    }

    /// The CLI finished what the person asked for. Only what it said before tells if it compacted.
    mutating func finishRequestedCompaction(reason: ChatTurn.FailureReason? = nil, into exchange: inout ChatExchange) {
        guard var current = compaction, current.isRequested else { return }
        current.model.state = current.isConfirmed ? .completed : .failed
        current.model.failureReason = current.isConfirmed ? nil : reason ?? .other
        if let turn = current.nativeTurn { nativeTurns.insert(turn) }
        if case .compact = pending?.request { pending = nil }
        settleCompaction(current.nativeID)
        exchange.events.append(.compactionUpdated(current.model))
    }

    /// Nothing says anymore how it ended.
    mutating func abandonCompaction(into exchange: inout ChatExchange) {
        guard var current = compaction else { return }
        current.model.state = .unknown
        settleCompaction(current.nativeID)
        exchange.events.append(.compactionUpdated(current.model))
    }

    private mutating func settleCompaction(_ nativeID: String?) {
        if let nativeID, seenCompactions.count < Self.maximumConnectionIDs { seenCompactions.insert(nativeID) }
        compaction = nil
        // What was measured before says nothing of now.
        lastUsage = nil
    }

    // MARK: Claude Code

    mutating func requestClaudeContext(into exchange: inout ChatExchange) throws {
        guard capabilities.contextUsage, claudeContextRequest == nil else { return }
        let id = "nexo-" + UUID().uuidString.lowercased()
        try write(["type": "control_request", "request_id": id, "request": ["subtype": "get_context_usage"]], into: &exchange)
        claudeContextRequest = id
    }

    mutating func claudeContext(_ response: WireObject, into exchange: inout ChatExchange) {
        claudeContextRequest = nil
        guard response["subtype"] as? String == "success", let usage = response["response"] as? WireObject else { return }
        // The mark is of the model that was measured, and only while the CLI compacts by itself.
        let isOfModel = usage["model"] == nil || usage["model"] as? String == confirmedSelection?.modelID
        readUsage(
            used: usage["totalTokens"], total: usage["maxTokens"],
            threshold: isOfModel && Wire.flag(usage["isAutoCompactEnabled"]) == true ? usage["autoCompactThreshold"] : nil, into: &exchange
        )
    }

    mutating func claudeStatus(_ frame: WireObject, into exchange: inout ChatExchange) {
        guard isOfClaudeMain(frame) else { return }
        if frame["status"] as? String == "compacting" {
            observeCompaction(nil, .running, into: &exchange)
        } else if frame["compact_result"] as? String == "failed" {
            observeCompaction(nil, .failed, into: &exchange)
        }
    }

    mutating func claudeBoundary(_ frame: WireObject, into exchange: inout ChatExchange) {
        guard isOfClaudeMain(frame), let id = try? Wire.id(frame["uuid"]) else { return }
        let details = frame["compact_metadata"] as? WireObject
        let origin: ChatCompaction.Origin = switch details?["trigger"] as? String {
        case "manual": .manual
        case "auto": .automatic
        default: .unknown
        }
        observeCompaction(
            id, .completed, origin: origin, before: Wire.tokens(details?["pre_tokens"]), after: Wire.tokens(details?["post_tokens"]),
            into: &exchange
        )
    }

    /// Of this session, while it does something, and not of a subagent, which has a window of its own.
    private func isOfClaudeMain(_ frame: WireObject) -> Bool {
        guard let session = nativeSessionID, active != nil || compaction != nil else { return false }
        return frame["session_id"] as? String == session && (frame["parent_tool_use_id"] == nil || frame["parent_tool_use_id"] is NSNull)
    }

    // MARK: Codex

    /// `total` in the same notification is everything that was spent since the thread started, and is never read.
    mutating func codexUsage(_ params: WireObject, into exchange: inout ChatExchange) {
        guard let session = nativeSessionID, params["threadId"] as? String == session, let turn = try? Wire.id(params["turnId"]),
              // One that is late, of a turn that is over.
              active?.nativeID == nil || active?.nativeID == turn, let usage = params["tokenUsage"] as? WireObject else { return }
        if active != nil, active?.nativeID == nil, nativeTurns.contains(turn) { return }
        readUsage(used: (usage["last"] as? WireObject)?["totalTokens"], total: usage["modelContextWindow"], into: &exchange)
    }

    /// The answer to the request has no turn. It is the one that says that it compacts, in a thread where nothing else was asked.
    mutating func codexCompaction(_ method: String, _ params: WireObject, turnID: String, into exchange: inout ChatExchange) {
        guard let current = compaction, params["threadId"] as? String == nativeSessionID, !nativeTurns.contains(turnID) else { return }
        let item = params["item"] as? WireObject
        let isItem = ["item/started", "item/completed"].contains(method) && item?["type"] as? String == "contextCompaction"
        // One that fails at once may say only its end.
        if current.nativeTurn == nil, isItem || method == "turn/started" || method == "turn/completed" { compaction?.nativeTurn = turnID }
        guard compaction?.nativeTurn == turnID else { return }
        if isItem, let item { codexCompactionItem(item, isCompleted: method == "item/completed", into: &exchange) }
        guard method == "turn/completed" else { return }
        let turn = params["turn"] as? WireObject
        finishRequestedCompaction(
            reason: turn?["status"] as? String == "failed" ? codexFailure(turn?["error"] as? WireObject) : nil, into: &exchange
        )
    }

    mutating func codexCompactionItem(_ item: WireObject, isCompleted: Bool, into exchange: inout ChatExchange) {
        guard let id = try? Wire.id(item["id"]) else { return }
        let status = item["status"] as? String
        let state: ChatCompaction.State = !isCompleted ? .running : status == nil || status == "completed" ? .completed : .failed
        observeCompaction(id, state, origin: compaction?.isRequested == true ? .manual : .automatic, into: &exchange)
    }

    // MARK: Antigravity

    /// Only the client that says this hears of a compaction.
    var acpCompactionCapability: WireObject { marksCompactions && configurationRequired ? ["session": ["compaction": WireObject()]] : [:] }

    mutating func acpCommands(_ update: WireObject) {
        let commands = update["availableCommands"] as? [WireObject] ?? []
        acpCanCompact = commands.count <= 512 && commands.contains { $0["name"] as? String == "compact" }
    }

    mutating func acpCompaction(_ update: WireObject, into exchange: inout ChatExchange) {
        guard active != nil || compaction != nil, let id = try? Wire.id(update["compactionId"]) else { return }
        let origin: ChatCompaction.Origin = switch update["trigger"] as? String {
        case "manual": .manual
        case "auto", "automatic": .automatic
        default: .unknown
        }
        let state: ChatCompaction.State
        switch update["status"] as? String {
        case "in_progress": state = .running
        case "completed": state = .completed
        case "failed", "cancelled": state = .failed
        default: return
        }
        observeCompaction(id, state, origin: origin, into: &exchange)
    }

    mutating func acpCompactionResult(_ result: WireObject, into exchange: inout ChatExchange) {
        finishRequestedCompaction(
            reason: ["max_tokens", "max_turn_requests"].contains(result["stopReason"] as? String ?? "") ? .limit : nil, into: &exchange
        )
    }
}
