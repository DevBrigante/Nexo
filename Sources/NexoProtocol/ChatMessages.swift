import Foundation

/// What goes between the window and the service about chats. These are not the types that the service keeps or that the CLIs
/// speak: nothing here has a native session, a folder of an account or the output of a CLI.
public enum ChatDTO {
    /// What one request or answer may have. What a chat may have is up to the service.
    public enum Limits {
        public static let pageEntries = 200
        public static let chatsPerPage = 500
        public static let listItems = 32
        public static let pathBytes = 4096
        public static let titleBytes = 4096
        public static let identifierBytes = 256
        public static let argumentsPerServer = 128
        public static let argumentBytes = 4096
        public static let variablesPerServer = 64
    }

    public enum Provider: String, Codable, Sendable {
        case claudeCode, codex, antigravity

        public var displayName: String {
            switch self {
            case .claudeCode: Agent.claudeCode.displayName
            case .codex: Agent.codex.displayName
            case .antigravity: Agent.antigravity.displayName
            }
        }
    }
    public enum Permission: String, Codable, Sendable { case ask, acceptEdits, fullAccess }
    public enum Reasoning: String, Codable, Sendable { case low, medium, high, extra }

    // MARK: Chats

    /// Where a new chat works. Never a path: the service finds the folder in what the person registered.
    public enum Place: Codable, Equatable, Sendable {
        /// `worktree` is `Worktree.identity`. Without it, the folder of the project.
        case project(UUID, worktree: String?)
        case noProject
    }

    public struct Reference: Codable, Hashable, Sendable {
        public var id: UUID
        /// `nil` for a chat without a project.
        public var project: UUID?

        public init(id: UUID, project: UUID?) {
            self.id = id
            self.project = project
        }
    }

    public struct Summary: Codable, Equatable, Identifiable, Sendable {
        public var chat: Reference
        public var provider: Provider
        public var title: String
        public var isTitleManual: Bool
        public var createdAt: Date
        public var updatedAt: Date
        /// A turn is going on or waits for the person, or a subagent is not over.
        public var isActive: Bool
        /// The person put it away. It opens and goes on as any other.
        public var isArchived: Bool
        public var id: UUID { chat.id }

        public init(
            chat: Reference, provider: Provider, title: String, isTitleManual: Bool, createdAt: Date, updatedAt: Date, isActive: Bool,
            isArchived: Bool = false
        ) {
            self.chat = chat
            self.provider = provider
            self.title = title
            self.isTitleManual = isTitleManual
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.isActive = isActive
            self.isArchived = isArchived
        }
    }

    public struct List: Codable, Equatable, Sendable {
        /// The most recent first.
        public var chats: [Summary]
        /// Their files stay where they are.
        public var damaged: Int
        public var unreadable: Int
        public var newer: Int
        /// Ask for the rest after this one. `nil` at the end.
        public var next: UUID?

        public init(chats: [Summary], damaged: Int = 0, unreadable: Int = 0, newer: Int = 0, next: UUID? = nil) {
            self.chats = chats
            self.damaged = damaged
            self.unreadable = unreadable
            self.newer = newer
            self.next = next
        }
    }

    // MARK: Writing

    public struct Mention: Codable, Equatable, Identifiable, Sendable {
        public enum Target: Codable, Equatable, Sendable {
            case chat(Reference, title: String)
            /// Inside the folder of the chat, exactly as the disk has it.
            case path(String, isFolder: Bool)
        }

        public var id: UUID
        public var target: Target
        public var utf16Offset: Int

        public init(id: UUID = UUID(), target: Target, utf16Offset: Int) {
            self.id = id
            self.target = target
            self.utf16Offset = utf16Offset
        }
    }

    /// A copy that the service already has. Its bytes never go in a frame.
    public struct Attachment: Codable, Equatable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable { case image, document, audio, video, binary }

        public var id: UUID
        public var name: String
        public var mediaType: String
        public var sizeBytes: UInt64
        public var kind: Kind

