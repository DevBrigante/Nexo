import Foundation

public enum ChatProvider: String, Codable, Sendable {
    case claudeCode, codex, antigravity
}

public enum ChatPermissionMode: String, Codable, Sendable {
    case ask, acceptEdits, fullAccess
}

public struct ChatSelection: Equatable, Sendable {
    public let modelID: String?
    public let effort: String?
    public let permissionMode: ChatPermissionMode

    public init(modelID: String? = nil, effort: String? = nil, permissionMode: ChatPermissionMode = .ask) {
        self.modelID = modelID
        self.effort = effort
        self.permissionMode = permissionMode
    }

    var isValid: Bool {
        [modelID, effort].compactMap { $0 }.allSatisfy { Wire.isID($0) && !$0.hasPrefix("-") }
    }
}

/// Supplied by the service from login proofs for a resolved installation and account.
/// CLI advertisements may narrow this evidence and cannot grant controls on their own.
package struct ChatControlEvidence: Sendable {
    package let provider: ChatProvider
    package let version: String
    package let accountID: String
    package let interrupt: Bool
    package let permissionReplies: Bool
    package let allowOnce: Set<ChatPermissionRequest.Kind>
    package let permissionModes: Set<ChatPermissionMode>
    package let modelSelection: Bool
    package let effortSelection: Bool
    /// The CLI tells how much of the window is in use.
    package let contextUsage: Bool
    /// It tells right where it compacts by itself.
    package let contextThreshold: Bool
    /// It tells when it compacted.
    package let compactionMarks: Bool
    /// It compacts when asked, and says so.
    package let compaction: Bool
    /// Its process can be told not to compact by itself, without the configuration of the person.
    package let autoCompactControl: Bool
    /// The CLI tells how much of the account was used.
    package let usage: Bool
    /// It tells which skills and commands it takes.
    package let skills: Bool
    /// The MCP servers that it was seen to take from Nexo, without the value of any variable.
    package let serverTransports: Set<ChatMCPServer.Transport.Kind>
    /// The ones of the project stayed out. Only Antigravity needs it: the others have a documented way.
    package let isolatesServers: Bool
    /// It took images with the message.
    package let images: Bool
    /// It publishes artifacts by itself, in the account of the person.
    package let artifacts: Bool

    package init(
        provider: ChatProvider, version: String, accountID: String, interrupt: Bool = false,
        permissionReplies: Bool = false, allowOnce: Set<ChatPermissionRequest.Kind> = [],
        permissionModes: Set<ChatPermissionMode> = [], modelSelection: Bool = false, effortSelection: Bool = false,
        contextUsage: Bool = false, contextThreshold: Bool = false, compactionMarks: Bool = false, compaction: Bool = false,
        autoCompactControl: Bool = false, usage: Bool = false, skills: Bool = false,
        serverTransports: Set<ChatMCPServer.Transport.Kind> = [], isolatesServers: Bool = false, images: Bool = false, artifacts: Bool = false
    ) {
        self.provider = provider
        self.version = version
        self.accountID = accountID
        self.interrupt = interrupt
        self.permissionReplies = permissionReplies
        self.allowOnce = allowOnce
        self.permissionModes = permissionModes
        self.modelSelection = modelSelection
        self.effortSelection = effortSelection
        self.contextUsage = contextUsage
        self.contextThreshold = contextThreshold
        self.compactionMarks = compactionMarks
        self.compaction = compaction
        self.autoCompactControl = autoCompactControl
        self.usage = usage
        self.skills = skills
        self.serverTransports = serverTransports
        self.isolatesServers = isolatesServers
        self.images = images
        self.artifacts = artifacts
    }
}

