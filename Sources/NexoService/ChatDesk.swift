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
    /// What was answered about each chat that was deleted, in this life of the service.
    private var deletions: [ChatKey: ChatDTO.Deletion] = [:]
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
    /// The chats whose CLI works, waits for the person or has a subagent, with the worktree of each one.
    nonisolated var live: [ChatGauge.Live] { gauge.live }
    nonisolated var turns: Int { gauge.turns }

    /// The last look of whoever ends the service. False when some chat is working that was not `seen`, and then all goes on.
    nonisolated func close(seen: Set<RunningChat.Identity>) -> Bool { gauge.close(seen: seen) }

    /// From any thread, each time that a chat starts working or ends.
    nonisolated func onTurn(_ tell: @escaping @Sendable () -> Void) { gauge.onTurn(tell) }

    /// No turn starts in this worktree until `endLeaving`, also of a project that is a folder in it. False when some chat is still
    /// using it, or about to. `isInside` asks the disk, which may write the same folder in another way.
    func startLeaving(_ place: ChatGauge.Place, isInside: @Sendable (_ folder: String) async -> Bool) async -> Bool {
        gauge.startLeaving(place)
        var folders: Set<String> = []
        // Also the ones without a process: the message of one of them may be past the door.
        for session in sessions.values {
            let (worktree, folder) = await session.place
            var isThere = place.has(worktree: worktree, folder: folder)
            if !isThere { isThere = await isInside(folder) }
            guard isThere else { continue }
            guard await session.giveRoom() else { return false }
            folders.insert(folder)
        }
        // Somebody may be asking about the folder. The answer would be of no use, and its process is in there.
        for folder in await profiles.askedFolders where !folders.contains(folder) {
            var isThere = place.has(worktree: nil, folder: folder)
            if !isThere { isThere = await isInside(folder) }
            if isThere { folders.insert(folder) }
        }
        return await profiles.stopQuestions(about: folders, within: timing.ending)
    }

    nonisolated func endLeaving(_ place: ChatGauge.Place) { gauge.endLeaving(place) }

    /// Before the service ends with what is going on. False when the disk refused some of it.
    func save() async -> Bool {
        var isSaved = true
        for session in sessions.values where await !session.saveAll() { isSaved = false }
        return isSaved
    }

    /// Takes away what the last service left halfway, before anything is written.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        profiles.chats.removeLeftovers()
    }

    /// Nothing starts after this. What is not over is saved as it is. Without `saving`, the disk keeps what it already had.
    func end(saving: Bool = true) async {
        isEnded = true
        gauge.close()
        await withTaskGroup { [profiles, timing] tasks in
            tasks.addTask { _ = await profiles.stopQuestions(within: timing.lastEnding) }
            for session in sessions.values { tasks.addTask { await session.end(saving: saving) } }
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
        case .archive(let chat, let isArchived, let isConfirmed):
            return await with(chat) { await $0.archive(isArchived, isConfirmed: isConfirmed) }
        case .context(let chat): return await with(chat) { await $0.readContext() }
        case .compact(let chat, let operation): return await with(chat) { await $0.compact(operation) }
        case .setAutoCompact(let chat, let isOn): return await with(chat) { await $0.setAutoCompact(isOn) }
        case .cancelWaiting(let chat, let message, let expecting):
            return await with(chat) { await $0.cancelWaiting(message, expecting: expecting) }
        case .accountUsage(let account, let refresh): return await usage(of: account, refresh: refresh)
        case .skills(let chat, let refresh): return await with(chat) { await $0.readSkills(refresh: refresh) }
        case .mcpSettings(let chat, let change): return await servers(of: chat, change)
        case .delete(let chat, let isConfirmed): return await delete(ChatKey(chat), isConfirmed: isConfirmed)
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

    /// The session of the CLI stays where it is: no version that Nexo takes has a proven way to delete it, and its folder is of the
    /// CLI.
    private func delete(_ chat: ChatKey, isConfirmed: Bool) async -> ChatReply {
        let session: ChatSession?
        switch self.session(chat) {
        case .success(let found): session = found
        // The person may delete what Nexo cannot read, and ask again for what is already gone.
        case .failure(.unknownChat), .failure(.damaged): session = nil
        case .failure(let refusal): return .refused(refusal)
        }
        if let session {
            uses[chat, default: 0] += 1
            defer { uses[chat] = uses[chat].flatMap { $0 > 1 ? $0 - 1 : nil } }
            if let refusal = await session.retire(isConfirmed: isConfirmed) { return .refused(refusal) }
            let native = await session.native
            // Before the files: then nobody could tell who else has it.
            deletions[chat] = ChatDTO.Deletion(isComplete: false, session: native.map { kept($0.provider, $0.id, besides: chat) } ?? .none)
        }
        func stays(_ refusal: ChatDTO.Refusal) async -> ChatReply {
            deletions[chat] = nil
            await session?.stay()
            return .refused(refusal)
        }
        let isComplete: Bool
        switch profiles.chats.remove(chat.id, in: chat.workspace) {
        case .done: isComplete = true
        case .partial: isComplete = false
        case .unreadable: return await stays(.unreadable)
        case .newerVersion: return await stays(.newerVersion)
        case .failed: return await stays(.storageFailed)
        }
        let deletion = ChatDTO.Deletion(isComplete: isComplete, session: deletions[chat]?.session ?? .kept)
        deletions[chat] = deletion
        if let session {
            sessions[chat] = nil
            await session.leave()
        }
        return .deleted(deletion)
    }

    /// Another chat may have the same one, as the two that a restored copy makes.
    private func kept(_ provider: ChatProvider, _ native: String, besides chat: ChatKey) -> ChatDTO.Deletion.Session {
        let store = profiles.chats
        for workspace in store.workspaces() ?? [] {
            let records = store.index(of: workspace)?.records ?? []
            if records.contains(where: { $0.key != chat && $0.provider == provider && $0.nativeSessionID == native }) { return .shared }
        }
        return .kept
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

    private func usage(of account: UUID, refresh: Bool) async -> ChatReply {
        func answer(_ reading: ChatProbeResult<ChatUsageReading>) -> ChatReply { .accountUsage(.init(reading, of: account)) }
        let profile: ChatLaunchProfile
        switch await profiles.profile(account) {
        case .ready(let found): profile = found
        case .unavailable(let state): return answer(.unavailable(.account(state)))
        }
        guard let installation = await runtime.installation(of: profile.binding.provider) else {
            return answer(.unavailable(.account(.notInstalled)))
        }
        guard let evidence = runtime.evidence(for: installation, account: account) else {
            return answer(.unavailable(.account(.incompatibleVersion)))
        }
        return answer(await profiles.usage(of: profile, installation, isProven: evidence.usage, refresh: refresh, in: runtime) { [gauge] in
            gauge.mayAsk(in: nil)
        })
    }

    private func servers(of chat: ChatDTO.Reference?, _ change: ChatDTO.MCPChange?) async -> ChatReply {
        switch change {
        case nil: break
        case .chat(let server, let isOn, let expecting):
            guard let chat else { return .refused(.invalid) }
            return await with(chat) { await $0.setServer(server, isOn: isOn, expecting: expecting) }
        case .list(let kind, let operation, let expecting):
            guard let expected = ChatSettingsSnapshot.Revision(expecting) else { return .refused(.invalid) }
            do {
                _ = try await profiles.changeServers(ChatServersChange(kind), id: operation, expecting: expected)
            } catch {
                return .refused(ChatDTO.Refusal(any: error))
            }
        }
        guard let chat else { return .mcpSettings(profiles.servers.snapshot().dto(chat: nil)) }
        return await with(chat) { await $0.readServers() }
    }

    private func accounts(_ change: ChatDTO.AccountChange?) async -> ChatReply {
        guard let change else { return .accounts(await profiles.snapshot().dto(changed: nil)) }
        guard let expected = ChatSettingsSnapshot.Revision(change.expecting) else { return .refused(.invalid) }
        do {
            let receipt = try await profiles.change(ChatSettingsChange(change.kind), id: change.operation, expecting: expected)
            return .accounts(await profiles.snapshot().dto(changed: receipt.accountID))
        } catch {
            return .refused(ChatDTO.Refusal(any: error))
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