        public init(id: UUID, name: String, mediaType: String, sizeBytes: UInt64, kind: Kind) {
            self.id = id
            self.name = name
            self.mediaType = mediaType
            self.sizeBytes = sizeBytes
            self.kind = kind
        }
    }

    /// What the person wrote. `id` is the one of the message once it is sent, and sending it again changes nothing.
    public struct Draft: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var text: String
        public var mentions: [Mention]
        public var attachments: [Attachment]

        public init(id: UUID = UUID(), text: String, mentions: [Mention] = [], attachments: [Attachment] = []) {
            self.id = id
            self.text = text
            self.mentions = mentions
            self.attachments = attachments
        }

        var isValid: Bool { mentions.count <= Limits.listItems && attachments.count <= Limits.listItems }
    }

    public struct DraftState: Codable, Equatable, Sendable {
        public var revision: UUID
        public var draft: Draft?

        public init(revision: UUID, draft: Draft?) {
            self.revision = revision
            self.draft = draft
        }
    }

    /// The message is on the disk of the service. It says nothing of the CLI, which the turn tells.
    public struct Receipt: Codable, Equatable, Sendable {
        public var messageID: UUID
        public var turnID: UUID
        /// It was already there, and nothing was done because of this request.
        public var isRepeated: Bool

        public init(messageID: UUID, turnID: UUID, isRepeated: Bool) {
            self.messageID = messageID
            self.turnID = turnID
            self.isRepeated = isRepeated
        }
    }

    // MARK: Conversation

    public struct Turn: Codable, Equatable, Identifiable, Sendable {
        public enum State: String, Codable, Sendable {
            case submitted, accepted, running, completed, interrupted, failed
            /// Nobody knows how it ended. It is never sent again by itself.
            case unknown
        }

        public enum Failure: String, Codable, Sendable {
            /// The window of the model is full. What the person wrote is in the draft again.
            case contextFull
            /// The account has nothing left to spend.
            case quota
            /// Another one, or one that the CLI did not tell apart.
            case limit
            case authentication, processExited, protocolViolation, other
        }

        public var id: UUID
        public var messageID: UUID
        public var state: State
        public var failure: Failure?
        public var startedAt: Date
        /// The person asked to stop, and the CLI has not confirmed it.
        public var isStopping: Bool

        public init(id: UUID, messageID: UUID, state: State, failure: Failure?, startedAt: Date, isStopping: Bool) {
            self.id = id
            self.messageID = messageID
            self.state = state
            self.failure = failure
            self.startedAt = startedAt
            self.isStopping = isStopping
        }
    }

    public struct Message: Codable, Equatable, Identifiable, Sendable {
        public enum Role: String, Codable, Sendable { case user, assistant, delegator }

        public var id: UUID
        public var turnID: UUID
        public var parentID: UUID?
        public var role: Role
        public var text: String
        public var mentions: [Mention]
        public var attachments: [Attachment]

        public init(
            id: UUID, turnID: UUID, parentID: UUID? = nil, role: Role, text: String, mentions: [Mention] = [], attachments: [Attachment] = []
        ) {
            self.id = id
            self.turnID = turnID
            self.parentID = parentID
            self.role = role
            self.text = text
            self.mentions = mentions
            self.attachments = attachments
        }
    }

    public struct Activity: Codable, Equatable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable { case thinking, command, fileEdit, search, tool, subagent }
        public enum State: String, Codable, Sendable { case pending, running, completed, failed, interrupted, unknown }

        public var id: UUID
        public var turnID: UUID
        public var parentID: UUID?
        public var kind: Kind
        public var state: State
        public var label: String?

        public init(id: UUID, turnID: UUID, parentID: UUID?, kind: Kind, state: State, label: String?) {
            self.id = id
            self.turnID = turnID
            self.parentID = parentID
            self.kind = kind
            self.state = state
            self.label = label
        }
    }

    /// A child of the same CLI, as far as it was observed.
    public struct Subagent: Codable, Equatable, Identifiable, Sendable {
        public enum State: String, Codable, Sendable { case unknown, pending, running, waiting, idle, completed, failed, stopped }

        public var id: UUID
        public var turnID: UUID
        public var parentID: UUID?
        public var name: String?
        public var task: String?
        public var result: String?
        public var model: String?
        public var isBackground: Bool?
        public var state: State
        public var isTranscriptIncomplete: Bool
        public var startedAt: Date?
        public var endedAt: Date?

        public init(
            id: UUID, turnID: UUID, parentID: UUID?, name: String?, task: String?, result: String?, model: String?,
            isBackground: Bool?, state: State, isTranscriptIncomplete: Bool, startedAt: Date?, endedAt: Date?
        ) {
            self.id = id
            self.turnID = turnID
            self.parentID = parentID
            self.name = name
            self.task = task
            self.result = result
            self.model = model
            self.isBackground = isBackground
            self.state = state
            self.isTranscriptIncomplete = isTranscriptIncomplete
            self.startedAt = startedAt
            self.endedAt = endedAt
        }
    }

    public struct Entry: Codable, Equatable, Sendable {
        public enum Item: Codable, Equatable, Sendable {
            case message(Message)
            case activity(Activity)
            case subagent(Subagent)
            /// The CLI has only a summary of what is before it. Everything is still here.
            case compaction(Compaction)
        }

        /// Its place in the saved conversation, which is what a mention reads up to. It is not the revision of the updates.
        public var sequence: UInt64
        public var changedAt: UInt64
        public var item: Item

        public init(sequence: UInt64, changedAt: UInt64, item: Item) {
            self.sequence = sequence
            self.changedAt = changedAt
            self.item = item
        }
    }

    public struct Page: Codable, Equatable, Sendable {
        /// The oldest first.
        public var entries: [Entry]
        /// The ones that these entries are of.
        public var turns: [Turn]
        /// There is more before the first one.
        public var hasMore: Bool
        /// The one of the chat when this was read.
        public var revision: UInt64

        public init(entries: [Entry], turns: [Turn], hasMore: Bool, revision: UInt64) {
            self.entries = entries
            self.turns = turns
            self.hasMore = hasMore
            self.revision = revision
        }
    }

    /// Text on its way. Nothing of it is saved until the whole message comes, as an entry with the same id.
    public struct LiveText: Codable, Equatable, Sendable {
        public var messageID: UUID
        public var turnID: UUID
        public var parentID: UUID?
        public var text: String
        /// Only the end is here.
        public var isCut: Bool

        public init(messageID: UUID, turnID: UUID, parentID: UUID?, text: String, isCut: Bool = false) {
            self.messageID = messageID
            self.turnID = turnID
            self.parentID = parentID
            self.text = text
            self.isCut = isCut
        }
    }

    // MARK: Context

    /// What the CLI said of the window of its model. Never a quota, nor what was spent so far.
    public struct ContextUsage: Codable, Equatable, Sendable {
        /// Tokens, as `total` and `threshold`.
        public var used: Int
        public var total: Int
        /// Where the CLI compacts by itself. `nil` when it is not known for sure.
        public var threshold: Int?
        public var readAt: Date

        public init(used: Int, total: Int, threshold: Int?, readAt: Date) {
            self.used = used
            self.total = total
            self.threshold = threshold
            self.readAt = readAt
        }
    }

    public struct Compaction: Codable, Equatable, Identifiable, Sendable {
        public enum Origin: String, Codable, Sendable { case manual, automatic, unknown }
        public enum State: String, Codable, Sendable {
            case running, completed, failed
            /// Nobody knows if it happened. It is never done again by itself.
            case unknown
        }

        /// The operation of the request, when the person asked for it.
        public var id: UUID
        /// `nil` between turns.
        public var turnID: UUID?
        public var origin: Origin
        public var state: State
        /// Tokens, when the CLI counted them.
        public var before: Int?
        public var after: Int?
        public var failure: Turn.Failure?
        /// Of this state.
        public var at: Date

        public init(id: UUID, turnID: UUID?, origin: Origin, state: State, before: Int?, after: Int?, failure: Turn.Failure?, at: Date) {
            self.id = id
            self.turnID = turnID
            self.origin = origin
            self.state = state
            self.before = before
            self.after = after
            self.failure = failure
            self.at = at
        }
    }

    /// A message that goes to the CLI once the compaction is confirmed. Before that it can come back to the field, and does so by
    /// itself when the compaction ends in any other way.
    public struct Waiting: Codable, Equatable, Sendable {
        /// Another one each time that something waits.
        public var revision: UUID
        public var message: Draft

        public init(revision: UUID, message: Draft) {
            self.revision = revision
            self.message = message
        }
    }

    public struct Context: Codable, Equatable, Sendable {
        /// `nil` without a measure of this session. Nothing takes its place.
        public var usage: ContextUsage?
        /// The one that is going on, or how the last one ended.
        public var compaction: Compaction?
        public var waiting: Waiting?
        /// False when the person chose to keep everything in this chat. `nil` when this CLI has no proven way to choose.
        public var autoCompact: Bool?

        public init(usage: ContextUsage? = nil, compaction: Compaction? = nil, waiting: Waiting? = nil, autoCompact: Bool? = nil) {
            self.usage = usage
            self.compaction = compaction
            self.waiting = waiting
            self.autoCompact = autoCompact
        }
    }

    // MARK: Questions

    public struct Question: Codable, Equatable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable { case command, fileEdit, access, tool, elicitation }

        public struct Option: Codable, Equatable, Identifiable, Sendable {
            public enum Kind: String, Codable, Sendable { case rejectOnce, rejectAlways, allowOnce, allowAlways, cancel }

            public var id: String
            public var label: String?
            public var kind: Kind

            public init(id: String, label: String?, kind: Kind) {
                self.id = id
                self.label = label
                self.kind = kind
            }
        }

        public enum Outcome: String, Codable, Sendable { case confirmed, cancelled, expired, unconfirmed }

        public var id: UUID
        public var turnID: UUID
        public var activityID: UUID?
        public var subagentID: UUID?
        public var kind: Kind
        public var toolName: String?
        public var command: String?
        public var changeSummary: String?
        public var workingDirectory: String?
        public var input: String?
        /// Something of what the CLI wants to do is not here.
        public var isIncomplete: Bool
        public var options: [Option]
        /// What the person chose, while the CLI has not confirmed it.
        public var answer: String?

        public init(
            id: UUID, turnID: UUID, activityID: UUID?, subagentID: UUID?, kind: Kind, toolName: String?, command: String?,
            changeSummary: String?, workingDirectory: String?, input: String?, isIncomplete: Bool, options: [Option], answer: String?
        ) {
            self.id = id
            self.turnID = turnID
            self.activityID = activityID
            self.subagentID = subagentID
            self.kind = kind
            self.toolName = toolName
            self.command = command
            self.changeSummary = changeSummary
            self.workingDirectory = workingDirectory
            self.input = input
            self.isIncomplete = isIncomplete
            self.options = options
            self.answer = answer
        }
    }

    // MARK: Accounts and choices

    public struct Selection: Codable, Equatable, Sendable {
        public var accountID: UUID
        /// Without one, the model that the CLI starts with.
        public var model: String?
        public var reasoning: Reasoning?
        public var permission: Permission

        public init(accountID: UUID, model: String? = nil, reasoning: Reasoning? = nil, permission: Permission = .ask) {
            self.accountID = accountID
            self.model = model
            self.reasoning = reasoning
            self.permission = permission
        }
    }

    public struct SelectionState: Codable, Equatable, Sendable {
        public enum Status: String, Codable, Sendable { case pending, applying, confirmed, uncertain, rejected }

        public var revision: UUID
        public var desired: Selection?
        /// What the CLI said of the connection that is open now.
        public var confirmedModel: String?
        public var confirmedPermission: Permission?
        public var status: Status

        public init(
            revision: UUID, desired: Selection?, confirmedModel: String? = nil, confirmedPermission: Permission? = nil, status: Status
        ) {
            self.revision = revision
            self.desired = desired
            self.confirmedModel = confirmedModel
            self.confirmedPermission = confirmedPermission
            self.status = status
        }
    }

    public enum AccountProblem: String, Codable, Sendable {
        case unknownAccount, disabled, unsupportedProfile, invalidProfile, notInstalled, incompatibleVersion, signedOut, policyBlocked
        case unknown, failed
    }

    public struct Model: Codable, Equatable, Identifiable, Sendable {
        public var id: String
        public var name: String
        public var reasoning: [Reasoning]

        public init(id: String, name: String, reasoning: [Reasoning]) {
            self.id = id
            self.name = name
            self.reasoning = reasoning
        }
    }

    public struct Catalog: Codable, Equatable, Sendable {
        /// `nil` when the CLI cannot tell. Then only its default can be chosen.
        public var models: [Model]?
        public var defaultModel: String?
        /// Only the ones with proof in this version.
        public var permissions: [Permission]
        /// The last good one, and why there is no newer one.
        public var staleBecause: AccountProblem?

        public init(models: [Model]?, defaultModel: String?, permissions: [Permission], staleBecause: AccountProblem? = nil) {
            self.models = models
            self.defaultModel = defaultModel
            self.permissions = permissions
            self.staleBecause = staleBecause
        }
    }

    public struct Account: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        public var provider: Provider
        /// The one the person gave. Nexo does not know whose account it is.
        public var name: String
        public var isEnabled: Bool
        /// The person lets Nexo show how much of it was used, where that has to be asked for.
        public var readsUsage: Bool

        public init(id: UUID, provider: Provider, name: String, isEnabled: Bool, readsUsage: Bool = false) {
            self.id = id
            self.provider = provider
            self.name = name
            self.isEnabled = isEnabled
            self.readsUsage = readsUsage
        }
    }

    public struct Favorite: Codable, Hashable, Sendable {
        public var accountID: UUID
        public var model: String

        public init(accountID: UUID, model: String) {
            self.accountID = accountID
            self.model = model
        }
    }

    /// What tells one state of the settings from another. Only the service knows what is in it.
    public struct SettingsRevision: Codable, Equatable, Sendable {
        public var source: String
        public var stamp: UUID?

        public init(source: String, stamp: UUID?) {
            self.source = source
            self.stamp = stamp
        }
    }

    public struct Accounts: Codable, Equatable, Sendable {
        public var revision: SettingsRevision
        public var accounts: [Account]
        public var favorites: [Favorite]
        public var defaultPermission: Permission
        /// The one that the change made or touched.
        public var changed: UUID?

        public init(
            revision: SettingsRevision, accounts: [Account], favorites: [Favorite], defaultPermission: Permission, changed: UUID? = nil
        ) {
            self.revision = revision
            self.accounts = accounts
            self.favorites = favorites
            self.defaultPermission = defaultPermission
            self.changed = changed
        }
    }

    public struct AccountChange: Codable, Equatable, Sendable {
        public enum Kind: Codable, Equatable, Sendable {
            case add(provider: Provider, name: String)
            case rename(UUID, name: String)
            case setEnabled(UUID, Bool)
            case remove(UUID)
            case favorite(Favorite, isOn: Bool)
            case defaultPermission(Permission, isConfirmed: Bool)
            /// Only Claude Code needs it. Its configuration, and the `statusLine` in it, stays as it is.
            case setUsageReading(UUID, Bool)
        }

        public var operation: UUID
        public var expecting: SettingsRevision
        public var kind: Kind

        public init(operation: UUID = UUID(), expecting: SettingsRevision, kind: Kind) {
            self.operation = operation
            self.expecting = expecting
            self.kind = kind
        }
    }

    // MARK: What a CLI tells

    /// How good an answer is.
    public enum Freshness: String, Codable, Sendable {
        case current
        /// It was true before. `problem` says why there is nothing newer.
        case stale
        case unavailable
    }

    public enum DiscoveryProblem: String, Codable, Sendable {
        /// This version, or this kind of account, does not tell it.
        case unsupported
        /// The person has to let it first, with `setUsageReading`.
        case notAllowed
        /// The CLI only tells it with the next answer of a chat.
        case notReadYet
        case signedOut
        /// The CLI did not end well, took too long or said something that nobody understands.
        case failed
        case notInstalled
        case incompatibleVersion
        case accountUnavailable
    }

    public struct UsageWindow: Codable, Equatable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable { case fiveHours, week, other }

        public var id: String
        /// The models that it is of, when the CLI tells them apart.
        public var group: String?
        public var kind: Kind
        public var minutes: Int?
        /// From 0 to 100.
        public var usedPercent: Double
        public var resetsAt: Date?
        public var readAt: Date

        public init(id: String, group: String?, kind: Kind, minutes: Int?, usedPercent: Double, resetsAt: Date?, readAt: Date) {
            self.id = id
            self.group = group
            self.kind = kind
            self.minutes = minutes
            self.usedPercent = usedPercent
            self.resetsAt = resetsAt
            self.readAt = readAt
        }
    }

    /// As the CLI says it. Nexo adds nothing up.
    public struct AccountUsage: Codable, Equatable, Sendable {
        public var account: UUID
        public var freshness: Freshness
        public var problem: DiscoveryProblem?
        public var windows: [UsageWindow]

        public init(account: UUID, freshness: Freshness, problem: DiscoveryProblem? = nil, windows: [UsageWindow] = []) {
            self.account = account
            self.freshness = freshness
            self.problem = problem
            self.windows = windows
        }
    }

    public struct Skill: Codable, Equatable, Identifiable, Sendable {
        public enum Kind: String, Codable, Sendable { case skill, command }
        public enum Source: String, Codable, Sendable { case project, personal, system, other }

        public var name: String
        public var title: String?
        public var description: String
        public var argumentHint: String?
        public var kind: Kind
        public var source: Source
        public var isEnabled: Bool
        /// What goes in the message to use it.
        public var invocation: String
        public var id: String { invocation }

        public init(
            name: String, title: String? = nil, description: String = "", argumentHint: String? = nil, kind: Kind, source: Source,
            isEnabled: Bool = true, invocation: String
        ) {
            self.name = name
            self.title = title
            self.description = description
            self.argumentHint = argumentHint
            self.kind = kind
            self.source = source
            self.isEnabled = isEnabled
            self.invocation = invocation
        }
    }

    public struct Skills: Codable, Equatable, Sendable {
        public var freshness: Freshness
        public var problem: DiscoveryProblem?
        public var skills: [Skill]
        /// The CLI has more than these.
        public var isIncomplete: Bool
        public var readAt: Date?

        public init(
            freshness: Freshness, problem: DiscoveryProblem? = nil, skills: [Skill] = [], isIncomplete: Bool = false, readAt: Date? = nil
        ) {
            self.freshness = freshness
            self.problem = problem
            self.skills = skills
            self.isIncomplete = isIncomplete
            self.readAt = readAt
        }
    }

    // MARK: MCP servers

    /// One that the person added. It has the names of the variables that it needs, and never what is in them.
    public struct MCPServer: Codable, Equatable, Identifiable, Sendable {
        public enum Transport: Codable, Equatable, Sendable {
            case stdio(program: String, arguments: [String])
            case http(url: String, headers: [Header])
            case sse(url: String, headers: [Header])
        }

        public struct Header: Codable, Equatable, Sendable {
            public var name: String
            /// `${NAME}`, alone or after how to sign in, as in `Bearer ${NAME}`.
            public var value: String

            public init(name: String, value: String) {
                self.name = name
                self.value = value
            }

            fileprivate var isReference: Bool { value.wholeMatch(of: /(?:(?:Bearer|Basic|Token) )?\$\{[A-Za-z_][A-Za-z0-9_]*\}/) != nil }
        }

        public var id: UUID
        public var name: String
        /// `nil` for every project.
        public var project: UUID?
        public var transport: Transport
        /// Only names.
        public var variables: [String]
        public var providers: [Provider]
        public var isEnabled: Bool

        public init(
            id: UUID = UUID(), name: String, project: UUID? = nil, transport: Transport, variables: [String] = [], providers: [Provider],
            isEnabled: Bool
        ) {
            self.id = id
            self.name = name
            self.project = project
            self.transport = transport
            self.variables = variables
            self.providers = providers
            self.isEnabled = isEnabled
        }

        /// Whoever wrote a password in the place of the name of a variable hears it before it goes anywhere.
        fileprivate var isValid: Bool {
            func isShort(_ text: String) -> Bool { !text.isEmpty && text.utf8.count <= Limits.identifierBytes }
            guard isShort(name), variables.count <= Limits.variablesPerServer, providers.count <= 8,
                  variables.allSatisfy({ isShort($0) && $0.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil }) else { return false }
            switch transport {
            case .stdio(let program, let arguments):
                return !program.isEmpty && program.utf8.count <= Limits.pathBytes && arguments.count <= Limits.argumentsPerServer
                    && arguments.allSatisfy { $0.utf8.count <= Limits.argumentBytes }
            case .http(let url, let headers), .sse(let url, let headers):
                guard let parts = URLComponents(string: url) else { return false }
                return url.utf8.count <= Limits.pathBytes && parts.user == nil && parts.password == nil && headers.count <= Limits.listItems
                    && headers.allSatisfy { isShort($0.name) && $0.value.utf8.count <= Limits.identifierBytes && $0.isReference }
            }
        }
    }

    public enum MCPProblem: String, Codable, Sendable {
        /// The CLI of the chat has no way to take it without a value in the open.
        case unsupported
        /// Nobody saw this version take one of these.
        case unproven
        case missingVariable
        /// It is one that changes the CLI or the account.
        case reservedVariable
        /// This CLI only takes a program by its whole path.
        case programPath
        /// The configuration of the CLI has another one with this name.
        case nameTaken
    }

    /// The servers of one chat, out of the ones that are on and valid in it.
    public struct ChatServers: Codable, Equatable, Sendable {
        public struct Use: Codable, Equatable, Sendable {
            public var server: UUID
            /// What the person chose in this chat.
            public var isOn: Bool
            /// It is on, and the next session does not have it.
            public var problem: MCPProblem?

            public init(server: UUID, isOn: Bool, problem: MCPProblem? = nil) {
                self.server = server
                self.isOn = isOn
                self.problem = problem
            }
        }

        public var revision: UUID
        public var uses: [Use]

        public init(revision: UUID, uses: [Use]) {
            self.revision = revision
            self.uses = uses
        }
    }

    public struct MCPSettings: Codable, Equatable, Sendable {
        public var revision: SettingsRevision
        public var servers: [MCPServer]
        /// Of the chat that the request named.
        public var chat: ChatServers?

        public init(revision: SettingsRevision, servers: [MCPServer], chat: ChatServers? = nil) {
            self.revision = revision
            self.servers = servers
            self.chat = chat
        }
    }

    /// Nothing that is running changes: it is for the next session of a CLI.
    public enum MCPChange: Codable, Equatable, Sendable {
        public enum Kind: Codable, Equatable, Sendable {
            /// The one with this id becomes this one, or is added.
            case save(MCPServer)
            case setEnabled(UUID, Bool)
            case remove(UUID)
        }

        /// Of the list of the person, for every chat.
        case list(Kind, operation: UUID, expecting: SettingsRevision)
        /// Only in the chat of the request.
        case chat(server: UUID, isOn: Bool, expecting: UUID)
    }

    // MARK: State

    public struct Capabilities: Codable, Equatable, Sendable {
        /// The CLI confirms a stop by itself. Without it, stopping ends its process and the turn stays unknown.
        public var confirmsInterruption: Bool
        public var answersQuestions: Bool
        public var permissions: [Permission]
        public var choosesModel: Bool
        public var choosesReasoning: Bool
        public var takesAttachments: Bool
        public var readsContext: Bool
        /// `chatCompact` works.
        public var compacts: Bool
        /// `chatSetAutoCompact` works.
        public var choosesAutoCompact: Bool
        /// `chatAccountUsage` has something to tell.
        public var readsUsage: Bool
        /// The same, of `chatSkills`.
        public var listsSkills: Bool
        /// The CLI takes some kind of MCP server from Nexo.
        public var takesServers: Bool
        /// The CLI publishes artifacts by itself.
        public var publishesArtifacts: Bool

        public init(
            confirmsInterruption: Bool = false, answersQuestions: Bool = false, permissions: [Permission] = [], choosesModel: Bool = false,
            choosesReasoning: Bool = false, takesAttachments: Bool = false, readsContext: Bool = false, compacts: Bool = false,
            choosesAutoCompact: Bool = false, readsUsage: Bool = false, listsSkills: Bool = false, takesServers: Bool = false,
            publishesArtifacts: Bool = false
        ) {
            self.confirmsInterruption = confirmsInterruption
            self.answersQuestions = answersQuestions
            self.permissions = permissions
            self.choosesModel = choosesModel
            self.choosesReasoning = choosesReasoning
            self.takesAttachments = takesAttachments
            self.readsContext = readsContext
            self.compacts = compacts
            self.choosesAutoCompact = choosesAutoCompact
            self.readsUsage = readsUsage
            self.listsSkills = listsSkills
            self.takesServers = takesServers
            self.publishesArtifacts = publishesArtifacts
        }
    }

    public enum Connection: String, Codable, Sendable { case closed, opening, ready }

    /// What the CLI will know of the conversation when it gets the next message.
    public enum Continuity: String, Codable, Sendable {
        /// Nothing was said yet.
        case new
        case resumable
        /// There is a conversation here that the CLI will not know of.
        case lost
    }

    public struct Recovery: Codable, Equatable, Sendable {
        /// Something came from the copy of before the last write.
        public var usedPrevious: Bool
        public var lostTurns: Int

        public init(usedPrevious: Bool, lostTurns: Int) {
            self.usedPrevious = usedPrevious
            self.lostTurns = lostTurns
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        /// Another one in each life of the service. Revisions of different ones say nothing of each other.
        public var epoch: UUID
        /// The updates after this one come next, and the ones up to it are already here.
        public var revision: UInt64
        public var summary: Summary
        /// The end of the conversation. `chatPage` has what is before.
        public var page: Page
        /// The last one.
        public var turn: Turn?
        public var live: [LiveText]
        public var questions: [Question]
        public var draft: DraftState
        public var selection: SelectionState
        public var capabilities: Capabilities
        public var connection: Connection
        public var continuity: Continuity
        /// What happened cannot be saved. Nothing new is sent until it is.
        public var isStorageFailing: Bool
        public var recovery: Recovery?
        public var context: Context

        public init(
            epoch: UUID, revision: UInt64, summary: Summary, page: Page, turn: Turn?, live: [LiveText], questions: [Question],
            draft: DraftState, selection: SelectionState, capabilities: Capabilities, connection: Connection, continuity: Continuity,
            isStorageFailing: Bool, recovery: Recovery?, context: Context = Context()
        ) {
            self.epoch = epoch
            self.revision = revision
            self.summary = summary
            self.page = page
            self.turn = turn
            self.live = live
            self.questions = questions
            self.draft = draft
            self.selection = selection
            self.capabilities = capabilities
            self.connection = connection
            self.continuity = continuity
            self.isStorageFailing = isStorageFailing
            self.recovery = recovery
            self.context = context
        }
    }

    public struct Update: Codable, Equatable, Sendable {
        public enum Change: Codable, Equatable, Sendable {
            /// This window fell behind, and gets nothing more of this chat until it asks for it again with `chatAttach`.
            case resync
            case summary(Summary)
            case turn(Turn)
            /// Takes the place of the one with the same item, and of the message `replacing`.
            case entry(Entry, replacing: UUID?)
            /// Goes after what there is of this message.
            case text(LiveText)
            case question(Question)
            case questionSettled(UUID, Question.Outcome)
            case selection(SelectionState)
            case capabilities(Capabilities)
            case connection(Connection, Continuity)
            /// Another window may have written it.
            case draft(revision: UUID)
            case storage(isFailing: Bool)
            /// All of it, each time. A compaction that the CLI confirmed also comes as an entry.
            case context(Context)
        }

        public var chat: UUID
        public var epoch: UUID
        /// One more than the one before, unless something was lost.
        public var revision: UInt64
        public var change: Change

        public init(chat: UUID, epoch: UUID, revision: UInt64, change: Change) {
            self.chat = chat
            self.epoch = epoch
            self.revision = revision
            self.change = change
        }
    }

    /// What is left of a chat that the person deleted. It is out of the list and does not come back, whatever this says.
    public struct Deletion: Codable, Equatable, Sendable {
        /// Of the conversation in the CLI itself. Nexo never deletes inside its folder.
        public enum Session: String, Codable, Sendable {
            /// The CLI never had one.
            case none
            /// It stays in the history of the CLI, which has no proven way to delete it. Also when nothing here says if there is one.
            case kept
            /// The same, and another chat uses it.
            case shared
        }

        /// False when the disk kept something, which goes away the next time the service starts.
        public var isComplete: Bool
        public var session: Session

        public init(isComplete: Bool, session: Session) {
            self.isComplete = isComplete
            self.session = session
        }
    }

    /// Why nothing was done. Only a code, as in `NexoError`.
    public enum Refusal: String, Error, Codable, Sendable {
        case invalid
        case unknownChat
        case unknownTurn
        case unknownQuestion
        /// The files of the chat say nothing to this Nexo.
        case damaged
        case unreadable
        case newerVersion
        /// The project, its folder or the worktree is not what the chat was made in.
        case placeUnavailable
        case accountRequired
        case accountUnavailable
        /// The CLI is not here, or nothing proves that this version can be used.
        case providerUnavailable
        case unsupported
        case confirmationRequired
        /// Another request for this chat is not over.
        case busy
        case turnActive
        /// It was told to stop, and nobody could tell that it did. The chat stays.
        case stopUnconfirmed
        case outdated
        /// The same id was used for something else.
        case conflict
        case alreadySent
        case mentionUnavailable
        case attachmentUnsupported
        case fileUnavailable
        case fileTooLarge
        case noRoom
        case tooLarge
        case limitExceeded
        case storageFailed
        case nothingToResume
        case connectionFailed
        /// An MCP server that is on in the chat cannot start as it is. `chatMCPSettings` says which.
        case serverUnavailable
        case serviceUnavailable
    }
}

