import Foundation

public struct ConversationEntry: Equatable, Sendable {
    public enum Speaker: Equatable, Hashable, Sendable {
        case person
        case program
        case agent
    }

    public enum Kind: Equatable, Hashable, Sendable {
        case speech(Speaker)
        case interruption
    }

    public let id: String?
    public let kind: Kind
    public let text: String
    public let date: Date?

    public var speaker: Speaker? {
        if case .speech(let speaker) = kind { return speaker }
        return nil
    }

    public init(id: String? = nil, kind: Kind, text: String, date: Date? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.date = date
    }

    public init(id: String? = nil, speaker: Speaker, text: String, date: Date? = nil) {
        self.id = id
        self.kind = .speech(speaker)
        self.text = text
        self.date = date
    }
}

public struct Conversation: Equatable, Sendable {
    /// Ordered from oldest to newest.
    public let entries: [ConversationEntry]
    public let cliVersion: String?
    public let ignoredKinds: Set<String>
    public let omittedUncertainCount: Int
    public let hasOlderUnread: Bool

    public init(
        entries: [ConversationEntry],
        cliVersion: String? = nil,
        ignoredKinds: Set<String> = [],
        omittedUncertainCount: Int = 0,
        hasOlderUnread: Bool = false
    ) {
        self.entries = entries
        self.cliVersion = cliVersion
        self.ignoredKinds = ignoredKinds
        self.omittedUncertainCount = omittedUncertainCount
        self.hasOlderUnread = hasOlderUnread
    }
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
public struct CodexTurnsRequest: Equatable, Sendable {
    public enum SortDirection: String, Equatable, Sendable {
        case descending = "desc"
    }

    public let cursor: String?
    public let sortDirection: SortDirection
    public let itemsView: String

    public init(
        cursor: String?,
        sortDirection: SortDirection = .descending,
        itemsView: String = "full"
    ) {
        self.cursor = cursor
        self.sortDirection = sortDirection
        self.itemsView = itemsView
    }
}

/// One conversation source in the chronological order of agent switches (oldest agent first).
public struct HandoffSource: Sendable {
    public enum Kind: Sendable {
        case claude(file: URL)
        case antigravity(file: URL)
        case codex(fetchPage: @Sendable (CodexTurnsRequest) throws -> Data)
        case memory(Conversation)
    }

    public let agentName: String
    public let kind: Kind

    public init(agentName: String, kind: Kind) {
        self.agentName = agentName
        self.kind = kind
    }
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
