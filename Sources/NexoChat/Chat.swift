import Foundation

public enum ChatProvider: String, Codable, Sendable {
    case claudeCode, codex, antigravity
}

public struct ChatRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let workspaceID: UUID
    public let worktreePath: String
    public let provider: ChatProvider
    public let createdAt: Date
    public var title: String
    public var updatedAt: Date
    public var nativeSessionID: String?
    public var providerVersion: String?

    public init(
        id: UUID = UUID(), workspaceID: UUID, worktreePath: String, provider: ChatProvider,
        title: String, createdAt: Date, nativeSessionID: String? = nil, providerVersion: String? = nil
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.worktreePath = worktreePath
        self.provider = provider
        self.createdAt = createdAt
        self.title = title
        self.updatedAt = createdAt
        self.nativeSessionID = nativeSessionID
        self.providerVersion = providerVersion
    }
}

public struct ChatTurn: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
        case submitted, accepted, running, completed, interrupted, failed, unknown

        public var isActive: Bool {
            switch self {
            case .submitted, .accepted, .running: true
            case .completed, .interrupted, .failed, .unknown: false
            }
        }
    }

    public let id: UUID
    public let chatID: UUID
    public let userMessageID: UUID
    public private(set) var state: State

    public init(id: UUID = UUID(), chatID: UUID, userMessageID: UUID) {
        self.id = id
        self.chatID = chatID
        self.userMessageID = userMessageID
        self.state = .submitted
    }

    /// Transitions out of uncertainty require positive evidence from the service's recovery.
    public mutating func transition(to next: State) throws(ChatError) {
        switch (state, next) {
        case (.submitted, .accepted), (.submitted, .failed), (.submitted, .unknown),
             (.accepted, .running),
             (.accepted, .completed), (.accepted, .interrupted), (.accepted, .failed), (.accepted, .unknown),
             (.running, .completed), (.running, .interrupted), (.running, .failed), (.running, .unknown),
             (.unknown, .accepted), (.unknown, .running), (.unknown, .completed), (.unknown, .interrupted), (.unknown, .failed):
            state = next
        default:
            throw .invalidTransition
        }
    }
}

public struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Sendable {
        case user, assistant
    }

    public let id: UUID
    public let turnID: UUID
    public let role: Role
    public let text: String
    public let parentActivityID: UUID?
    public let attachments: [ChatAttachment]
    public let mentions: [ChatMention]

    public init(
        id: UUID = UUID(), turnID: UUID, role: Role, text: String, parentActivityID: UUID? = nil,
        attachments: [ChatAttachment] = [], mentions: [ChatMention] = []
    ) {
        self.id = id
        self.turnID = turnID
        self.role = role
        self.text = text
        self.parentActivityID = parentActivityID
        self.attachments = attachments
        self.mentions = mentions
    }
}

public struct ChatActivity: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case thinking, command, fileEdit, search, tool, subagent
    }

    public enum State: String, Codable, Sendable {
        case pending, running, completed, failed, interrupted
    }

    public let id: UUID
    public let turnID: UUID
    public let parentID: UUID?
    public let kind: Kind
    public let state: State

    public init(id: UUID = UUID(), turnID: UUID, parentID: UUID? = nil, kind: Kind, state: State) {
        self.id = id
        self.turnID = turnID
        self.parentID = parentID
        self.kind = kind
        self.state = state
    }
}

public struct ChatPermissionRequest: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case command, fileEdit, access, tool, elicitation
    }

    public let id: UUID
    public let turnID: UUID
    public let activityID: UUID?
    public let kind: Kind

    public init(id: UUID = UUID(), turnID: UUID, activityID: UUID? = nil, kind: Kind) {
        self.id = id
        self.turnID = turnID
        self.activityID = activityID
        self.kind = kind
    }
}

public struct ChatAttachment: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case image, document, audio, video, binary
    }

    public let id: UUID
    public let name: String
    public let mediaType: String
    public let sizeBytes: UInt64
    public let kind: Kind

    public init(id: UUID = UUID(), name: String, mediaType: String, sizeBytes: UInt64, kind: Kind) {
        self.id = id
        self.name = name
        self.mediaType = mediaType
        self.sizeBytes = sizeBytes
        self.kind = kind
    }
}

/// A reference anchored to the sequence visible at send time. The service checks authorization before reading it.
public struct ChatMention: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let targetChatID: UUID
    public let targetWorkspaceID: UUID
    public let throughSequence: UInt64
    public let snapshotTitle: String
    public let utf16Offset: Int

    public init(
        id: UUID = UUID(), targetChatID: UUID, targetWorkspaceID: UUID,
        throughSequence: UInt64, snapshotTitle: String, utf16Offset: Int
    ) {
        self.id = id
        self.targetChatID = targetChatID
        self.targetWorkspaceID = targetWorkspaceID
        self.throughSequence = throughSequence
        self.snapshotTitle = snapshotTitle
        self.utf16Offset = utf16Offset
    }
}

public struct ChatCapabilities: Equatable, Sendable {
    public let resume: Bool
    public let interrupt: Bool
    public let reconcile: Bool
    public let multipleTurnsPerConnection: Bool
    public var imageAttachments: Bool { false }
    public var fileAttachments: Bool { false }
    public var subagents: Bool { false }
    public var interactivePermissions: Bool { false }
}

public enum ChatError: Error, Equatable, Sendable {
    case invalidTransition, invalidAction, unsupported, malformedLine, limitExceeded
}