/// Each one answers a `ChatReply`. Whoever asks waits for one answer before asking for what depends on it.
public enum ChatRequest: Equatable, Sendable {
    case list(project: UUID?, after: UUID?)
    /// Repeating the same id answers the chat that already exists.
    case open(id: UUID, place: ChatDTO.Place, provider: ChatDTO.Provider)
    /// Answers the state of now, and from there on the updates come.
    case attach(ChatDTO.Reference)
    /// What is before an entry. With a `parent`, of the conversation of that subagent.
    case page(ChatDTO.Reference, before: UInt64?, limit: Int, parent: UUID?)
    /// The chat goes on.
    case detach(ChatDTO.Reference)
    case saveDraft(ChatDTO.Reference, ChatDTO.Draft?, expecting: UUID)
    case send(ChatDTO.Reference, ChatDTO.Draft)
    case interrupt(ChatDTO.Reference, turn: UUID)
    /// Opens the session of the CLI again. Sends nothing.
    case resume(ChatDTO.Reference)
    case permissionReply(ChatDTO.Reference, turn: UUID, question: UUID, option: String)
    case select(ChatDTO.Reference, ChatDTO.Selection, operation: UUID, expecting: UUID, isFullAccessConfirmed: Bool)
    case catalog(account: UUID, refresh: Bool)
    case accounts(ChatDTO.AccountChange?)
    /// The service makes a copy of the file that the person chose.
    case attachFile(ChatDTO.Reference, path: String, mediaType: String)
    case rename(ChatDTO.Reference, title: String)
    /// Out of the list of every day, or back to it. One that is active is refused with `confirmationRequired`, and with `isConfirmed`
    /// it stops first.
    case archive(ChatDTO.Reference, isArchived: Bool, isConfirmed: Bool)
    /// The conversation with everything that Nexo keeps of it, and never a worktree or a file of the project. One that is active is
    /// as in `archive`. Repeating it answers the same.
    case delete(ChatDTO.Reference, isConfirmed: Bool)
    /// How full the window of the model is and what goes on with it. Also for whoever lost the answer of one of the next ones.
    case context(ChatDTO.Reference)
    /// Repeating the same operation never compacts again, and answers how it is.
    case compact(ChatDTO.Reference, operation: UUID)
    /// Only in the processes that Nexo opens for this chat. The configuration of the CLI stays as the person left it.
    case setAutoCompact(ChatDTO.Reference, isOn: Bool)
    /// Brings the message back to the draft. Refused with `alreadySent` once it is on its way to the CLI.
    case cancelWaiting(ChatDTO.Reference, message: UUID, expecting: UUID)
    /// How much of the account was used. It spends nothing of it.
    case accountUsage(UUID, refresh: Bool)
    /// What the CLI takes in the folder of the chat.
    case skills(ChatDTO.Reference, refresh: Bool)
    /// Without a change, how it is. With a chat, also what that chat uses.
    case mcpSettings(ChatDTO.Reference?, ChatDTO.MCPChange?)

