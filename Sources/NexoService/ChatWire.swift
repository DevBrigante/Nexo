import Foundation
import NexoChat
import NexoChatStorage
import NexoProtocol

// Between what the service keeps and what the window sees. Nothing of a session, a folder of an account or an error of the disk
// has a place on the other side.

extension ChatProvider {
    init(_ provider: ChatDTO.Provider) {
        self = switch provider {
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }

    var dto: ChatDTO.Provider {
        switch self {
        case .claudeCode: .claudeCode
        case .codex: .codex
        case .antigravity: .antigravity
        }
    }
}

extension ChatPermissionMode {
    init(_ permission: ChatDTO.Permission) {
        self = switch permission {
        case .ask: .ask
        case .acceptEdits: .acceptEdits
        case .fullAccess: .fullAccess
        }
    }

    var dto: ChatDTO.Permission {
        switch self {
        case .ask: .ask
        case .acceptEdits: .acceptEdits
        case .fullAccess: .fullAccess
        }
    }
}

extension Set<ChatPermissionMode> {
    /// The one that asks the most first.
    var dto: [ChatDTO.Permission] { [ChatPermissionMode.ask, .acceptEdits, .fullAccess].filter(contains).map(\.dto) }
}

extension ChatReasoningLevel {
    init(_ reasoning: ChatDTO.Reasoning) {
        self = switch reasoning {
        case .low: .low
        case .medium: .medium
        case .high: .high
        case .extra: .extra
        }
    }

    var dto: ChatDTO.Reasoning {
        switch self {
        case .low: .low
        case .medium: .medium
        case .high: .high
        case .extra: .extra
        }
    }
}

/// Which chat, and where it is kept.
struct ChatKey: Hashable, Sendable {
    let id: UUID
    let workspace: UUID

    init(id: UUID, workspace: UUID) {
        self.id = id
        self.workspace = workspace
    }

    init(_ reference: ChatDTO.Reference) {
        self.init(id: reference.id, workspace: reference.project ?? ChatPlaces.noProject)
    }

    var dto: ChatDTO.Reference {
        ChatDTO.Reference(id: id, project: workspace == ChatPlaces.noProject ? nil : workspace)
    }
}

extension ChatRecord {
    var key: ChatKey { ChatKey(id: id, workspace: workspaceID) }

    func summary(isActive: Bool) -> ChatDTO.Summary {
        ChatDTO.Summary(
            chat: key.dto, provider: provider.dto, title: title, isTitleManual: isTitleManual, createdAt: createdAt,
            updatedAt: updatedAt, isActive: isActive, isArchived: isArchived
        )
    }
}

// MARK: Messages

extension ChatAttachment {
    init?(_ attachment: ChatDTO.Attachment) {
        guard let kind = Kind(rawValue: attachment.kind.rawValue) else { return nil }
        self.init(
            id: attachment.id, name: attachment.name, mediaType: attachment.mediaType, sizeBytes: attachment.sizeBytes, kind: kind
        )
        guard isValid else { return nil }
    }

    var dto: ChatDTO.Attachment {
        ChatDTO.Attachment(
            id: id, name: name, mediaType: mediaType, sizeBytes: sizeBytes, kind: .init(rawValue: kind.rawValue) ?? .binary
        )
    }
}

extension ChatDraft {
    /// `nil` when it has something that no window of Nexo writes.
    init?(_ draft: ChatDTO.Draft, chat: UUID, at date: Date) {
        var mentions: [Mention] = []
        for mention in draft.mentions {
            let target: Mention.Target
            switch mention.target {
            case .chat(let chat, let title):
                target = .chat(Mention.Chat(
                    targetChatID: chat.id, targetWorkspaceID: ChatKey(chat).workspace, snapshotTitle: title
                ))
            case .path(let path, let isFolder):
                guard let path = try? ChatPath(path, kind: isFolder ? .folder : .file) else { return nil }
                target = .path(path)
            }
            mentions.append(Mention(id: mention.id, target: target, utf16Offset: mention.utf16Offset))
        }
        let attachments = draft.attachments.compactMap(ChatAttachment.init)
        guard attachments.count == draft.attachments.count else { return nil }
        self.init(id: draft.id, chatID: chat, text: draft.text, mentions: mentions, attachments: attachments, updatedAt: date)
    }