public struct ChatRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let workspaceID: UUID
    public let worktreePath: String
    public let provider: ChatProvider
    public let createdAt: Date
    public private(set) var title: String
    public var updatedAt: Date
    public var nativeSessionID: String?
    public var providerVersion: String?
    public var permissionMode: ChatPermissionMode
    /// An opaque reference into the service's account store. Without one, the person has to choose before anything is sent.
    public private(set) var providerAccountId: String?
    public var modelId: String?
    public var reasoningEffort: String?
    /// The person chose the title, and nothing else may change it.
    public private(set) var isTitleManual: Bool
    /// The person put it away.
    public var isArchived: Bool

    public init(
        id: UUID = UUID(), workspaceID: UUID, worktreePath: String, provider: ChatProvider,
        title: String, createdAt: Date, nativeSessionID: String? = nil, providerVersion: String? = nil,
        permissionMode: ChatPermissionMode = .ask, providerAccountId: String? = nil, modelId: String? = nil,
        reasoningEffort: String? = nil, isTitleManual: Bool = false, isArchived: Bool = false
    ) {
        self.id = id
        self.workspaceID = workspaceID
        self.worktreePath = worktreePath
        self.provider = provider
        self.createdAt = createdAt
        self.title = Self.clean(title)
        self.updatedAt = createdAt
        self.nativeSessionID = nativeSessionID
        self.providerVersion = providerVersion
        self.permissionMode = permissionMode
        self.providerAccountId = providerAccountId
        self.modelId = modelId
        self.reasoningEffort = reasoningEffort
        self.isTitleManual = isTitleManual
        self.isArchived = isArchived
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        workspaceID = try fields.decode(UUID.self, forKey: .workspaceID)
        worktreePath = try fields.decode(String.self, forKey: .worktreePath)
        provider = try fields.decode(ChatProvider.self, forKey: .provider)
        title = try fields.decode(String.self, forKey: .title)
        createdAt = try fields.decode(Date.self, forKey: .createdAt)
        updatedAt = try fields.decode(Date.self, forKey: .updatedAt)
        nativeSessionID = try fields.decodeIfPresent(String.self, forKey: .nativeSessionID)
        providerVersion = try fields.decodeIfPresent(String.self, forKey: .providerVersion)
        permissionMode = (try? fields.decode(ChatPermissionMode.self, forKey: .permissionMode)) ?? .ask
        providerAccountId = try fields.decodeIfPresent(String.self, forKey: .providerAccountId)
        modelId = try fields.decodeIfPresent(String.self, forKey: .modelId)
        reasoningEffort = try fields.decodeIfPresent(String.self, forKey: .reasoningEffort)
        isTitleManual = try fields.decodeIfPresent(Bool.self, forKey: .isTitleManual) ?? false
        isArchived = try fields.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
    }

    /// The person wrote this title. False when there is nothing in it, and the chat keeps the one it had.
    @discardableResult
    public mutating func rename(_ title: String) -> Bool {
        let title = Self.clean(title)
        guard !title.isEmpty else { return false }
        self.title = title
        isTitleManual = true
        return true
    }

    /// A title that Nexo or a model made, which may arrive late. False when the person already chose one.
    @discardableResult
    public mutating func suggest(title: String) -> Bool {
        let title = Self.clean(title)
        guard !isTitleManual, !title.isEmpty else { return false }
        self.title = title
        return true
    }

    /// What the person allowed in one account does not follow the chat to another.
    public mutating func use(account: String?) {
        guard account != providerAccountId else { return }
        providerAccountId = account
        permissionMode = .ask
    }

    /// For what comes from an older copy: the person may have taken back since then what it allows, or left that account.
    package mutating func removeGrants() {
        providerAccountId = nil
        permissionMode = .ask
    }

    /// One line, without what could change how the text around it looks.
    private static func clean(_ title: String) -> String {
        let words = Wire.withoutControls(title).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return ChatLimits.cut(words, toBytes: ChatLimits.titleBytes)
    }

    /// What the store takes, and gives back.
    package var isValid: Bool {
        let names = [nativeSessionID, providerVersion, providerAccountId, modelId, reasoningEffort].compactMap(\.self)
        return worktreePath.hasPrefix("/") && worktreePath.utf8.count <= 4096 && !worktreePath.utf8.contains(0)
            && title.utf8.count <= ChatLimits.titleBytes && names.allSatisfy(ChatLimits.isName)
    }
}

public struct ChatTurn: Codable, Equatable, Identifiable, Sendable {
    public enum FailureReason: String, Codable, Sendable {
        /// The window of the model, what the account may spend, and any other limit are three things. What a CLI does not tell apart is
        /// a `limit`.
        case contextFull, quota, limit, authentication, processExited, protocolViolation, other
    }

    public enum State: String, CaseIterable, Codable, Sendable {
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
    public private(set) var failureReason: FailureReason?

    public init(id: UUID = UUID(), chatID: UUID, userMessageID: UUID) {
        self.id = id
        self.chatID = chatID
        self.userMessageID = userMessageID
        self.state = .submitted
    }