    /// What can be told without the chat. The service looks at it too.
    public var isValid: Bool {
        func isIdentifier(_ text: String) -> Bool { !text.isEmpty && text.utf8.count <= ChatDTO.Limits.identifierBytes }
        switch self {
        case .list, .attach, .detach, .interrupt, .resume, .catalog, .accounts, .archive, .delete, .context, .compact, .setAutoCompact,
             .cancelWaiting, .accountUsage, .skills: return true
        case .mcpSettings(let chat, .chat?): return chat != nil
        case .mcpSettings(_, .list(.save(let server), _, _)?): return server.isValid
        case .mcpSettings: return true
        case .open(_, let place, _):
            if case .project(_, let worktree?) = place { return isIdentifier(worktree) }
            return true
        case .page(_, _, let limit, _): return (1...ChatDTO.Limits.pageEntries).contains(limit)
        case .saveDraft(_, let draft, _): return draft?.isValid ?? true
        case .send(_, let draft): return draft.isValid
        case .permissionReply(_, _, _, let option): return isIdentifier(option)
        case .select(_, let selection, _, _, _): return selection.model.map(isIdentifier) ?? true
        case .attachFile(_, let path, let mediaType):
            return path.hasPrefix("/") && path.utf8.count <= ChatDTO.Limits.pathBytes && !path.utf8.contains(0) && isIdentifier(mediaType)
        case .rename(_, let title): return title.utf8.count <= ChatDTO.Limits.titleBytes
        }
    }
}

