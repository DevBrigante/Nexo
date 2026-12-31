import Foundation

public enum ChatAction: Sendable {
    /// With Claude Code, supply the UUID passed at launch and enable replay of user messages.
    /// Codex and ACP take a native session ID when resuming.
    case open(cwd: String, sessionID: String?, resume: Bool)
    case send(turn: ChatTurn, text: String)
    case interrupt(turnID: UUID)
    case denyPermission(id: UUID)
    /// Checks a bounded page for positive evidence of a client message, without replaying it.
    case probeTurn(userMessageID: UUID)
}

public enum ChatEvent: Equatable, Sendable {
    case sessionOpened(nativeID: String)
    case sessionRejected
    case turnChanged(ChatTurn)
    /// Appends to the draft for this message. Completion replaces the draft with authoritative text.
    case messageDelta(turnID: UUID, messageID: UUID, parentActivityID: UUID?, text: String)
    case messageCompleted(ChatMessage)
    case activityUpdated(ChatActivity)
    case permissionRequested(ChatPermissionRequest)
    case permissionResolved(id: UUID)
    case interruptionRejected(turnID: UUID)
    /// A nil state means that this probe found no usable evidence.
    case historyMatch(userMessageID: UUID, state: ChatTurn.State?)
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