    /// Transitions out of uncertainty require positive evidence from the service's recovery.
    public mutating func transition(to next: State, reason: FailureReason? = nil) throws(ChatError) {
        guard reason == nil || next == .failed || next == .unknown else { throw .invalidTransition }
        switch (state, next) {
        case (.submitted, .accepted), (.submitted, .failed), (.submitted, .unknown),
             (.accepted, .running),
             (.accepted, .completed), (.accepted, .interrupted), (.accepted, .failed), (.accepted, .unknown),
             (.running, .completed), (.running, .interrupted), (.running, .failed), (.running, .unknown),
             (.unknown, .accepted), (.unknown, .running), (.unknown, .completed), (.unknown, .interrupted), (.unknown, .failed):
            state = next
            failureReason = reason ?? (next == .failed ? .other : nil)
        default:
            throw .invalidTransition
        }
    }
}

public struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Sendable {
        case user, assistant, delegator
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
        case pending, running, completed, failed, interrupted, unknown
    }

    public let id: UUID
    public let turnID: UUID
    public let parentID: UUID?
    public let kind: Kind
    public let state: State
    public let label: String?

    public init(id: UUID = UUID(), turnID: UUID, parentID: UUID? = nil, kind: Kind, state: State, label: String? = nil) {
        self.id = id
        self.turnID = turnID
        self.parentID = parentID
        self.kind = kind
        self.state = state
        self.label = label
    }
}

public struct ChatPermissionRequest: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case command, fileEdit, access, tool, elicitation
    }

    public struct Option: Codable, Equatable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable {
            case rejectOnce, rejectAlways, allowOnce, allowAlways, cancel
        }

        public let id: String
        public let label: String?
        public let kind: Kind

        init(id: String, label: String?, kind: Kind) {
            self.id = id
            self.label = Wire.permissionPreview(label, limit: 256).text
            self.kind = kind
        }

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let id = try fields.decode(String.self, forKey: .id)
            guard Wire.isID(id) else {
                throw DecodingError.dataCorruptedError(forKey: .id, in: fields, debugDescription: "Invalid permission option ID")
            }
            self.init(
                id: id, label: try fields.decodeIfPresent(String.self, forKey: .label),
                kind: try fields.decode(Kind.self, forKey: .kind)
            )
        }
    }

    public struct Details: Codable, Equatable, Sendable {
        public let toolName: String?
        public let command: String?
        public let changeSummary: String?
        public let workingDirectory: String?
        /// Bounded JSON containing all arguments of the tool if the CLI supplied them.
        public let input: String?
        public let options: [Option]
        /// The available details omit or shorten some of the requested action.
        public let isIncomplete: Bool

        public init(
            toolName: String? = nil, command: String? = nil, changeSummary: String? = nil, workingDirectory: String? = nil,
            options: [Option] = [], isIncomplete: Bool = true, input: String? = nil
        ) {
            let tool = Wire.permissionPreview(toolName, limit: 256)
            let command = Wire.permissionPreview(command, limit: 16 << 10)
            let summary = Wire.permissionPreview(changeSummary, limit: 16 << 10)
            let directory = Wire.permissionPreview(workingDirectory, limit: 4096)
            self.toolName = tool.text
            self.command = command.text
            self.changeSummary = summary.text
            self.workingDirectory = directory.text
            let arguments = Wire.permissionPreview(input, limit: 16 << 10)
            self.input = arguments.text
            self.options = Array(options.prefix(32))
            self.isIncomplete = isIncomplete || tool.wasCut || command.wasCut || summary.wasCut || directory.wasCut
                || arguments.wasCut || options.count > 32
        }

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                toolName: fields.decodeIfPresent(String.self, forKey: .toolName),
                command: fields.decodeIfPresent(String.self, forKey: .command),
                changeSummary: fields.decodeIfPresent(String.self, forKey: .changeSummary),
                workingDirectory: fields.decodeIfPresent(String.self, forKey: .workingDirectory),
                options: fields.decodeIfPresent([Option].self, forKey: .options) ?? [],
                isIncomplete: fields.decodeIfPresent(Bool.self, forKey: .isIncomplete) ?? true,
                input: fields.decodeIfPresent(String.self, forKey: .input)
            )
        }
    }

    public enum Resolution: String, Codable, Sendable {
        case confirmed, cancelled, expired, unconfirmed
    }

    public let id: UUID
    public let turnID: UUID
    public let activityID: UUID?
    public let subagentID: UUID?
    public let kind: Kind
    public let details: Details

    public init(id: UUID = UUID(), turnID: UUID, activityID: UUID? = nil, subagentID: UUID? = nil, kind: Kind, details: Details = Details()) {
        self.id = id
        self.turnID = turnID
        self.activityID = activityID
        self.subagentID = subagentID
        self.kind = kind
        self.details = details
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: fields.decode(UUID.self, forKey: .id),
            turnID: fields.decode(UUID.self, forKey: .turnID),
            activityID: fields.decodeIfPresent(UUID.self, forKey: .activityID),
            subagentID: fields.decodeIfPresent(UUID.self, forKey: .subagentID),
            kind: fields.decode(Kind.self, forKey: .kind),
            details: fields.decodeIfPresent(Details.self, forKey: .details) ?? Details(isIncomplete: true)
        )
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