public enum ChatReply: Equatable, Sendable {
    case list(ChatDTO.List)
    case chat(ChatDTO.Summary)
    case snapshot(ChatDTO.Snapshot)
    case page(ChatDTO.Page)
    case draftSaved(revision: UUID)
    case sent(ChatDTO.Receipt)
    /// The answer is on its way to the CLI, or already had this outcome.
    case answered(ChatDTO.Question.Outcome?)
    case selection(ChatDTO.SelectionState)
    case catalog(ChatDTO.Catalog)
    case catalogUnavailable(ChatDTO.AccountProblem)
    case accounts(ChatDTO.Accounts)
    case attached(ChatDTO.Attachment)
    case deleted(ChatDTO.Deletion)
    case context(ChatDTO.Context)
    /// The message is on the disk of the service, and waits for the compaction that is going on. Only one may.
    case waiting(ChatDTO.Waiting)
    case accountUsage(ChatDTO.AccountUsage)
    case skills(ChatDTO.Skills)
    case mcpSettings(ChatDTO.MCPSettings)
    case done
    case refused(ChatDTO.Refusal)
}

// As in `Request`, the names on the wire do not depend on what the compiler generates.

extension ChatRequest: Codable {
    static let names: Set<String> = [
        "chatList", "chatOpen", "chatAttach", "chatPage", "chatDetach", "chatSaveDraft", "chatSend", "chatInterrupt", "chatResume",
        "chatPermissionReply", "chatSelect", "chatCatalog", "chatAccounts", "chatAttachFile", "chatRename", "chatArchive", "chatDelete",
        "chatContext", "chatCompact", "chatSetAutoCompact", "chatCancelWaiting", "chatAccountUsage", "chatSkills", "chatMCPSettings",
    ]

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        let name = try container.onlyName()
        guard Self.names.contains(name) else { throw NexoError.unknownRequest }
        let payload = try container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        func value<Value: Decodable>(_ key: String) throws -> Value { try payload.decode(Value.self, forKey: Key(key)) }
        func optional<Value: Decodable>(_ key: String) throws -> Value? { try payload.decodeIfPresent(Value.self, forKey: Key(key)) }
        switch name {
        case "chatList": self = .list(project: try optional("project"), after: try optional("after"))
        case "chatOpen": self = .open(id: try value("id"), place: try value("place"), provider: try value("provider"))
        case "chatAttach": self = .attach(try value("chat"))
        case "chatPage":
            self = .page(
                try value("chat"), before: try optional("before"), limit: try value("limit"), parent: try optional("parent")
            )
        case "chatDetach": self = .detach(try value("chat"))
        case "chatSaveDraft": self = .saveDraft(try value("chat"), try optional("draft"), expecting: try value("expecting"))
        case "chatSend": self = .send(try value("chat"), try value("message"))
        case "chatInterrupt": self = .interrupt(try value("chat"), turn: try value("turn"))
        case "chatResume": self = .resume(try value("chat"))
        case "chatPermissionReply":
            self = .permissionReply(
                try value("chat"), turn: try value("turn"), question: try value("question"), option: try value("option")
            )
        case "chatSelect":
            self = .select(
                try value("chat"), try value("selection"), operation: try value("operation"), expecting: try value("expecting"),
                isFullAccessConfirmed: try value("isFullAccessConfirmed")
            )
        case "chatCatalog": self = .catalog(account: try value("account"), refresh: try value("refresh"))
        case "chatAccounts": self = .accounts(try optional("change"))
        case "chatAttachFile":
            self = .attachFile(try value("chat"), path: try value("path"), mediaType: try value("mediaType"))
        case "chatRename": self = .rename(try value("chat"), title: try value("title"))
        case "chatArchive":
            self = .archive(try value("chat"), isArchived: try value("isArchived"), isConfirmed: try value("isConfirmed"))
        case "chatDelete": self = .delete(try value("chat"), isConfirmed: try value("isConfirmed"))
        case "chatContext": self = .context(try value("chat"))
        case "chatCompact": self = .compact(try value("chat"), operation: try value("operation"))
        case "chatSetAutoCompact": self = .setAutoCompact(try value("chat"), isOn: try value("isOn"))
        case "chatCancelWaiting":
            self = .cancelWaiting(try value("chat"), message: try value("message"), expecting: try value("expecting"))
        case "chatAccountUsage": self = .accountUsage(try value("account"), refresh: try value("refresh"))
        case "chatSkills": self = .skills(try value("chat"), refresh: try value("refresh"))
        case "chatMCPSettings": self = .mcpSettings(try optional("chat"), try optional("change"))
        default: throw NexoError.unknownRequest
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        func payload(_ name: String) -> KeyedEncodingContainer<Key> {
            container.nestedContainer(keyedBy: Key.self, forKey: Key(name))
        }
        switch self {
        case .list(let project, let after):
            var payload = payload("chatList")
            try payload.encodeIfPresent(project, forKey: Key("project"))
            try payload.encodeIfPresent(after, forKey: Key("after"))
        case .open(let id, let place, let provider):
            var payload = payload("chatOpen")
            try payload.encode(id, forKey: Key("id"))
            try payload.encode(place, forKey: Key("place"))
            try payload.encode(provider, forKey: Key("provider"))
        case .attach(let chat):
            var payload = payload("chatAttach")
            try payload.encode(chat, forKey: Key("chat"))
        case .page(let chat, let before, let limit, let parent):
            var payload = payload("chatPage")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encodeIfPresent(before, forKey: Key("before"))
            try payload.encode(limit, forKey: Key("limit"))
            try payload.encodeIfPresent(parent, forKey: Key("parent"))
        case .detach(let chat):
            var payload = payload("chatDetach")
            try payload.encode(chat, forKey: Key("chat"))
        case .saveDraft(let chat, let draft, let expecting):
            var payload = payload("chatSaveDraft")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encodeIfPresent(draft, forKey: Key("draft"))
            try payload.encode(expecting, forKey: Key("expecting"))
        case .send(let chat, let message):
            var payload = payload("chatSend")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(message, forKey: Key("message"))
        case .interrupt(let chat, let turn):
            var payload = payload("chatInterrupt")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(turn, forKey: Key("turn"))
        case .resume(let chat):
            var payload = payload("chatResume")
            try payload.encode(chat, forKey: Key("chat"))
        case .permissionReply(let chat, let turn, let question, let option):
            var payload = payload("chatPermissionReply")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(turn, forKey: Key("turn"))
            try payload.encode(question, forKey: Key("question"))
            try payload.encode(option, forKey: Key("option"))
        case .select(let chat, let selection, let operation, let expecting, let isFullAccessConfirmed):
            var payload = payload("chatSelect")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(selection, forKey: Key("selection"))
            try payload.encode(operation, forKey: Key("operation"))
            try payload.encode(expecting, forKey: Key("expecting"))
            try payload.encode(isFullAccessConfirmed, forKey: Key("isFullAccessConfirmed"))
        case .catalog(let account, let refresh):
            var payload = payload("chatCatalog")
            try payload.encode(account, forKey: Key("account"))
            try payload.encode(refresh, forKey: Key("refresh"))
        case .accounts(let change):
            var payload = payload("chatAccounts")
            try payload.encodeIfPresent(change, forKey: Key("change"))
        case .attachFile(let chat, let path, let mediaType):
            var payload = payload("chatAttachFile")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(path, forKey: Key("path"))
            try payload.encode(mediaType, forKey: Key("mediaType"))
        case .rename(let chat, let title):
            var payload = payload("chatRename")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(title, forKey: Key("title"))
        case .archive(let chat, let isArchived, let isConfirmed):
            var payload = payload("chatArchive")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(isArchived, forKey: Key("isArchived"))
            try payload.encode(isConfirmed, forKey: Key("isConfirmed"))
        case .delete(let chat, let isConfirmed):
            var payload = payload("chatDelete")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(isConfirmed, forKey: Key("isConfirmed"))
        case .context(let chat):
            var payload = payload("chatContext")
            try payload.encode(chat, forKey: Key("chat"))
        case .compact(let chat, let operation):
            var payload = payload("chatCompact")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(operation, forKey: Key("operation"))
        case .setAutoCompact(let chat, let isOn):
            var payload = payload("chatSetAutoCompact")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(isOn, forKey: Key("isOn"))
        case .cancelWaiting(let chat, let message, let expecting):
            var payload = payload("chatCancelWaiting")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(message, forKey: Key("message"))
            try payload.encode(expecting, forKey: Key("expecting"))
        case .accountUsage(let account, let refresh):
            var payload = payload("chatAccountUsage")
            try payload.encode(account, forKey: Key("account"))
            try payload.encode(refresh, forKey: Key("refresh"))
        case .skills(let chat, let refresh):
            var payload = payload("chatSkills")
            try payload.encode(chat, forKey: Key("chat"))
            try payload.encode(refresh, forKey: Key("refresh"))
        case .mcpSettings(let chat, let change):
            var payload = payload("chatMCPSettings")
            try payload.encodeIfPresent(chat, forKey: Key("chat"))
            try payload.encodeIfPresent(change, forKey: Key("change"))
        }
    }
}

