import Foundation

public enum ChatAction: Sendable {
    /// With Claude Code, supply the UUID passed at launch and enable replay of user messages.
    /// Claude can send before the session-open event. Its first message elicits the session ID confirmation.
    /// Codex and ACP take a native session ID when resuming.
    case open(cwd: String, sessionID: String?, resume: Bool)
    case send(turn: ChatTurn, text: String)
    case interrupt(turnID: UUID)
    case denyPermission(id: UUID)
    case replyToPermission(turnID: UUID, id: UUID, optionID: String)
    /// The caller validates the choices against the account's catalog and attests an explicit full-access choice.
    case applySelection(ChatSelection, fullAccessConfirmed: Bool = false)
    /// Asks the CLI to compact the conversation. With Claude Code and ACP it takes a connection of its own, as a turn does.
    case compact(id: UUID)
    /// Checks a bounded page for positive evidence of a client message, without replaying it.
    case probeTurn(userMessageID: UUID)
}

public enum ChatEvent: Equatable, Sendable {
    case sessionOpened(nativeID: String)
    case sessionRejected
    case capabilitiesChanged(ChatCapabilities)
    case selectionConfirmed(ChatSelection)
    case selectionRejected(ChatSelection)
    case turnChanged(ChatTurn)
    /// Appends to the draft for this message. Completion replaces the draft with authoritative text.
    case messageDelta(turnID: UUID, messageID: UUID, parentActivityID: UUID?, text: String)
    case messageCompleted(ChatMessage)
    case activityUpdated(ChatActivity)
    case subagentUpdated(ChatSubagent)
    case subagentTail(ChatMessage, replacing: UUID?)
    case unattributedSubagentActivity(turnID: UUID)
    case permissionRequested(ChatPermissionRequest)
    /// Response bytes are ready for the service to send. The request is awaiting confirmation.
    case permissionResponseSent(id: UUID)
    case permissionResolved(id: UUID, outcome: ChatPermissionRequest.Resolution)
    case oversizedLineDiscarded
    case interruptionRejected(turnID: UUID)
    /// A nil state means that this probe found no usable evidence.
    case historyMatch(userMessageID: UUID, state: ChatTurn.State?)
    case contextUsageUpdated(ChatContextUsage)
    /// Each new state of one, by its `id`.
    case compactionUpdated(ChatCompaction)
}

/// Every write is a complete line, including the final LF.
public struct ChatExchange: Equatable, Sendable {
    public internal(set) var events: [ChatEvent] = []
    public internal(set) var writes: [Data] = []

    mutating func append(_ other: Self) {
        events.append(contentsOf: other.events)
        writes.append(contentsOf: other.writes)
    }
}