/// What the person mentioned in a message that was sent. The service checks authorization before reading a chat.
public struct ChatMention: Codable, Equatable, Identifiable, Sendable {
    /// Another chat, up to the sequence visible at send time.
    public struct Chat: Codable, Equatable, Sendable {
        public let targetChatID: UUID
        public let targetWorkspaceID: UUID
        public let throughSequence: UInt64
        public let snapshotTitle: String

        public init(targetChatID: UUID, targetWorkspaceID: UUID, throughSequence: UInt64, snapshotTitle: String) {
            self.targetChatID = targetChatID
            self.targetWorkspaceID = targetWorkspaceID
            self.throughSequence = throughSequence
            self.snapshotTitle = snapshotTitle
        }
    }

    public enum Target: Equatable, Sendable {
        case chat(Chat)
        /// Inside the worktree of the chat that has the message.
        case path(ChatPath)
    }

    public let id: UUID
    public let target: Target
    public let utf16Offset: Int

    private enum CodingKeys: String, CodingKey { case id, utf16Offset }

    public init(id: UUID = UUID(), target: Target, utf16Offset: Int) throws(ChatError) {
        guard utf16Offset >= 0 else { throw .invalidMention }
        self.id = id
        self.target = target
        self.utf16Offset = utf16Offset
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: fields.decode(UUID.self, forKey: .id),
            target: ChatPath.inMention(decoder).map(Target.path) ?? .chat(Chat(from: decoder)),
            utf16Offset: fields.decode(Int.self, forKey: .utf16Offset)
        )
    }

    /// The target goes next to the other fields, where a chat always was.
    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id, forKey: .id)
        try fields.encode(utf16Offset, forKey: .utf16Offset)
        switch target {
        case .chat(let chat): try chat.encode(to: encoder)
        case .path(let path): try path.encode(to: encoder)
        }
    }

    /// What the store takes, and gives back.
    var isStorable: Bool {
        switch target {
        case .chat(let chat): chat.snapshotTitle.utf8.count <= ChatLimits.titleBytes && chat.throughSequence <= ChatLimits.lastNumber
        case .path: true
        }
    }

    /// A chip can be placed only between characters of the containing message.
    public func isValid(in text: String) -> Bool {
        Self.isPlace(utf16Offset, in: text)
    }

    static func isPlace(_ utf16Offset: Int, in text: String) -> Bool {
        let utf16 = text.utf16
        guard utf16Offset >= 0, let offset = utf16.index(utf16.startIndex, offsetBy: utf16Offset, limitedBy: utf16.endIndex),
              let index = String.Index(offset, within: text) else { return false }
        return index == text.endIndex || text.indices.contains(index)
    }
}

public struct ChatCapabilities: Equatable, Sendable {
    public let resume: Bool
    public let interrupt: Bool
    public let reconcile: Bool
    public let multipleTurnsPerConnection: Bool
    public var fileAttachments: Bool { false }
    public let subagentCapability: ChatSubagentCapability
    public var subagents: Bool { subagentCapability.evidence == .measured }
    public let interactivePermissions: Bool
    public let allowOnce: Set<ChatPermissionRequest.Kind>
    public let permissionModes: Set<ChatPermissionMode>
    public let modelSelection: Bool
    public let effortSelection: Bool
    public let contextUsage: Bool
    public let compaction: Bool
    public let autoCompactControl: Bool
    public let imageAttachments: Bool
    public let usage: Bool
    public let skills: Bool
    public let serverTransports: Set<ChatMCPServer.Transport.Kind>
    /// The CLI publishes artifacts by itself. Nexo only says so: it makes and shows none.
    public let artifacts: Bool
}

public enum ChatError: Error, Equatable, Sendable {
    case invalidTransition, invalidAction, invalidMention, unsupported, malformedLine, limitExceeded
}