extension ChatReply: Codable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        guard container.allKeys.count == 1, let key = container.allKeys.first else { throw NexoError.invalidResponse }
        func value<Value: Decodable>() throws -> Value { try container.decode(Value.self, forKey: key) }
        func optional<Value: Decodable>() throws -> Value? { try container.decodeIfPresent(Value.self, forKey: key) }
        switch key.stringValue {
        case "chatList": self = .list(try value())
        case "chatSummary": self = .chat(try value())
        case "chatSnapshot": self = .snapshot(try value())
        case "chatPage": self = .page(try value())
        case "draftSaved": self = .draftSaved(revision: try value())
        case "sent": self = .sent(try value())
        case "answered": self = .answered(try optional())
        case "selection": self = .selection(try value())
        case "catalog": self = .catalog(try value())
        case "catalogUnavailable": self = .catalogUnavailable(try value())
        case "accounts": self = .accounts(try value())
        case "attached": self = .attached(try value())
        case "deleted": self = .deleted(try value())
        case "context": self = .context(try value())
        case "waiting": self = .waiting(try value())
        case "accountUsage": self = .accountUsage(try value())
        case "skills": self = .skills(try value())
        case "mcpSettings": self = .mcpSettings(try value())
        case "done": self = .done
        case "refused": self = .refused(try value())
        default: throw NexoError.invalidResponse
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        switch self {
        case .list(let list): try container.encode(list, forKey: Key("chatList"))
        case .chat(let summary): try container.encode(summary, forKey: Key("chatSummary"))
        case .snapshot(let snapshot): try container.encode(snapshot, forKey: Key("chatSnapshot"))
        case .page(let page): try container.encode(page, forKey: Key("chatPage"))
        case .draftSaved(let revision): try container.encode(revision, forKey: Key("draftSaved"))
        case .sent(let receipt): try container.encode(receipt, forKey: Key("sent"))
        case .answered(let outcome?): try container.encode(outcome, forKey: Key("answered"))
        case .answered(nil): try container.encodeNil(forKey: Key("answered"))
        case .selection(let state): try container.encode(state, forKey: Key("selection"))
        case .catalog(let catalog): try container.encode(catalog, forKey: Key("catalog"))
        case .catalogUnavailable(let problem): try container.encode(problem, forKey: Key("catalogUnavailable"))
        case .accounts(let accounts): try container.encode(accounts, forKey: Key("accounts"))
        case .attached(let attachment): try container.encode(attachment, forKey: Key("attached"))
        case .deleted(let deletion): try container.encode(deletion, forKey: Key("deleted"))
        case .context(let context): try container.encode(context, forKey: Key("context"))
        case .waiting(let waiting): try container.encode(waiting, forKey: Key("waiting"))
        case .accountUsage(let usage): try container.encode(usage, forKey: Key("accountUsage"))
        case .skills(let skills): try container.encode(skills, forKey: Key("skills"))
        case .mcpSettings(let settings): try container.encode(settings, forKey: Key("mcpSettings"))
        case .done: try container.encode(Done(), forKey: Key("done"))
        case .refused(let refusal): try container.encode(refusal, forKey: Key("refused"))
        }
    }
}
