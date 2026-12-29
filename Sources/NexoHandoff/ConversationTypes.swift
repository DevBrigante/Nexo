import Foundation

public struct ConversationEntry: Equatable, Sendable {
    public enum Speaker: Equatable, Hashable, Sendable {
        case person
        case agent
    }

    public let speaker: Speaker
    public let text: String
    public let date: Date?

    public init(speaker: Speaker, text: String, date: Date? = nil) {
        self.speaker = speaker
        self.text = text
        self.date = date
    }
}

public struct Conversation: Equatable, Sendable {
    /// Ordered from oldest to newest.
    public let entries: [ConversationEntry]
    public let cliVersion: String?
    public let ignoredKinds: Set<String>

    public init(
        entries: [ConversationEntry],
        cliVersion: String? = nil,
        ignoredKinds: Set<String> = []
    ) {
        self.entries = entries
        self.cliVersion = cliVersion
        self.ignoredKinds = ignoredKinds
    }
}

public enum ConversationFailure: Error, Equatable, Sendable {
    case missing
    case notRegularFile
    case tooLarge
    case unknownFormat
    case truncated
}

public struct HandoffSource: Equatable, Sendable {
    public let agentName: String
    public let conversation: Conversation

    public init(agentName: String, conversation: Conversation) {
        self.agentName = agentName
        self.conversation = conversation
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
