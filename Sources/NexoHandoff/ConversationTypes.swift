import Foundation

/// Centralized internal limits for reading and preparing handoffs.
struct HandoffLimits: Sendable {
    static let standard = HandoffLimits()

    var maxPackageBytes: Int = 256 * 1024
    var maxSingleSpeechBytes: Int = 64 * 1024
    var maxBytesReadPerSource: Int = 512 * 1024 * 1024
    var maxLineBytes: Int = 16 * 1024 * 1024
    var maxCodexPages: Int = 100
    var maxBranchBytes: Int = 120
    var maxFilePathBytes: Int = 200
    var maxAgentNameBytes: Int = 48
    var maxIgnoredKindsListed: Int = 5
    var maxIgnoredKindBytes: Int = 40
}

public enum ConversationFailure: Error, Equatable, Sendable {
    case missing
    case notRegularFile
    case tooLarge
    case unknownFormat
    case truncated
    case fetchFailed
}

/// Request passed to the Codex `thread/turns/list` page fetcher closure.
/// Callers must pass `sortDirection: "desc"` and `itemsView: "full"` to Codex.
public struct CodexTurnsRequest: Equatable, Sendable {
    public let cursor: String?

    public init(cursor: String?) {
        self.cursor = cursor
    }
}

/// One conversation source in chronological order of agent switches (oldest first, most recent last).
public struct HandoffSource: Sendable {
    public enum Kind: Sendable {
        /// `open` gives the file to read, and is called once. Only the whole lines up to `until` count, or all of it.
        case claude(open: @Sendable () throws -> FileHandle, until: Int64? = nil)
        case antigravity(open: @Sendable () throws -> FileHandle, until: Int64? = nil)
        case codex(fetchPage: @Sendable (CodexTurnsRequest) throws -> Data)
    }

    public let agentName: String
    public let kind: Kind
    /// The agent said that a turn ended in it. Then nothing to read is a failure, and not a conversation where nothing was said.
    public let hasSpeech: Bool

    public init(agentName: String, kind: Kind, hasSpeech: Bool = false) {
        self.agentName = agentName
        self.kind = kind
        self.hasSpeech = hasSpeech
    }
}

/// A conversation that is not in the text, of the same folder and of the same time as one that is.
public enum OtherConversation: Equatable, Sendable {
    case known(agentName: String)
    /// Nobody could tell whether there was one.
    case possible(agentName: String)
}

public struct ChangedFile: Equatable, Sendable {
    public let path: String
    public let isCommitted: Bool

    public init(path: String, isCommitted: Bool) {
        self.path = path
        self.isCommitted = isCommitted
    }
}

public struct HandoffPage: Equatable, Sendable {
    public let text: String
    public let next: String?
    public let wasCut: Bool

    public init(text: String, next: String?, wasCut: Bool) {
        self.text = text
        self.next = next
        self.wasCut = wasCut
    }
}

public enum HandoffFailure: Error, Equatable, Sendable {
    case invalidCursor
    case limitTooSmall(minimum: Int)
    case sourceFailed(agentName: String, failure: ConversationFailure)
}

// MARK: - Internal conversation model

struct ConversationEntry: Equatable, Sendable {
    enum Speaker: Equatable, Hashable, Sendable {
        case person
        case program
        case agent
    }

    enum Kind: Equatable, Hashable, Sendable {
        case speech(Speaker)
        case interruption
    }

    let kind: Kind
    let text: String
    let wasMiddleCut: Bool

    init(kind: Kind, text: String, wasMiddleCut: Bool = false) {
        self.kind = kind
        self.text = text
        self.wasMiddleCut = wasMiddleCut
    }
}

struct Conversation: Equatable, Sendable {
    /// Ordered oldest to newest.
    let entries: [ConversationEntry]
    let ignoredKinds: Set<String>
    let omittedUncertainCount: Int
    let incompleteStatusCount: Int
    let skippedOversizedLines: Int
    let hasOlderUnread: Bool
    let hitReadByteLimit: Bool

    /// Nothing was said, as far as all of it could be read.
    var isEmpty: Bool {
        entries.isEmpty && ignoredKinds.isEmpty && omittedUncertainCount == 0 && incompleteStatusCount == 0
            && skippedOversizedLines == 0 && !hasOlderUnread && !hitReadByteLimit
    }

    init(
        entries: [ConversationEntry],
        ignoredKinds: Set<String> = [],
        omittedUncertainCount: Int = 0,
        incompleteStatusCount: Int = 0,
        skippedOversizedLines: Int = 0,
        hasOlderUnread: Bool = false,
        hitReadByteLimit: Bool = false
    ) {
        self.entries = entries
        self.ignoredKinds = ignoredKinds
        self.omittedUncertainCount = omittedUncertainCount
        self.incompleteStatusCount = incompleteStatusCount
        self.skippedOversizedLines = skippedOversizedLines
        self.hasOlderUnread = hasOlderUnread
        self.hitReadByteLimit = hitReadByteLimit
    }
}