    var dto: ChatDTO.Draft {
        ChatDTO.Draft(id: id, text: text, mentions: mentions.map { mention in
            let target: ChatDTO.Mention.Target = switch mention.target {
            case .chat(let chat):
                .chat(ChatKey(id: chat.targetChatID, workspace: chat.targetWorkspaceID).dto, title: chat.snapshotTitle)
            case .path(let path): .path(path.path, isFolder: path.kind == .folder)
            }
            return ChatDTO.Mention(id: mention.id, target: target, utf16Offset: mention.utf16Offset)
        }, attachments: attachments.map(\.dto))
    }
}

extension ChatMessage {
    var dto: ChatDTO.Message {
        let role: ChatDTO.Message.Role = switch self.role {
        case .user: .user
        case .assistant: .assistant
        case .delegator: .delegator
        }
        return ChatDTO.Message(
            id: id, turnID: turnID, parentID: parentActivityID, role: role, text: text, mentions: mentions.map { mention in
                let target: ChatDTO.Mention.Target = switch mention.target {
                case .chat(let chat):
                    .chat(ChatKey(id: chat.targetChatID, workspace: chat.targetWorkspaceID).dto, title: chat.snapshotTitle)
                case .path(let path): .path(path.path, isFolder: path.kind == .folder)
                }
                return ChatDTO.Mention(id: mention.id, target: target, utf16Offset: mention.utf16Offset)
            }, attachments: attachments.map(\.dto)
        )
    }

    /// Whether sending this again is the same request. By bytes: two ways to write an accent are two texts. The title of a
    /// mentioned chat is the one of when it was sent, and may have changed.
    func isSame(as draft: ChatDraft) -> Bool {
        role == .user && text.utf8.elementsEqual(draft.text.utf8) && attachments == draft.attachments
            && mentions.count == draft.mentions.count && zip(mentions, draft.mentions).allSatisfy { sent, new in
                guard sent.id == new.id, sent.utf16Offset == new.utf16Offset else { return false }
                return switch (sent.target, new.target) {
                case (.chat(let one), .chat(let other)):
                    one.targetChatID == other.targetChatID && one.targetWorkspaceID == other.targetWorkspaceID
                case (.path(let one), .path(let other)): one == other
                case (.chat, .path), (.path, .chat): false
                }
            }
    }
}

// MARK: Conversation

extension ChatConversation.Entry {
    var itemID: UUID {
        switch item {
        case .message(let message): message.id
        case .activity(let activity): activity.id
        case .subagent(let child): child.id
        }
    }

    var turnID: UUID {
        switch item {
        case .message(let message): message.turnID
        case .activity(let activity): activity.turnID
        case .subagent(let child): child.turnID
        }
    }

    /// Of text, for a page not to pass what one answer may have.
    var textBytes: Int {
        switch item {
        case .message(let message): message.text.utf8.count
        case .activity(let activity): activity.label?.utf8.count ?? 0
        case .subagent(let child): (child.task?.utf8.count ?? 0) + (child.result?.utf8.count ?? 0)
        }
    }

