import Foundation
@testable import NexoChat
@testable import NexoChatStorage
@testable import NexoProtocol
@testable import NexoService
import Synchronization
import Testing

/// How full the window of the model is, its compactions and the one message that waits for them.
@Suite(.timeLimit(.minutes(2))) struct ChatContextDeskTests {
    private func scene(_ timing: ChatTiming = ChatScene.timing) throws -> ChatScene {
        try ChatScene(runtime: FakeChatRuntime(provesContext: true), timing: timing)
    }

    /// A chat whose first turn is over, and its CLI.
    private func started(_ scene: ChatScene, _ provider: ChatProvider = .codex) async throws -> (ChatDTO.Reference, FakeChatCLI) {
        let chat = try await scene.chat(provider), (_, cli) = try await scene.send("Hello", to: chat)
        if provider == .codex {
            cli.accept()
            cli.complete()
        } else {
            cli.say(result(cli))
        }
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        return (chat, cli)
    }

    /// The same, with its CLI compacting.
    private func compacting(_ scene: ChatScene) async throws -> (ChatDTO.Reference, FakeChatCLI, UUID) {
        let (chat, cli) = try await started(scene), operation = UUID()
        #expect(try await compact(scene, chat, operation)?.compaction?.state == .running)
        #expect(await scene.until { cli.compactions == 1 })
        return (chat, cli, operation)
    }

    private func result(_ cli: FakeChatCLI) -> String {
        #"{"type":"result","session_id":"\#(cli.session)","uuid":"r-\#(UUID().uuidString)","subtype":"success","is_error":false}"#
    }

    private func compact(_ scene: ChatScene, _ chat: ChatDTO.Reference, _ operation: UUID, _ desk: ChatDesk? = nil) async throws -> ChatDTO.Context? {
        let reply = try await scene.ask(.compact(chat, operation: operation), desk)
        guard case .context(let context) = reply else { throw ChatScene.Unexpected(reply: reply) }
        return context
    }

    private func context(_ scene: ChatScene, _ chat: ChatDTO.Reference, _ desk: ChatDesk? = nil) async throws -> ChatDTO.Context {
        try await scene.snapshot(chat, desk, on: FakeChatWindow()).context
    }

    private func hold(_ scene: ChatScene, _ chat: ChatDTO.Reference, _ text: String, _ id: UUID = UUID()) async throws -> ChatDTO.Waiting {
        let reply = try await scene.ask(.send(chat, .init(id: id, text: text)))
        guard case .waiting(let waiting) = reply else { throw ChatScene.Unexpected(reply: reply) }
        return waiting
    }

    private func write(_ scene: ChatScene, _ chat: ChatDTO.Reference, _ text: String, _ id: UUID = UUID()) async throws -> ChatReply {
        let revision = try await scene.snapshot(chat, on: FakeChatWindow()).draft.revision
        return try await scene.ask(.saveDraft(chat, .init(id: id, text: text), expecting: revision))
    }

    private func draft(_ scene: ChatScene, _ chat: ChatDTO.Reference, _ desk: ChatDesk? = nil) async throws -> ChatDTO.Draft? {
        try await scene.snapshot(chat, desk, on: FakeChatWindow()).draft.draft
    }

    private func file(_ scene: ChatScene, _ chat: ChatDTO.Reference) -> ChatSessionFile? {
        scene.store.readSession(ChatSessionFile.self, of: chat.id, in: ChatKey(chat).workspace).value
    }

    private func marks(_ entries: [ChatDTO.Entry]) -> [ChatDTO.Compaction] {
        entries.compactMap { if case .compaction(let compaction) = $0.item { compaction } else { nil } }
    }

    // MARK: Usage

    @Test func `the last measure stays for the next window, and is only of this session`() async throws {
        let scene = try scene(), (chat, cli) = try await started(scene)
        #expect(try await context(scene, chat).usage == nil)
        _ = try await scene.snapshot(chat)
        cli.measure(51_000)
        #expect(await scene.until { scene.screen.updates.contains { if case .context(let context) = $0.change { context.usage?.used == 51_000 } else { false } } })
        _ = try await scene.ask(.detach(chat))
        let again = try await scene.snapshot(chat)
        #expect(again.context.usage?.used == 51_000 && again.context.usage?.total == 200_000 && again.context.usage?.threshold == nil)
        #expect(again.capabilities.readsContext && again.capabilities.compacts)
        guard case .context(let asked) = try await scene.ask(.context(chat)) else { return #expect(Bool(false)) }
        #expect(asked == again.context)
        // Nobody measured the one that the next service opens.
        #expect(try await context(scene, chat, scene.nextDesk(FakeChatRuntime(provesContext: true))).usage == nil)
    }

    @Test func `another choice forgets the measure of the one before`() async throws {
        let scene = try scene(), (chat, cli) = try await started(scene)
        cli.measure(51_000)
        #expect(try await scene.until { try await context(scene, chat).usage != nil })
        let selection = try await scene.snapshot(chat).selection
        let reply = try await scene.ask(.select(
            chat, try #require(selection.desired), operation: UUID(), expecting: selection.revision, isFullAccessConfirmed: false
        ))
        guard case .selection = reply else { throw ChatScene.Unexpected(reply: reply) }
        #expect(try await context(scene, chat).usage == nil)
    }

    @Test func `Claude Code tells how full it is before its process ends`() async throws {
        let scene = try scene()
        scene.runtime.behave { $0.usage = #"{"totalTokens":61234,"maxTokens":200000,"autoCompactThreshold":160000,"isAutoCompactEnabled":true}"# }
        let (chat, cli) = try await started(scene, .claudeCode)
        #expect(try await scene.until { try await context(scene, chat).usage?.used == 61_234 })
        #expect(try await context(scene, chat).usage?.threshold == nil)
        #expect(await scene.until { cli.hasEnded })
    }

    @Test func `a CLI that does not tell is not waited for`() async throws {
        let scene = try scene(), (chat, cli) = try await started(scene, .claudeCode)
        #expect(await scene.until { cli.hasEnded })
        #expect(try await context(scene, chat).usage == nil)
    }

    // MARK: Without proof

    @Test func `without proof nothing is shown, and asking for it directly is refused`() async throws {
        let scene = try ChatScene(), (chat, cli) = try await started(scene), operation = UUID()
        cli.measure(51_000)
        #expect(try await scene.ask(.compact(chat, operation: operation)) == .refused(.unsupported))
        for isOn in [true, false] { #expect(try await scene.ask(.setAutoCompact(chat, isOn: isOn)) == .refused(.unsupported)) }
        let snapshot = try await scene.snapshot(chat)
        #expect(snapshot.context == ChatDTO.Context())
        #expect(!snapshot.capabilities.readsContext && !snapshot.capabilities.compacts && !snapshot.capabilities.choosesAutoCompact)
        #expect(cli.compactions == 0 && file(scene, chat)?.context == nil && scene.desk.live.isEmpty)
        #expect(ChatProof.released.isEmpty)
        #expect(ChatProof.measured.allSatisfy { !$0.knowsThreshold && !$0.marksCompactions && !$0.compacts && !$0.controlsAutoCompact })
    }

    @Test func `keeping everything is only in the process that Nexo opens`() async throws {
        let scene = try scene(), (chat, first) = try await started(scene, .claudeCode), variable = "DISABLE_AUTO_COMPACT"
        #expect(first.launch.environment[variable] == nil)
        #expect(await scene.until { first.hasEnded })
        func files() -> [String: Data] {
            let paths = (try? FileManager.default.subpathsOfDirectory(atPath: scene.base.path)) ?? []
            return paths.reduce(into: [:]) { $0[$1] = try? Data(contentsOf: scene.base.appending(path: $1)) }
        }
        let before = files()
        guard case .context(let off) = try await scene.ask(.setAutoCompact(chat, isOn: false)) else { return #expect(Bool(false)) }
        #expect(off.autoCompact == false)
        let changed = files().filter { before[$0.key] != $0.value }.keys
        #expect(changed.allSatisfy { $0.contains(chat.id.uuidString.lowercased()) && $0.contains("session.json") } && !changed.isEmpty)
        let (_, second) = try await scene.send("Again", to: chat)
        #expect(second.launch.environment == first.launch.environment.merging([variable: "1"]) { $1 })
        #expect(try await scene.ask(.setAutoCompact(chat, isOn: true)) == .refused(.turnActive))
        second.say(result(second))
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        // The next service knows it, and another chat was never told.
        #expect(try await context(scene, chat, scene.nextDesk(FakeChatRuntime(provesContext: true))).autoCompact == false)
        let (_, other) = try await started(scene, .claudeCode)
        #expect(other.launch.environment[variable] == nil)
        guard case .context(let on) = try await scene.ask(.setAutoCompact(chat, isOn: true)) else { return #expect(Bool(false)) }
        #expect(on.autoCompact == true)
        let (_, third) = try await scene.send("Once more", to: chat)
        #expect(third.launch.environment == first.launch.environment)
    }

    @Test func `who has no proven way to keep everything does not offer it`() async throws {
        let scene = try scene(), (chat, _) = try await started(scene)
        #expect(try await context(scene, chat).autoCompact == nil)
        #expect(try await scene.ask(.setAutoCompact(chat, isOn: false)) == .refused(.unsupported))
    }

    // MARK: Compacting

    @Test func `a compaction holds the chat, leaves a mark and changes nothing that was said`() async throws {
        let scene = try scene(), (chat, cli) = try await started(scene), turns = try scene.saved(chat).turns, operation = UUID()
        #expect(try await scene.ask(.compact(chat, operation: try #require(turns.first?.turn.userMessageID))) == .refused(.conflict))
        _ = try await scene.snapshot(chat)
        _ = try await compact(scene, chat, operation)
        #expect(await scene.until { cli.compactions == 1 })
        #expect(file(scene, chat)?.context?.request?.isAttempted == true)
        #expect(scene.desk.live.map(\.chat.activity) == [.working] && scene.desk.live.first?.chat.identity.turn == operation)
        // Again the same one, and another.
        #expect(try await compact(scene, chat, operation)?.compaction?.state == .running)
        #expect(try await scene.ask(.compact(chat, operation: UUID())) == .refused(.busy))
        #expect(try await scene.ask(.resume(chat)) == .refused(.turnActive))
        #expect(try await scene.ask(.setAutoCompact(chat, isOn: false)) == .refused(.turnActive))
        cli.endCompaction()
        #expect(try await scene.until { try await context(scene, chat).compaction?.state == .completed })
        #expect(try await compact(scene, chat, operation)?.compaction?.id == operation && cli.compactions == 1)
        #expect(scene.desk.live.isEmpty)
        let saved = try scene.saved(chat)
        #expect(saved.turns == turns && saved.compactions.map(\.id) == [operation])
        let page = try await scene.snapshot(chat).page
        #expect(marks(page.entries).map(\.id) == [operation] && page.entries.last?.sequence == saved.lastSequence)
        #expect(scene.screen.updates.contains { if case .entry(let entry, nil) = $0.change { marks([entry]).count == 1 } else { false } })
        // The same process takes what comes next, and the next service has the mark.
        let (_, next) = try await scene.send("And now", to: chat)
        #expect(next === cli && !cli.hasEnded)
        let later = try await scene.snapshot(chat, scene.nextDesk(FakeChatRuntime(provesContext: true)), on: FakeChatWindow())
        #expect(marks(later.page.entries).count == 1 && later.context.compaction?.state == .completed)
    }

    @Test func `it waits for a turn, and needs a session`() async throws {
        let scene = try scene(), chat = try await scene.chat()
        #expect(try await scene.ask(.compact(chat, operation: UUID())) == .refused(.nothingToResume))
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        #expect(try await scene.until { try await scene.state(chat) == .running })
        #expect(try await scene.ask(.compact(chat, operation: UUID())) == .refused(.turnActive))
    }

    @Test func `a CLI that ends it without saying that it compacted did not`() async throws {
        let scene = try scene(), (chat, cli, operation) = try await compacting(scene)
        cli.endCompaction(isDone: false)
        #expect(try await scene.until { try await context(scene, chat).compaction?.state == .failed })
        #expect(try scene.saved(chat).compactions.isEmpty)
        // A new request is another operation. The one of before stays answered, also after it.
        let second = UUID()
        _ = try await compact(scene, chat, second)
        #expect(await scene.until { cli.compactions == 2 })
        cli.endCompaction()
        #expect(try await scene.until { try await context(scene, chat).compaction?.state == .completed })
        #expect(try await compact(scene, chat, operation)?.compaction?.id == second)
        #expect(cli.compactions == 2)
    }

    @Test func `one of which no byte was taken did not happen`() async throws {
        let scene = try scene(), (chat, _) = try await started(scene)
        let desk = scene.nextDesk(scene.runtime)
        scene.runtime.behave { $0.failsPrompt = true }
        _ = try await compact(scene, chat, UUID(), desk)
        #expect(try await scene.until { try await context(scene, chat, desk).compaction?.state == .failed })
        #expect(try await context(scene, chat, desk).compaction?.failure == .processExited)
    }

    @Test func `one that takes too long ends with its process, and nobody knows`() async throws {
        var timing = ChatScene.timing
        timing.compaction = .milliseconds(100)
        let scene = try scene(timing), (chat, cli, _) = try await compacting(scene)
        #expect(try await scene.until { try await context(scene, chat).compaction?.state == .unknown })
        #expect(await scene.until { cli.hasEnded })
        #expect(scene.desk.live.isEmpty)
    }

    /// What may refuse a compaction after everything else was checked.
    enum Obstacle: CaseIterable { case closing, leaving, disk }

    @Test(arguments: Obstacle.allCases) func `one that is refused at the last moment leaves nothing behind`(_ obstacle: Obstacle) async throws {
        let scene = try scene(), (chat, _) = try await started(scene), gauge = ChatGauge(), told = Mutex(0)
        await scene.desk.end()
        let before = file(scene, chat), folder = scene.url(chat, "").path, project = scene.folder.path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        let session = try ChatSession.read(ChatKey(chat), in: environment(scene, gauge) {
            switch obstacle {
            case .closing: _ = gauge.close(seen: [])
            case .leaving: gauge.startLeaving(.init(worktree: nil, folder: project))
            case .disk: try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
            }
        }).get()
        gauge.onTurn { told.withLock { $0 += 1 } }
        let refusal: ChatDTO.Refusal = switch obstacle {
        case .closing: .serviceUnavailable
        case .leaving: .placeUnavailable
        case .disk: .storageFailed
        }
        #expect(await session.compact(UUID()) == .refused(refusal))
        #expect(gauge.turns == 0 && gauge.live.isEmpty && !gauge.isBusy)
        // Only the disk was known after the door, and whoever heard of it looks again.
        #expect(told.withLock { $0 } == (obstacle == .disk ? 2 : 0))
        // Nothing waits for the disk.
        #expect(session.isDisposable && file(scene, chat) == before)
        guard case .context(let context) = await session.readContext() else { return #expect(Bool(false)) }
        #expect(context.compaction == nil && scene.runtime.clis.count == 1)
    }

    @Test func `keeping everything that could not be saved is not chosen, and leaves nothing behind`() async throws {
        let scene = try scene(), (chat, _) = try await started(scene, .claudeCode), gauge = ChatGauge()
        await scene.desk.end()
        let folder = scene.url(chat, "").path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }
        let session = try ChatSession.read(ChatKey(chat), in: environment(scene, gauge) {}).get()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        #expect(await session.setAutoCompact(false) == .refused(.storageFailed))
        #expect(session.isDisposable && gauge.turns == 0)
        guard case .context(let context) = await session.readContext() else { return #expect(Bool(false)) }
        #expect(context.autoCompact == true)
    }

    /// Of a chat without a desk. `lastLook` runs when nothing else is left to check.
    private func environment(_ scene: ChatScene, _ gauge: ChatGauge, lastLook: @escaping @Sendable () -> Void) -> ChatEnvironment {
        let base = scene.environment()
        return ChatEnvironment(
            epoch: base.epoch, profiles: base.profiles, places: base.places, runtime: scene.runtime, timing: base.timing, now: base.now,
            gauge: gauge, makeRoom: { _ in
                lastLook()
                return true
            }
        )
    }

    @Test func `what the CLI does not offer was never tried`() async throws {
        let scene = try scene(), chat = try await scene.chat(.antigravity), (_, cli) = try await scene.send("Hello", to: chat)
        cli.completePrompt()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        _ = try await compact(scene, chat, UUID())
        #expect(try await scene.until { try await context(scene, chat).compaction?.state == .failed })
        let request = try #require(file(scene, chat)?.context?.request)
        #expect(!request.isAttempted && request.outcome == .failed)
        #expect(scene.runtime.clis.allSatisfy { $0.prompts.count <= 1 } && scene.desk.live.isEmpty)
    }

    // MARK: What waits

    @Test func `one message waits for the compaction and goes after it, once`() async throws {
        let scene = try scene(), (chat, cli, _) = try await compacting(scene), id = UUID()
        guard case .draftSaved = try await write(scene, chat, "And now", id) else { return #expect(Bool(false)) }
        let waiting = try await hold(scene, chat, "And now", id)
        #expect(waiting.message.id == id && waiting.message.text == "And now")
        #expect(try await draft(scene, chat) == nil)
        #expect(file(scene, chat)?.context?.waiting?.revision == waiting.revision)
        #expect(try await context(scene, chat).waiting == waiting)
        // The same one again, with something else in it, and another.
        #expect(try await hold(scene, chat, "And now", id) == waiting)
        #expect(try await scene.ask(.send(chat, .init(id: id, text: "Other"))) == .refused(.conflict))
        #expect(try await scene.ask(.send(chat, .init(id: UUID(), text: "Other"))) == .refused(.busy))
        #expect(cli.prompts.count == 1)
        cli.endCompaction()
        #expect(await scene.until { cli.prompts.count == 2 })
        #expect(cli.prompts.last == "And now")
        let snapshot = try await scene.snapshot(chat)
        #expect(snapshot.context.waiting == nil && snapshot.draft.draft == nil && snapshot.turn?.messageID == id)
        #expect(file(scene, chat)?.context?.waiting == nil)
        // The mark comes before it.
        let order = snapshot.page.entries.suffix(2).map { entry in if case .compaction = entry.item { "mark" } else { "message" } }
        #expect(order == ["mark", "message"])
        #expect(try await scene.ask(.cancelWaiting(chat, message: id, expecting: waiting.revision)) == .refused(.alreadySent))
        guard case .sent(let receipt) = try await scene.ask(.send(chat, .init(id: id, text: "And now"))) else { return #expect(Bool(false)) }
        #expect(receipt.isRepeated && cli.prompts.count == 2)
    }

    @Test func `what waits comes back to the field before what was written there`() async throws {
        let scene = try scene(), (chat, cli, _) = try await compacting(scene), id = UUID()
        let waiting = try await hold(scene, chat, "First", id)
        #expect(try await write(scene, chat, "Mine", id) == .refused(.alreadySent))
        guard case .draftSaved = try await write(scene, chat, "Second") else { return #expect(Bool(false)) }
        #expect(try await scene.ask(.cancelWaiting(chat, message: id, expecting: UUID())) == .refused(.outdated))
        #expect(try await scene.ask(.cancelWaiting(chat, message: UUID(), expecting: waiting.revision)) == .refused(.outdated))
        let reply = try await scene.ask(.cancelWaiting(chat, message: id, expecting: waiting.revision))
        guard case .draftSaved(let revision) = reply else { throw ChatScene.Unexpected(reply: reply) }
        let state = try await scene.snapshot(chat)
        #expect(state.draft.revision == revision && state.draft.draft?.text == "First\n\nSecond" && state.draft.draft?.id == id)
        #expect(state.context.waiting == nil && state.context.compaction?.state == .running)
        // For who lost the answer.
        #expect(try await scene.ask(.cancelWaiting(chat, message: id, expecting: waiting.revision)) == reply)
        cli.endCompaction()
        #expect(try await scene.until { try await context(scene, chat).compaction?.state == .completed })
        #expect(cli.prompts.count == 1 && scene.desk.live.isEmpty)
        // It can wait again, as something new.
        _ = try await compact(scene, chat, UUID())
        #expect(try await hold(scene, chat, "First\n\nSecond", id).revision != waiting.revision)
    }

    private final class HeldReply: Sendable { let value = Mutex<ChatReply?>(nil) }

    @Test func `what waited can still come back while it is being checked`() async throws {
        let scene = try scene(), (chat, cli, _) = try await compacting(scene), id = UUID()
        let waiting = try await hold(scene, chat, "And now", id), answer = HeldReply()
        scene.runtime.whenLooking {
            guard answer.value.withLock({ $0 == nil }) else { return }
            let isDone = DispatchSemaphore(value: 0)
            Task {
                let reply = try? await scene.ask(.cancelWaiting(chat, message: id, expecting: waiting.revision))
                answer.value.withLock { $0 = reply }
                isDone.signal()
            }
            _ = isDone.wait(timeout: .now() + 10)
        }
        cli.endCompaction()
        #expect(await scene.until { answer.value.withLock { $0 != nil } })
        guard case .draftSaved = answer.value.withLock({ $0 }) else { return #expect(Bool(false)) }
        #expect(await scene.until { scene.desk.live.isEmpty })
        #expect(try await draft(scene, chat)?.id == id)
        #expect(try scene.saved(chat).turns.count == 1 && cli.prompts.count == 1)
    }

    @Test func `what waits and what is in the field have to fit together`() async throws {
        let scene = try scene(), (chat, _, _) = try await compacting(scene)
        _ = try await hold(scene, chat, "First")
        #expect(try await write(scene, chat, String(repeating: "a", count: ChatLimits.draftBytes)) == .refused(.limitExceeded))
        #expect(try await draft(scene, chat) == nil)
    }

    @Test func `the largest message can wait too, however it is written on the disk`() async throws {
        let scene = try scene(), (chat, _, _) = try await compacting(scene), text = "a" + String(repeating: "\u{1}", count: ChatLimits.messageBytes - 1)
        #expect(try await hold(scene, chat, text).message.text == text)
        #expect(file(scene, chat)?.context?.waiting?.text == text)
    }

    @Test func `a message that cannot be sent does not wait either`() async throws {
        let scene = try scene(), (chat, _, operation) = try await compacting(scene)
        #expect(try await scene.ask(.send(chat, .init(id: UUID(), text: " \n"))) == .refused(.invalid))
        #expect(try await scene.ask(.send(chat, .init(id: operation, text: "Hello"))) == .refused(.conflict))
        #expect(try await context(scene, chat).waiting == nil)
    }

    @Test func `a message whose file is gone by then comes back`() async throws {
        let scene = try scene(), (chat, cli, _) = try await compacting(scene)
        try scene.file("notes.txt")
        let message = ChatDTO.Draft(id: UUID(), text: "See ", mentions: [.init(id: UUID(), target: .path("notes.txt", isFolder: false), utf16Offset: 4)])
        guard case .waiting = try await scene.ask(.send(chat, message)) else { return #expect(Bool(false)) }
        try FileManager.default.removeItem(at: scene.folder.appending(path: "notes.txt"))
        cli.endCompaction()
        #expect(try await scene.until { try await draft(scene, chat) == message })
        #expect(try await context(scene, chat).waiting == nil && cli.prompts.count == 1 && scene.desk.live.isEmpty)
    }

    // MARK: Falls

    @Test func `a CLI that dies while it compacts leaves a doubt, and what waited comes back`() async throws {
        let scene = try scene(), (chat, cli, operation) = try await compacting(scene), id = UUID()
        _ = try await hold(scene, chat, "And now", id)
        cli.end()
        #expect(try await scene.until { try await context(scene, chat).compaction?.state == .unknown })
        let state = try await scene.snapshot(chat)
        #expect(state.draft.draft?.id == id && state.draft.draft?.text == "And now" && state.context.waiting == nil)
        #expect(file(scene, chat)?.context?.request?.outcome == .unknown)
        #expect(try await compact(scene, chat, operation)?.compaction?.state == .unknown)
        #expect(scene.runtime.clis.count == 1 && cli.compactions == 1 && cli.prompts.count == 1 && marks(state.page.entries).isEmpty)
        // What it says late is of nobody.
        cli.endCompaction()
        #expect(try await context(scene, chat).compaction?.state == .unknown)
    }

    @Test func `a service that is gone in the middle does not repeat it, and gives back what waited`() async throws {
        let scene = try scene(), (chat, cli, operation) = try await compacting(scene), id = UUID()
        _ = try await hold(scene, chat, "First", id)
        guard case .draftSaved = try await write(scene, chat, "Second") else { return #expect(Bool(false)) }
        let runtime = FakeChatRuntime(provesContext: true), next = scene.nextDesk(runtime)
        let state = try await scene.snapshot(chat, next, on: FakeChatWindow())
        #expect(state.context.compaction?.state == .unknown && state.context.compaction?.id == operation)
        #expect(state.context.waiting == nil && state.draft.draft?.text == "First\n\nSecond" && state.draft.draft?.id == id)
        #expect(!state.summary.isActive && next.live.isEmpty)
        #expect(try await compact(scene, chat, operation, next)?.compaction?.state == .unknown)
        #expect(runtime.clis.isEmpty && cli.compactions == 1)
        // Only once.
        #expect(try await draft(scene, chat, scene.nextDesk())?.text == "First\n\nSecond")
    }

    /// The next service finds this message waiting, with this draft in the field.
    private func left(_ scene: ChatScene, _ message: ChatDraft, draft: String?) async throws -> ChatDTO.Reference {
        let (chat, _) = try await started(scene), conversation = try scene.saved(chat)
        await scene.desk.end()
        var saved = try #require(file(scene, chat))
        saved.context = .init(request: .init(id: UUID(), isAttempted: true, at: Date()), waiting: ChatWaitingMessage(message))
        try scene.store.save(session: saved, of: conversation.record)
        if let draft { try scene.store.save(ChatDraft(chatID: chat.id, text: draft, updatedAt: Date()), of: conversation) }
        return chat
    }

    @Test func `what does not fit in the field goes on waiting until it does`() async throws {
        let bad = ChatDraft.Mention(target: .path(try ChatPath("a.txt", kind: .file)), utf16Offset: 900_000_000)
        let scene = try scene(), message = ChatDraft(chatID: UUID(), text: "First", mentions: [bad], updatedAt: Date())
        let full = String(repeating: "a", count: ChatLimits.draftBytes), chat = try await left(scene, message, draft: full)
        let desk = scene.nextDesk(FakeChatRuntime(provesContext: true)), state = try await scene.snapshot(chat, desk)
        let waiting = try #require(state.context.waiting)
        #expect(waiting.message.text == "First" && state.draft.draft?.text == full && !state.isStorageFailing)
        #expect(state.context.compaction?.state == .unknown && !state.summary.isActive && desk.live.isEmpty)
        #expect(file(scene, chat)?.context?.waiting?.id == message.id)
        // It is not lost by something else that waits or goes.
        #expect(try await scene.ask(.compact(chat, operation: UUID()), desk) == .refused(.busy))
        #expect(try await scene.ask(.send(chat, .init(id: UUID(), text: "Other")), desk) == .refused(.busy))
        let cancel = ChatRequest.cancelWaiting(chat, message: message.id, expecting: waiting.revision)
        #expect(try await scene.ask(cancel, desk) == .refused(.limitExceeded))
        let saved = try await scene.ask(.saveDraft(chat, .init(id: UUID(), text: "Second"), expecting: state.draft.revision), desk)
        guard case .draftSaved = saved, case .draftSaved = try await scene.ask(cancel, desk) else { return #expect(Bool(false)) }
        #expect(try await draft(scene, chat, desk)?.text == "First\n\nSecond")
        #expect(file(scene, chat)?.context?.waiting == nil)
    }

    @Test func `a bad mention on the disk does not take what waited, nor hold the chat`() async throws {
        let mention = ChatDraft.Mention(target: .path(try ChatPath("a.txt", kind: .file)), utf16Offset: 900_000_000)
        let scene = try scene(), message = ChatDraft(chatID: UUID(), text: "First", mentions: [mention], updatedAt: Date())
        let chat = try await left(scene, message, draft: nil), desk = scene.nextDesk(FakeChatRuntime(provesContext: true))
        let state = try await scene.snapshot(chat, desk)
        #expect(state.draft.draft?.text == "First" && state.draft.draft?.mentions == [])
        #expect(state.context.waiting == nil && !state.isStorageFailing && !state.summary.isActive)
    }

    @Test func `the end of the service leaves a doubt and the message in the field`() async throws {
        let scene = try scene(), (chat, cli, _) = try await compacting(scene), id = UUID()
        _ = try await hold(scene, chat, "And now", id)
        await scene.desk.end()
        #expect(cli.hasEnded)
        let saved = try #require(file(scene, chat)?.context)
        #expect(saved.request?.outcome == .unknown && saved.waiting == nil)
        #expect(scene.store.readDraft(of: try scene.saved(chat)).value?.id == id)
    }

    @Test func `leaving without saving keeps what waits for the next service`() async throws {
        let scene = try scene(), (chat, _, _) = try await compacting(scene), id = UUID()
        _ = try await hold(scene, chat, "And now", id)
        await scene.desk.end(saving: false)
        #expect(file(scene, chat)?.context?.waiting?.id == id)
        #expect(try await draft(scene, chat, scene.nextDesk())?.id == id)
    }

    @Test func `putting it away asks first, stops it and gives back what waited`() async throws {
        let scene = try scene(), (chat, cli, _) = try await compacting(scene)
        _ = try await hold(scene, chat, "And now")
        #expect(try await scene.ask(.archive(chat, isArchived: true, isConfirmed: false)) == .refused(.confirmationRequired))
        guard case .chat(let summary) = try await scene.ask(.archive(chat, isArchived: true, isConfirmed: true)) else { return #expect(Bool(false)) }
        #expect(summary.isArchived && !summary.isActive && cli.hasEnded)
        #expect(try await draft(scene, chat)?.text == "And now")
        #expect(try await context(scene, chat).compaction?.state == .unknown)
    }

    @Test func `putting it away while its CLI opens starts nothing after`() async throws {
        let scene = try scene(), (chat, _) = try await started(scene), desk = scene.nextDesk(scene.runtime)
        scene.runtime.behave { $0.staysSilent = true }
        _ = try await compact(scene, chat, UUID(), desk)
        guard case .chat = try await scene.ask(.archive(chat, isArchived: true, isConfirmed: true), desk) else { return #expect(Bool(false)) }
        #expect(try await context(scene, chat, desk).compaction?.state == .failed)
        try await Task.sleep(for: .milliseconds(100))
        #expect(scene.runtime.clis.dropFirst().allSatisfy { $0.hasEnded && $0.compactions == 0 } && desk.live.isEmpty)
    }

    // MARK: Full

    @Test(arguments: [("contextWindowExceeded", ChatDTO.Turn.Failure.contextFull), ("usageLimitExceeded", .quota), ("rateLimitExceeded", .limit)])
    func `only a full window gives back what was sent`(_ error: String, _ failure: ChatDTO.Turn.Failure) async throws {
        let scene = try scene(), chat = try await scene.chat(), (receipt, cli) = try await scene.send("Too much", to: chat)
        cli.accept()
        #expect(try await scene.until { try await scene.state(chat) == .running })
        guard case .draftSaved = try await write(scene, chat, "Meanwhile") else { return #expect(Bool(false)) }
        cli.fail(error)
        #expect(try await scene.until { try await scene.state(chat) == .failed })
        let state = try await scene.snapshot(chat)
        #expect(state.turn?.failure == failure)
        #expect(state.draft.draft?.text == (failure == .contextFull ? "Too much\n\nMeanwhile" : "Meanwhile"))
        // It is a message of its own, and the one that failed stays where it is.
        #expect(state.draft.draft?.id != receipt.messageID && state.page.entries.count == 1 && cli.prompts.count == 1)
        #expect(scene.store.readDraft(of: try scene.saved(chat)).value?.text == state.draft.draft?.text)
    }

    @Test func `a message that the CLI may have does not come back`() async throws {
        let scene = try scene(), chat = try await scene.chat(), (_, cli) = try await scene.send("Too much", to: chat)
        cli.refuseLate("contextWindowExceeded")
        #expect(try await scene.until { try await scene.state(chat) == .unknown })
        let state = try await scene.snapshot(chat)
        #expect(state.turn?.failure == .contextFull && state.draft.draft == nil)
    }

    // MARK: The state alone

    @Test func `what was going on when the service ended gets an end, and only once`() {
        let now = Date(timeIntervalSince1970: 100), operation = UUID()
        func outcome(isAttempted: Bool, marks: [ChatConversation.CompactionMark] = []) -> ChatCompaction.State? {
            let saved = ChatContextDesk.Saved(request: .init(id: operation, isAttempted: isAttempted, at: now))
            return ChatContextDesk(saved, marks: marks, at: now).saved.request?.outcome
        }
        let mark = ChatConversation.CompactionMark(sequence: 3, at: now, compaction: .init(id: operation, origin: .manual, state: .completed))
        #expect(outcome(isAttempted: false) == .failed && outcome(isAttempted: true) == .unknown)
        #expect(outcome(isAttempted: true, marks: [mark]) == .completed)

        var desk = ChatContextDesk(nil, marks: [], at: now)
        let isHeld = desk.hold(ChatDraft(chatID: UUID(), text: "Hello", updatedAt: now))
        #expect(!isHeld)
        let operations = (0..<5).map { _ in UUID() }
        for operation in operations {
            desk.start(operation, at: now)
            desk.update(ChatCompaction(id: operation, origin: .manual, state: .failed), at: now)
        }
        #expect(operations.allSatisfy(desk.knows) && !desk.knows(UUID()) && !desk.isActive)
    }
}
