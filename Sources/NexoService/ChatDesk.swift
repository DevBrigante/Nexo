import Foundation
import NexoChat
import NexoChatStorage
import NexoProtocol

/// Every chat of the service. A chat goes on with no window, and only the service writes its files.
actor ChatDesk {
    private let epoch = UUID()
    private let profiles: ChatProfiles
    private let places: ChatPlaces
    private let runtime: any ChatRuntime
    private let timing: ChatTiming
    private let now: @Sendable () -> Date
    private nonisolated let gauge = ChatGauge()

    private var sessions: [ChatKey: ChatSession] = [:]
    /// The requests that have one in their hands. It does not leave before them.
    private var uses: [ChatKey: Int] = [:]
    private var isStarted = false
    private var isEnded = false

    /// How many chats stay in the memory with nobody looking at them.
    private static let kept = 16

    init(
        profiles: ChatProfiles, places: ChatPlaces, runtime: any ChatRuntime, timing: ChatTiming = ChatTiming(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.profiles = profiles
        self.places = places
        self.runtime = runtime
        self.timing = timing
        self.now = now
    }

    /// Something is going on that the end of the service would cut.
    nonisolated var isBusy: Bool { gauge.isBusy }

    /// Takes away what the last service left halfway, before anything is written.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        profiles.chats.removeLeftovers()
    }

    /// Nothing starts after this. What is not over is saved as it is.
    func end() async {
        isEnded = true
        await withTaskGroup { tasks in
            for session in sessions.values { tasks.addTask { await session.end() } }
        }
    }

    // MARK: Requests

    /// Answers in the window, always once.
    func respond(_ request: ChatRequest, _ n: Int, _ window: ChatWindow) async {
        gauge.startRequest()
        defer { gauge.endRequest() }
        guard !isEnded else { return window.answer(.refused(.serviceUnavailable), n) }
        // The window may not be one that looks at it.
        guard request.isValid else { return window.answer(.refused(.invalid), n) }
        start()
        if case .attach(let chat) = request {
            let refusal: ChatReply? = await with(chat) { session in
                await session.attach(window, n)
                return nil
            }
            if let refusal { window.answer(refusal, n) }
            return
        }
        window.answer(await answer(to: request, window), n)
    }

    private func answer(to request: ChatRequest, _ window: ChatWindow) async -> ChatReply {
        switch request {
        case .list(let project, let after): return list(project, after: after)
        case .open(let id, let place, let provider): return await open(id, at: place, ChatProvider(provider))
        case .attach: return .refused(.invalid)
        case .page(let chat, let before, let limit, let parent):
            return await with(chat) { await $0.page(before: before, limit: limit, parent: parent) }
        case .detach(let chat): return await with(chat) { await $0.detach(window) }
        case .saveDraft(let chat, let draft, let expecting):
            return await with(chat) { await $0.saveDraft(draft, expecting: expecting) }
        case .send(let chat, let message): return await with(chat) { await $0.send(message) }
        case .interrupt(let chat, let turn): return await with(chat) { await $0.interrupt(turn) }
        case .resume(let chat): return await with(chat) { await $0.resume() }
        case .permissionReply(let chat, let turn, let question, let option):
            return await with(chat) { await $0.reply(to: question, of: turn, with: option) }
        case .select(let chat, let selection, let operation, let expecting, let isFullAccessConfirmed):
            return await with(chat) {
                await $0.select(selection, operation: operation, expecting: expecting, isFullAccessConfirmed: isFullAccessConfirmed)
            }
        case .catalog(let account, let refresh): return await catalog(of: account, refresh: refresh)
        case .accounts(let change): return await accounts(change)
        case .attachFile(let chat, let path, let mediaType):
            return await with(chat) { await $0.attachFile(at: path, mediaType: mediaType) }
        case .rename(let chat, let title): return await with(chat) { await $0.rename(title) }
        }
    }

    /// Nothing waits between the look and the reading, so a chat is never here twice.
    private func session(_ key: ChatKey) -> Result<ChatSession, ChatDTO.Refusal> {
        if let session = sessions[key] { return .success(session) }
        let read = ChatSession.read(key, in: environment)
        if case .success(let session) = read { sessions[key] = session }
        return read
    }

    private func with<Reply>(
        _ chat: ChatDTO.Reference, _ body: @Sendable (ChatSession) async -> Reply
    ) async -> Reply where Reply: ChatRefusable {
        let key = ChatKey(chat)
        switch session(key) {
        case .failure(let refusal): return Reply.refused(refusal)
        case .success(let session):
            uses[key, default: 0] += 1
            let reply = await body(session)
            uses[key] = uses[key].flatMap { $0 > 1 ? $0 - 1 : nil }
            letGo()
            return reply
        }
    }

    private func letGo() {
        var extra = sessions.count - Self.kept
        guard extra > 0 else { return }
        for (key, session) in sessions where extra > 0 && uses[key] == nil && session.isDisposable {
            sessions[key] = nil
            extra -= 1
        }
    }

    private var environment: ChatEnvironment {
        ChatEnvironment(
            epoch: epoch, profiles: profiles, places: places, runtime: runtime, timing: timing, now: now, gauge: gauge,
            makeRoom: { [weak self] in await self?.makeRoom(for: $0) ?? false }
        )
    }

    /// Of a chat that has nothing to do. A turn never ends for another one to start.
    private func makeRoom(for chat: ChatKey) async -> Bool {
        while true {
            let others = gauge.connected.subtracting([chat])
            guard others.count >= runtime.capacity else { return true }
            var isFreed = false
            for other in others where !isFreed { isFreed = await sessions[other]?.giveRoom() ?? false }
            guard isFreed else { return false }
        }
    }

    // MARK: Chats

    private func list(_ project: UUID?, after: UUID?) -> ChatReply {
        let workspace = project ?? ChatPlaces.noProject
        guard let index = profiles.chats.index(of: workspace) else { return .refused(.unreadable) }
        var rest = index.records[...]
        if let after {
            guard let place = rest.firstIndex(where: { $0.id == after }) else { return .refused(.outdated) }
            rest = rest[(place + 1)...]
        }
        let page = rest.prefix(ChatDTO.Limits.chatsPerPage)
        return .list(ChatDTO.List(
            // One that is open here may know more than the disk.
            chats: page.map { sessions[$0.key]?.summary ?? $0.summary(isActive: false) }, damaged: index.damaged.count,
            unreadable: index.unreadable.count, newer: index.newer.count, next: page.count < rest.count ? page.last?.id : nil
        ))
    }

    private func open(_ id: UUID, at place: ChatDTO.Place, _ provider: ChatProvider) async -> ChatReply {
        let key: ChatKey, worktree: String?, path: String
        switch place {
        case .noProject:
            key = ChatKey(id: id, workspace: ChatPlaces.noProject)
            worktree = nil
            // The folder comes with the first message. A chat that never had one leaves nothing else behind.
            path = places.ownPath(of: id)
        case .project(let project, let chosen):
            guard project != ChatPlaces.noProject else { return .refused(.invalid) }
            guard let folder = await places.folder(of: project, worktree: chosen) else { return .refused(.placeUnavailable) }
            key = ChatKey(id: id, workspace: project)
            worktree = chosen
            path = folder.path
        }
        guard !isEnded else { return .refused(.serviceUnavailable) }

        let store = profiles.chats
        switch store.read(id, in: key.workspace) {
        case .missing: break
        case .damaged: return .refused(.damaged)
        case .unreadable: return .refused(.unreadable)
        case .newerVersion: return .refused(.newerVersion)
        case .loaded(let existing, _):
            let file = store.readSession(ChatSessionFile.self, of: id, in: key.workspace)
            guard existing.record.provider == provider, existing.record.worktreePath.utf8.elementsEqual(path.utf8),
                  file.value == nil || file.value?.worktree == worktree else { return .refused(.conflict) }
            // The service may have ended between the two files.
            if case .missing = file, existing.turns.isEmpty, sessions[key] == nil {
                do { try store.save(session: ChatSessionFile(worktree: worktree), of: existing.record) } catch {
                    return .refused(ChatDTO.Refusal(error))
                }
            }
            return .chat(sessions[key]?.summary ?? existing.record.summary(isActive: false))
        }
        var conversation = ChatConversation(record: ChatRecord(
            id: id, workspaceID: key.workspace, worktreePath: path, provider: provider, title: "", createdAt: now()
        ))
        do {
            try store.save(&conversation)
            try store.save(session: ChatSessionFile(worktree: worktree), of: conversation.record)
        } catch {
            return .refused(ChatDTO.Refusal(error))
        }
        return .chat(conversation.record.summary(isActive: false))
    }

    // MARK: Accounts

    private func catalog(of account: UUID, refresh: Bool) async -> ChatReply {
        let profile: ChatLaunchProfile
        switch await profiles.profile(account) {
        case .ready(let found): profile = found
        case .unavailable(let state): return .catalogUnavailable(state.problem ?? .unknown)
        }
        guard let installation = await runtime.installation(of: profile.binding.provider) else { return .catalogUnavailable(.notInstalled) }
        let source = runtime.catalog(for: runtime.evidence(for: installation, account: account))
        switch await profiles.models(accountID: account, version: installation.version, from: source, refresh: refresh) {
        case .fresh(let found): return .catalog(found.dto(staleBecause: nil))
        case .stale(let found, let reason): return .catalog(found.dto(staleBecause: reason))
        case .unavailable(let state): return .catalogUnavailable(state.problem ?? .unknown)
        }
    }

    private func accounts(_ change: ChatDTO.AccountChange?) async -> ChatReply {
        guard let change else { return .accounts(await profiles.snapshot().dto(changed: nil)) }
        guard let expected = ChatSettingsSnapshot.Revision(change.expecting) else { return .refused(.invalid) }
        do {
            let receipt = try await profiles.change(ChatSettingsChange(change.kind), id: change.operation, expecting: expected)
            return .accounts(await profiles.snapshot().dto(changed: receipt.accountID))
        } catch let error as ChatStorageError {
            return .refused(ChatDTO.Refusal(error))
        } catch let error as ChatConfigurationError {
            return .refused(ChatDTO.Refusal(error))
        } catch {
            return .refused(.storageFailed)
        }
    }
}

/// What `with` may answer when there is no such chat.
private protocol ChatRefusable: Sendable {
    static func refused(_ refusal: ChatDTO.Refusal) -> Self
}

extension ChatReply: ChatRefusable {}
extension ChatReply?: ChatRefusable {
    fileprivate static func refused(_ refusal: ChatDTO.Refusal) -> Self { .some(ChatReply.refused(refusal)) }
}