    var dto: ChatDTO.Entry {
        let item: ChatDTO.Entry.Item = switch self.item {
        case .message(let message): .message(message.dto)
        case .activity(let activity):
            .activity(ChatDTO.Activity(
                id: activity.id, turnID: activity.turnID, parentID: activity.parentID,
                kind: .init(rawValue: activity.kind.rawValue) ?? .tool, state: .init(rawValue: activity.state.rawValue) ?? .unknown,
                label: activity.label
            ))
        case .subagent(let child):
            .subagent(ChatDTO.Subagent(
                id: child.id, turnID: child.turnID, parentID: child.parentID, name: child.name ?? child.agentType, task: child.task,
                result: child.result, model: child.model ?? child.configuredModel, isBackground: child.isBackground,
                state: .init(rawValue: child.state.rawValue) ?? .unknown, isTranscriptIncomplete: child.transcriptIncomplete,
                startedAt: child.startedAt, endedAt: child.endedAt
            ))
        }
        return ChatDTO.Entry(sequence: sequence, changedAt: changedAt, item: item)
    }
}

extension ChatConversation.Turn {
    func dto(isStopping: Bool) -> ChatDTO.Turn {
        ChatDTO.Turn(
            id: id, messageID: turn.userMessageID, state: .init(rawValue: turn.state.rawValue) ?? .unknown,
            failure: turn.failureReason.map { .init(rawValue: $0.rawValue) ?? .other }, startedAt: startedAt, isStopping: isStopping
        )
    }
}

extension ChatPermissionRequest {
    func dto(answer: String?) -> ChatDTO.Question {
        ChatDTO.Question(
            id: id, turnID: turnID, activityID: activityID, subagentID: subagentID, kind: .init(rawValue: kind.rawValue) ?? .tool,
            toolName: details.toolName, command: details.command, changeSummary: details.changeSummary,
            workingDirectory: details.workingDirectory, input: details.input, isIncomplete: details.isIncomplete,
            options: details.options.map {
                // One that is not known here must not look like a way to allow.
                ChatDTO.Question.Option(id: $0.id, label: $0.label, kind: .init(rawValue: $0.kind.rawValue) ?? .cancel)
            }, answer: answer
        )
    }
}

extension ChatPermissionRequest.Resolution {
    var dto: ChatDTO.Question.Outcome {
        switch self {
        case .confirmed: .confirmed
        case .cancelled: .cancelled
        case .expired: .expired
        case .unconfirmed: .unconfirmed
        }
    }
}

extension ChatCapabilities {
    var dto: ChatDTO.Capabilities {
        ChatDTO.Capabilities(
            confirmsInterruption: interrupt, answersQuestions: interactivePermissions, permissions: permissionModes.dto,
            choosesModel: modelSelection, choosesReasoning: effortSelection, takesAttachments: imageAttachments || fileAttachments,
            readsContext: contextUsage, compacts: compaction, choosesAutoCompact: autoCompactControl,
            readsUsage: usage, listsSkills: skills, takesServers: !serverTransports.isEmpty, publishesArtifacts: artifacts
        )
    }
}

// MARK: Accounts

extension ChatSelection {
    init(_ selection: ChatDTO.Selection) {
        self.init(
            accountID: selection.accountID, model: selection.model.map(ChatModelChoice.id) ?? .cliDefault,
            reasoning: selection.reasoning.map(ChatReasoningLevel.init), permission: ChatPermissionMode(selection.permission)
        )
    }

    var modelID: String? { if case .id(let id) = model { id } else { nil } }

    var dto: ChatDTO.Selection {
        ChatDTO.Selection(accountID: accountID, model: modelID, reasoning: reasoning?.dto, permission: permission.dto)
    }
}

extension ChatSelectionResult {
    /// `model` is what the CLI says that its default is.
    func dto(model: String?) -> ChatDTO.SelectionState {
        let status: ChatDTO.SelectionState.Status = switch state {
        case .pending: .pending
        case .applying: .applying
        case .confirmed: .confirmed
        case .uncertain: .uncertain
        case .rejected: .rejected
        }
        return ChatDTO.SelectionState(
            revision: revision, desired: desired?.dto, confirmedModel: lastConfirmed == nil ? nil : model,
            confirmedPermission: lastConfirmed?.permission.dto, status: status
        )
    }
}

extension ChatAccountState {
    /// `nil` when there is nothing wrong.
    var problem: ChatDTO.AccountProblem? {
        switch self {
        case .connected: nil
        case .unknownAccount: .unknownAccount
        case .disabled: .disabled
        case .unsupportedProfile: .unsupportedProfile
        case .invalidProfile: .invalidProfile
        case .notInstalled: .notInstalled
        case .incompatibleVersion: .incompatibleVersion
        case .signedOut: .signedOut
        case .policyBlocked: .policyBlocked
        case .unknown: .unknown
        case .failed: .failed
        }
    }
}

extension ChatCatalogSnapshot {
    func dto(staleBecause reason: ChatAccountState?) -> ChatDTO.Catalog {
        ChatDTO.Catalog(
            models: offers?.map { offer in
                ChatDTO.Model(
                    id: offer.id, name: offer.name,
                    reasoning: ChatReasoningLevel.allCases.filter { offer.reasoning[$0] != nil }.map(\.dto)
                )
            },
            defaultModel: defaultModelID == ChatProvenCatalog.defaultModel ? nil : defaultModelID,
            permissions: provenPermissionModes.dto, staleBecause: reason.map { $0.problem ?? .unknown }
        )
    }
}

extension ChatSettingsSnapshot {
    func dto(changed: UUID?) -> ChatDTO.Accounts {
        ChatDTO.Accounts(
            revision: ChatDTO.SettingsRevision(source: revision.source.rawValue, stamp: revision.stamp),
            accounts: settings.accounts.compactMap { account in
                UUID(uuidString: account.id).map {
                    ChatDTO.Account(
                        id: $0, provider: account.provider.dto, name: account.name, isEnabled: account.isEnabled,
                        readsUsage: account.allowsStatusLine
                    )
                }
            },
            favorites: settings.favorites.compactMap { favorite in
                UUID(uuidString: favorite.accountId).map { ChatDTO.Favorite(accountID: $0, model: favorite.modelId) }
            },
            defaultPermission: settings.defaultPermissionMode.dto, changed: changed
        )
    }
}

extension ChatSettingsSnapshot.Revision {
    init?(_ revision: ChatDTO.SettingsRevision) {
        guard let source = Source(rawValue: revision.source) else { return nil }
        self.init(source: source, stamp: revision.stamp)
    }
}

extension ChatSettingsChange {
    init(_ change: ChatDTO.AccountChange.Kind) {
        self = switch change {
        case .add(let provider, let name): .add(provider: ChatProvider(provider), name: name)
        case .rename(let id, let name): .rename(accountID: id, name: name)
        case .setEnabled(let id, let isEnabled): .setEnabled(accountID: id, isEnabled)
        case .remove(let id): .remove(accountID: id)
        case .favorite(let favorite, let isOn):
            .favorite(
                ChatFavorite(accountId: favorite.accountID.uuidString.lowercased(), modelId: favorite.model), enabled: isOn
            )
        case .defaultPermission(let permission, let isConfirmed):
            .defaultPermission(ChatPermissionMode(permission), confirmed: isConfirmed)
        case .setUsageReading(let id, let isAllowed): .setUsageReading(accountID: id, isAllowed)
        }
    }
}

// MARK: What the CLIs tell

extension ChatProbeProblem {
    var dto: ChatDTO.DiscoveryProblem {
        switch self {
        case .unsupported: .unsupported
        case .notAllowed: .notAllowed
        case .notReadYet: .notReadYet
        case .signedOut, .account(.signedOut): .signedOut
        case .failed, .account(.failed), .account(.unknown), .account(.connected): .failed
        case .account(.notInstalled): .notInstalled
        case .account(.incompatibleVersion): .incompatibleVersion
        case .account(.unknownAccount), .account(.disabled), .account(.unsupportedProfile), .account(.invalidProfile),
             .account(.policyBlocked): .accountUnavailable
        }
    }
}

extension ChatDTO.AccountUsage {
    init(_ reading: ChatProbeResult<ChatUsageReading>, of account: UUID) {
        switch reading {
        case .current(let value, _): self.init(account: account, freshness: .current, windows: value.dto)
        case .stale(let value, _, let problem): self.init(account: account, freshness: .stale, problem: problem.dto, windows: value.dto)
        case .unavailable(let problem): self.init(account: account, freshness: .unavailable, problem: problem.dto)
        }
    }
}

extension ChatUsageReading {
    fileprivate var dto: [ChatDTO.UsageWindow] {
        items.map { item in
            let window = item.window
            return ChatDTO.UsageWindow(
                id: window.id, group: window.group, kind: .init(rawValue: window.kind.rawValue) ?? .other, minutes: window.minutes,
                usedPercent: window.usedPercent, resetsAt: window.resetsAt, readAt: item.readAt
            )
        }
    }
}

extension ChatDTO.Skills {
    init(_ reading: ChatProbeResult<ChatSkillList>) {
        func skills(_ list: ChatSkillList) -> [ChatDTO.Skill] {
            list.offers.map { offer in
                ChatDTO.Skill(
                    name: offer.name, title: offer.title, description: offer.description, argumentHint: offer.argumentHint,
                    kind: .init(rawValue: offer.kind.rawValue) ?? .command, source: .init(rawValue: offer.source.rawValue) ?? .other,
                    isEnabled: offer.isEnabled, invocation: offer.invocation
                )
            }
        }
        switch reading {
        case .current(let list, let date):
            self.init(freshness: .current, skills: skills(list), isIncomplete: list.isIncomplete, readAt: date)
        case .stale(let list, let date, let problem):
            self.init(freshness: .stale, problem: problem.dto, skills: skills(list), isIncomplete: list.isIncomplete, readAt: date)
        case .unavailable(let problem): self.init(freshness: .unavailable, problem: problem.dto)
        }
    }
}

// MARK: MCP servers

extension ChatServersSnapshot {
    func dto(chat: ChatDTO.ChatServers?) -> ChatDTO.MCPSettings {
        ChatDTO.MCPSettings(
            revision: ChatDTO.SettingsRevision(source: revision.source.rawValue, stamp: revision.stamp), servers: servers.servers.map(\.dto),
            chat: chat
        )
    }
}

extension ChatMCPServer {
    init(_ server: ChatDTO.MCPServer) throws(ChatConfigurationError) {
        func headers(_ headers: [ChatDTO.MCPServer.Header]) throws(ChatConfigurationError) -> [Header] {
            var made: [Header] = []
            for header in headers { made.append(try Header(name: header.name, value: header.value)) }
            return made
        }
        let transport: Transport = switch server.transport {
        case .stdio(let program, let arguments): .stdio(program: program, arguments: arguments)
        case .http(let url, let named): .http(url: url, headers: try headers(named))
        case .sse(let url, let named): .sse(url: url, headers: try headers(named))
        }
        try self.init(
            id: server.id, name: server.name, scope: server.project.map(Scope.workspace) ?? .everywhere, transport: transport,
            environment: server.variables, providers: Set(server.providers.map(ChatProvider.init)), isEnabled: server.isEnabled
        )
    }

    var dto: ChatDTO.MCPServer {
        func headers(_ headers: [Header]) -> [ChatDTO.MCPServer.Header] { headers.map { .init(name: $0.name, value: $0.value) } }
        let project: UUID? = if case .workspace(let id) = scope { id } else { nil }
        let transport: ChatDTO.MCPServer.Transport = switch transport {
        case .stdio(let program, let arguments): .stdio(program: program, arguments: arguments)
        case .http(let url, let named): .http(url: url, headers: headers(named))
        case .sse(let url, let named): .sse(url: url, headers: headers(named))
        }
        return ChatDTO.MCPServer(
            id: id, name: name, project: project, transport: transport, variables: environment,
            providers: [ChatProvider.claudeCode, .codex, .antigravity].filter(providers.contains).map(\.dto), isEnabled: isEnabled
        )
    }
}

extension ChatServersChange {
    init(_ change: ChatDTO.MCPChange.Kind) throws(ChatConfigurationError) {
        self = switch change {
        case .save(let server): .save(try ChatMCPServer(server))
        case .setEnabled(let id, let isEnabled): .setEnabled(id, isEnabled)
        case .remove(let id): .remove(id)
        }
    }
}

extension ChatSessionServers.Problem {
    var dto: ChatDTO.MCPProblem {
        switch self {
        case .unsupported: .unsupported
        case .unproven: .unproven
        case .missingVariable: .missingVariable
        case .reservedVariable: .reservedVariable
        case .programPath: .programPath
        case .nameTaken: .nameTaken
        }
    }
}

// MARK: Refusals

extension ChatDTO.Refusal {
    /// Of a change of the settings. What is not known is of the disk.
    init(any error: any Error) {
        self = switch error {
        case let error as ChatStorageError: Self(error)
        case let error as ChatConfigurationError: Self(error)
        default: .storageFailed
        }
    }

    init(_ error: ChatStorageError) {
        self = switch error {
        case .invalid: .invalid
        case .missing: .unknownChat
        case .outdated: .outdated
        case .alreadySent: .alreadySent
        case .newerVersion: .newerVersion
        case .limitExceeded: .limitExceeded
        case .noPermissionOrSpace: .storageFailed
        }
    }

    init(_ error: ChatAttachmentError) {
        self = switch error {
        case .missing, .notAFile, .denied: .fileUnavailable
        case .invalid: .invalid
        case .fileTooLarge: .fileTooLarge
        case .noRoom: .noRoom
        case .noChat: .unknownChat
        case .noPermissionOrSpace: .storageFailed
        }
    }

    init(_ error: ChatConfigurationError) {
        self = switch error {
        case .duplicate: .conflict
        case .unknownAccount: .accountUnavailable
        case .unsupported: .unsupported
        case .confirmationRequired: .confirmationRequired
        case .limitExceeded: .limitExceeded
        case .invalidName, .privateData, .invalidProgram, .shellCommand, .invalidArgument, .invalidURL, .invalidHeader,
             .invalidVariable: .invalid
        }
    }

    init(_ failure: ChatSelectionFailure) {
        self = switch failure {
        case .outdated: .outdated
        case .conflictingOperation: .conflict
        case .confirmationRequired: .confirmationRequired
        case .invalidChoice, .unsupported, .policyBlocked: .unsupported
        case .sessionUnavailable, .mismatch, .failed: .connectionFailed
        }
    }
}
