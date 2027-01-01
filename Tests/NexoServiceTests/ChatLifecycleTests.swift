import Foundation
@testable import NexoChat
@testable import NexoChatStorage
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

/// How a chat ends: with the service, with its worktree, put away and deleted.
@Suite(.timeLimit(.minutes(2))) struct ChatLifecycleTests {
    /// Says what time it is for the service that nobody is looking at.
    private final class QuietClock: Sendable {
        private let passed = Mutex(Duration.zero)
        private let start = SuspendingClock.now
        func advance(by time: Duration) { passed.withLock { $0 += time } }
        var now: SuspendingClock.Instant { start + passed.withLock { $0 } }
    }

    private func core(
        _ chats: ChatDesk, factory: Factory = Factory(), idleTimeout: Duration = .seconds(60), clock: QuietClock? = nil,
        power: FakePower = FakePower(), onFinish: @escaping @Sendable () -> Void = {}
    ) -> ServiceCore {
        var timing = ServiceCore.Timing(quietCheck: .milliseconds(10))
        if let clock { timing.quietClock = { clock.now } }
        return ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: idleTimeout, timing: timing, onFinish: onFinish,
            power: power, opener: { _, folder, _, queue throws(NexoError) in factory.create(queue, folder: folder) },
            inspectFolder: { folder, _ in .ready(path: folder, git: .none) }, chats: chats
        )
    }

    /// A chat with a turn that the CLI works on.
    private func working(_ scene: ChatScene, _ chat: ChatDTO.Reference? = nil) async throws -> (ChatDTO.Reference, ChatDTO.Receipt, FakeChatCLI) {
        let chat = if let chat { chat } else { try await scene.chat() }
        let (receipt, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        #expect(try await scene.until { try await scene.state(chat) == .running })
        return (chat, receipt, cli)
    }

    /// The turn is over, and the subagent that it started is not.
    private func workingChild(_ scene: ChatScene) async throws -> (ChatDTO.Reference, FakeChatCLI) {
        let (chat, _, cli) = try await working(scene)
        cli.startChild()
        cli.complete()
        cli.childWorks()
        #expect(await scene.until { scene.desk.live.first?.chat.activity == .subagents })
        return (chat, cli)
    }

    private func quit(_ client: NexoClient, _ chats: [RunningChat] = [], saving: Bool = true) async throws -> QuitResult {
        try await client.request(.quit(confirmed: [], chats: chats.map(\.identity), saving: saving), as: QuitResult.self)
    }

    private func running(_ result: QuitResult) throws -> [RunningChat] {
        guard case .busy(let programs, let chats) = result else { throw NexoError.invalidResponse }
        #expect(programs.isEmpty)
        return chats
    }

    /// The answer of a chat is over, and its disk takes nothing. Nobody tries again by itself before the end of the test.
    private func unsaved() async throws -> (ChatScene, ChatDTO.Reference, FakeChatCLI, allow: @Sendable () -> Void) {
        var timing = ChatScene.timing
        timing.retry = .seconds(60)
        timing.save = .seconds(60)
        let scene = try ChatScene(timing: timing), (chat, _, cli) = try await working(scene)
        let folder = scene.service.appending(path: "chats/\(scene.project.uuidString.lowercased())/\(chat.id.uuidString.lowercased())").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        cli.startText()
        cli.endText("Not on the disk yet")
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        #expect(scene.desk.live.isEmpty)
        #expect(try scene.saved(chat).turns.last?.turn.state != .completed)
        return (scene, chat, cli, { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) })
    }

    private func entries(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    // MARK: Which ones are working

    @Test func `a turn, a question and a subagent are live, and nothing else is`() async throws {
        let scene = try ChatScene(), quiet = try await scene.chat()
        #expect(scene.desk.live.isEmpty)
        let (chat, receipt, cli) = try await working(scene)
        let live = try #require(scene.desk.live.first?.chat)
        #expect(live.identity.chat == chat && live.identity.turn == receipt.turnID && live.activity == .working)
        #expect(live.provider == .codex && live.title == "Hello" && live.folder == scene.folder.path)
        #expect(scene.desk.live.count == 1 && quiet != chat)
        cli.ask()
        #expect(await scene.until { scene.desk.live.first?.chat.activity == .waiting })
        // It is the same work that the person saw.
        #expect(scene.desk.live.first?.chat.identity == live.identity)
        cli.startChild()
        cli.complete()
        #expect(await scene.until { scene.desk.live.isEmpty })
        // Nobody knew of it at the end of the turn, and now the CLI says that it works.
        cli.childWorks()
        #expect(await scene.until { scene.desk.live.first?.chat.activity == .subagents })
        #expect(try await scene.snapshot(chat).summary.isActive)
        cli.childEnds()
        #expect(await scene.until { scene.desk.live.isEmpty })
        #expect(!cli.hasEnded)
    }

    @Test func `a process that dies takes its subagents from the list and from the screen`() async throws {
        let scene = try ChatScene(), (chat, cli) = try await workingChild(scene)
        #expect(try await scene.snapshot(chat).summary.isActive)
        cli.stop()
        #expect(await scene.until { scene.desk.live.isEmpty })
        // Whoever has it open hears of it, without asking.
        #expect(await scene.until {
            scene.screen.updates.reversed().lazy.compactMap { if case .summary(let summary) = $0.change { summary.isActive } else { nil } }.first == false
        })
    }

    /// The numbers of a conversation end exactly where its subagent works again, or only after that, where its process dies.
    @Test(arguments: [false, true])
    func `a subagent is not working because of what the conversation could not take`(isTaken: Bool) async throws {
        let scene = try ChatScene(), long = try await scene.chat()
        // How many it takes until it works again, and that one.
        let (chat, cli) = try await workingChild(scene)
        let entries = try await scene.snapshot(chat).page.entries
        let used = try #require(entries.map(\.changedAt).max()) - (isTaken ? 0 : 1), head = scene.url(long, "chat.json")
        try #require(try scene.saved(long).lastSequence == 0 && !cli.hasEnded)
        let json = try String(contentsOf: head, encoding: .utf8)
        let changed = json.replacing(/"lastSequence" ?: ?0/, with: "\"lastSequence\":\(ChatLimits.lastNumber - used)")
        try #require(changed != json)
        try Data(changed.utf8).write(to: head)

        let runtime = FakeChatRuntime(), desk = scene.nextDesk(runtime), screen = FakeChatWindow()
        func summaries() -> [Bool] { screen.updates.compactMap { if case .summary(let summary) = $0.change { summary.isActive } else { nil } } }
        _ = try await scene.snapshot(long, desk, on: screen)
        guard case .sent = try await scene.ask(.send(long, ChatDTO.Draft(text: "Hello")), desk, on: screen) else { return #expect(Bool(false)) }
        #expect(await scene.until { runtime.clis.last?.prompts.count == 1 })
        let last = try #require(runtime.clis.last)
        last.accept()
        last.startChild()
        last.complete()
        #expect(try await scene.until { try scene.saved(long).turns.last?.turn.state == .completed && summaries().last == false })
        let seen = summaries().count
        if !isTaken {
            #expect(try await scene.until { try scene.saved(long).lastSequence == ChatLimits.lastNumber })
            #expect(!last.hasEnded)
        }
        last.childWorks()
        if isTaken {
            #expect(await scene.until { desk.live.first?.chat.activity == .subagents })
            #expect(try await scene.until { try scene.saved(long).lastSequence == ChatLimits.lastNumber })
            #expect(!last.hasEnded && summaries().last == true)
            last.stop()
        }
        #expect(await scene.until { last.hasEnded && desk.live.isEmpty })
        #expect(await scene.until { screen.updates.contains { if case .connection(.closed, _) = $0.change { true } else { false } } })
        #expect(Array(summaries().dropFirst(seen)) == (isTaken ? [true, false] : []))
    }

    @Test func `the process stays open while a subagent works, and rests after it`() async throws {
        var timing = ChatScene.timing
        timing.idle = .milliseconds(50)
        let scene = try ChatScene(runtime: FakeChatRuntime(capacity: 1), timing: timing), (chat, _, cli) = try await working(scene)
        cli.startChild()
        cli.complete()
        cli.childWorks()
        #expect(await scene.until { scene.desk.live.first?.chat.activity == .subagents })
        try await Task.sleep(for: .milliseconds(200))
        #expect(!cli.hasEnded)
        // Nor for another chat, or for another choice.
        let other = try await scene.chat()
        #expect(try await scene.ask(.send(other, ChatDTO.Draft(text: "Hi"))) == .refused(.limitExceeded))
        let chosen = try await scene.snapshot(chat).selection
        #expect(try await scene.ask(.select(
            chat, try #require(chosen.desired), operation: UUID(), expecting: chosen.revision, isFullAccessConfirmed: false
        )) == .refused(.turnActive))
        cli.childEnds()
        #expect(await scene.until { cli.hasEnded })
    }

    // MARK: Quitting

    @Test func `quitting tells of the chats, and a turn that came after the question is asked about again`() async throws {
        let scene = try ChatScene(), finished = Flag(), core = core(scene.desk, onFinish: { finished.set() }), (client, _) = try window(core)
        let (first, _, cli) = try await working(scene)
        let seen = try running(try await quit(client))
        #expect(seen.map(\.identity.chat) == [first])
        // While the person reads, this one ends and goes on with something else.
        cli.complete()
        #expect(try await scene.until { try await scene.state(first) == .completed })
        let (_, again) = try await scene.send("More", to: first)
        let now = try running(try await quit(client, seen))
        #expect(now.map(\.identity.chat) == [first] && now[0].identity.turn != seen[0].identity.turn)
        #expect(!finished.isSet && !again.hasEnded)
        #expect(try await quit(client, now) == .ended)
        #expect(await waitUntil { finished.isSet })
        #expect(again.hasEnded)
    }

    @Test func `ending everything stops the CLI, and keeps what it said and how it stopped`() async throws {
        let scene = try ChatScene(timing: ChatScene.patientTiming), finished = Flag()
        let core = core(scene.desk, onFinish: { finished.set() }), (client, _) = try window(core)
        let (chat, _, cli) = try await working(scene)
        cli.startText()
        cli.endText("Half of it")
        #expect(try await scene.until { try await scene.snapshot(chat).page.entries.count == 2 })
        #expect(try await quit(client, scene.desk.live.map(\.chat)) == .ended)
        #expect(await waitUntil { cli.lines.contains { $0.contains("turn/interrupt") } })
        cli.complete("interrupted")
        #expect(await waitUntil { finished.isSet })
        #expect(cli.hasEnded)
        let saved = try scene.saved(chat)
        #expect(saved.turns.last?.turn.state == .interrupted && saved.turns.last?.entries.count == 2)
        // The next service goes on in the same conversation.
        let next = scene.nextDesk()
        #expect(try await scene.snapshot(chat, next, on: FakeChatWindow()).continuity == .resumable)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "More"))) == .refused(.serviceUnavailable))
    }

    @Test func `nothing ends when a chat cannot be saved, unless the person leaves without saving`() async throws {
        var timing = ChatScene.timing
        timing.retry = .seconds(60)
        timing.save = .seconds(60)
        let scene = try ChatScene(timing: timing), finished = Flag(), core = core(scene.desk, onFinish: { finished.set() })
        let (client, _) = try window(core), (chat, _, cli) = try await working(scene)
        let turns = scene.service.appending(path: "chats/\(scene.project.uuidString.lowercased())/\(chat.id.uuidString.lowercased())")
        cli.startText()
        cli.endText("Not on the disk yet")
        #expect(try await scene.until { try await scene.snapshot(chat).page.entries.count == 2 })
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: turns.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: turns.path) }
        let seen = scene.desk.live.map(\.chat)
        await #expect(throws: NexoError.chatNotSaved) { try await quit(client, seen) }
        #expect(!finished.isSet && !cli.hasEnded && scene.desk.live.count == 1)
        // The disk takes it again, and the person had already said not to save.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: turns.path)
        let before = try scene.saved(chat)
        #expect(try await quit(client, seen, saving: false) == .ended)
        #expect(await waitUntil { finished.isSet })
        #expect(cli.hasEnded)
        #expect(try scene.saved(chat) == before && before.turns.last?.entries.count == 1)
    }

    @Test func `nobody looking, the service ends only after its chats are on the disk`() async throws {
        let (scene, chat, cli, allow) = try await unsaved(), finished = Flag(), clock = QuietClock()
        defer { allow() }
        let core = core(scene.desk, idleTimeout: .milliseconds(10), clock: clock, onFinish: { finished.set() })
        let (client, serving) = try windowToClose(core)
        client.close()
        await serving.value
        try await Task.sleep(for: .milliseconds(50))
        clock.advance(by: .seconds(3600))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!finished.isSet && !cli.hasEnded)
        allow()
        #expect(await waitUntil { finished.isSet })
        #expect(cli.hasEnded)
        #expect(try scene.saved(chat).turns.last?.turn.state == .completed)
    }

    @Test func `the order to end is refused while a chat is not on the disk`() async throws {
        let (scene, chat, cli, allow) = try await unsaved(), finished = Flag()
        defer { allow() }
        let core = core(scene.desk, onFinish: { finished.set() }), (client, _) = try window(core)
        await #expect(throws: NexoError.chatNotSaved) { try await client.request(.shutdownService, as: Done.self) }
        #expect(!finished.isSet && !cli.hasEnded)
        allow()
        _ = try await client.request(.shutdownService, as: Done.self)
        #expect(await waitUntil { finished.isSet })
        #expect(cli.hasEnded)
        #expect(try scene.saved(chat).turns.last?.turn.state == .completed)
    }

    @Test func `plugged in, the Mac stays awake while a chat works, with no window and no terminal`() async throws {
        let scene = try ChatScene(), power = FakePower(pluggedIn: true), core = core(scene.desk, power: power)
        let (client, serving) = try windowToClose(core)
        client.close()
        await serving.value
        #expect(power.active == 0)
        let (chat, _, cli) = try await working(scene)
        #expect(await waitUntil { power.active == 1 })
        // On battery it never does, and it does again when the cable is back.
        power.change(pluggedIn: false)
        #expect(await waitUntil { power.active == 0 })
        power.change(pluggedIn: true)
        #expect(await waitUntil { power.active == 1 })
        cli.complete()
        #expect(await waitUntil { power.active == 0 })
        try await scene.send("More", to: chat)
        #expect(await waitUntil { power.active == 1 })
        await core.prepareToExit()
        #expect(power.active == 0)
    }

    @Test func `left running, a chat and its question stay with no window at all`() async throws {
        let scene = try ChatScene(), finished = Flag(), clock = QuietClock()
        let core = core(scene.desk, idleTimeout: .milliseconds(10), clock: clock, onFinish: { finished.set() })
        let (client, serving) = try windowToClose(core), (chat, _, cli) = try await working(scene)
        guard case .snapshot = try await client.chat(.attach(chat)) else { return #expect(Bool(false)) }
        cli.ask()
        #expect(await scene.until { scene.desk.live.first?.chat.activity == .waiting })
        client.close()
        await serving.value
        clock.advance(by: .seconds(3600))
        try await Task.sleep(for: .milliseconds(200))
        #expect(!finished.isSet && !cli.hasEnded)
        #expect(try await scene.snapshot(chat, on: FakeChatWindow()).questions.count == 1)
    }

    @Test func `half an hour counts only after the last chat and the last program`() async throws {
        let scene = try ChatScene(), finished = Flag(), clock = QuietClock(), factory = Factory()
        let core = core(scene.desk, factory: factory, idleTimeout: .milliseconds(10), clock: clock, onFinish: { finished.set() })
        let (client, serving) = try windowToClose(core), (chat, _, cli) = try await working(scene)
        _ = try await open(client)
        factory.created[0].inBackground = true
        client.close()
        await serving.value
        func passes(_ time: Duration) async throws {
            clock.advance(by: time)
            try await Task.sleep(for: .milliseconds(150))
        }
        try await passes(.seconds(31 * 60))
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        // The program is still there.
        try await passes(.seconds(31 * 60))
        #expect(!finished.isSet)
        factory.created[0].inBackground = false
        try await passes(.zero)
        try await passes(.seconds(29 * 60))
        #expect(!finished.isSet && !cli.hasEnded)
        // A turn that nobody asked about starts it all again, even one that is over between two looks.
        let (_, again) = try await scene.send("More", to: chat)
        again.accept()
        again.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        try await passes(.zero)
        try await passes(.seconds(29 * 60))
        #expect(!finished.isSet)
        clock.advance(by: .seconds(60))
        #expect(await waitUntil { finished.isSet })
        #expect(again.hasEnded && factory.created[0].terminated)
        #expect(try await scene.snapshot(chat, scene.nextDesk(), on: FakeChatWindow()).continuity == .resumable)
    }

    // MARK: Another build

    @Test func `a service of before ends only with the chats that were seen`() async throws {
        let scene = try ChatScene(), finished = Flag(), core = core(scene.desk, onFinish: { finished.set() })
        let (chat, _, cli) = try await working(scene)
        #expect(await core.endForReplacement(authorizedBy: { [] }) == .notAuthorized)
        let before = await core.replacementSnapshot()
        #expect(before.chats == Set(scene.desk.live.map(\.chat.identity)) && before.chats.count == 1)
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        let (_, again) = try await scene.send("More", to: chat)
        #expect(await core.endForReplacement(authorizedBy: { [before] }) == .notAuthorized)
        #expect(!finished.isSet && !again.hasEnded)
        let after = await core.replacementSnapshot()
        #expect(await core.endForReplacement(authorizedBy: { [after, before] }) == .notAuthorized)
        #expect(await core.endForReplacement(authorizedBy: { [after] }) == .ended)
        #expect(await waitUntil { finished.isSet })
        #expect(again.hasEnded)
    }

    // MARK: Worktrees

    @Test func `no turn starts in a worktree that is leaving, and a CLI with nothing to do leaves it`() async throws {
        let tree = TestFolder.new("chat-tree")
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
        let path = try #require(GitCommand.resolved(tree.path)), identity = "feat@1.2"
        let scene = try ChatScene(worktrees: .repository([
            Worktree(path: path, branch: "feat", commit: String(repeating: "0a", count: 20), identity: identity),
        ], .complete))
        let leaving = ChatGauge.Place(worktree: identity, folder: path)
        let place = ChatDTO.Place.project(scene.project, worktree: identity), chat = try await scene.chat(place: place)
        let (_, _, cli) = try await working(scene, chat), (_, _, beside) = try await working(scene)
        #expect(Set(scene.desk.live.map(\.worktree)) == [identity, nil])
        // It is working, and nobody ends that for a folder.
        #expect(await !scene.desk.startLeaving(leaving) { _ in false })
        scene.desk.endLeaving(leaving)
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        #expect(await scene.desk.startLeaving(leaving) { _ in false })
        #expect(cli.hasEnded && !beside.hasEnded)
        #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "More"))) == .refused(.placeUnavailable))
        #expect(try scene.saved(chat).turns.count == 1)
        scene.desk.endLeaving(leaving)
        try await scene.send("More", to: chat)
    }

    /// Nobody could tell its worktree, and its project is a folder in the one that leaves.
    @Test(arguments: [true, false])
    func `a chat in a folder of the worktree leaves with it`(isWritten: Bool) async throws {
        let scene = try ChatScene(), (chat, _, cli) = try await working(scene)
        // In the second one only the disk knows that it is the same place.
        let leaving = ChatGauge.Place(worktree: nil, folder: isWritten ? scene.base.path : "/another/way"), folder = scene.folder.path
        let isInside = { @Sendable (asked: String) async in !isWritten && asked == folder }
        #expect(await !scene.desk.startLeaving(leaving, isInside: isInside))
        scene.desk.endLeaving(leaving)
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        #expect(await scene.desk.startLeaving(leaving, isInside: isInside))
        #expect(cli.hasEnded)
        if isWritten { #expect(try await scene.ask(.send(chat, ChatDTO.Draft(text: "More"))) == .refused(.placeUnavailable)) }
        scene.desk.endLeaving(leaving)
        try await scene.send("More", to: chat)
    }

    // MARK: Putting away

    @Test func `a chat is put away and comes back, also in the next service`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), before = try scene.saved(chat).record
        guard case .chat(let away) = try await scene.ask(.archive(chat, isArchived: true, isConfirmed: false)) else { return #expect(Bool(false)) }
        #expect(away.isArchived && away.updatedAt == before.updatedAt)
        #expect(try await scene.ask(.archive(chat, isArchived: true, isConfirmed: false)) == .chat(away))
        guard case .list(let list) = try await scene.ask(.list(project: scene.project, after: nil), scene.nextDesk()) else { return #expect(Bool(false)) }
        #expect(list.chats.map(\.isArchived) == [true])
        guard case .chat(let back) = try await scene.ask(.archive(chat, isArchived: false, isConfirmed: false)) else { return #expect(Bool(false)) }
        #expect(!back.isArchived)
        #expect(try !scene.saved(chat).record.isArchived)
    }

    @Test func `a chat that works is put away only after it stopped`() async throws {
        let scene = try ChatScene(timing: ChatScene.patientTiming), (chat, _, cli) = try await working(scene)
        #expect(try await scene.ask(.archive(chat, isArchived: true, isConfirmed: false)) == .refused(.confirmationRequired))
        #expect(!cli.lines.contains { $0.contains("turn/interrupt") } && !cli.hasEnded)
        let other = FakeChatWindow(), archiving = Task { try await scene.ask(.archive(chat, isArchived: true, isConfirmed: true), on: other) }
        #expect(await scene.until { cli.lines.contains { $0.contains("turn/interrupt") } })
        cli.complete("interrupted")
        guard case .chat(let away) = try await archiving.value else { return #expect(Bool(false)) }
        #expect(away.isArchived && !away.isActive && cli.hasEnded)
        #expect(try await scene.state(chat) == .interrupted)
    }

    @Test(arguments: [true, false])
    func `in doubt, a chat is neither put away nor deleted`(_ deletes: Bool) async throws {
        let scene = try ChatScene(), request = { (chat: ChatDTO.Reference) -> ChatRequest in
            deletes ? .delete(chat, isConfirmed: true) : .archive(chat, isArchived: true, isConfirmed: true)
        }
        // The CLI never says that it stopped.
        let (silent, _, cli) = try await working(scene)
        #expect(try await scene.ask(request(silent)) == .refused(.stopUnconfirmed))
        #expect(await scene.until { cli.hasEnded })
        // It does, and the system does not say that all it started is gone.
        scene.runtime.behave { $0.leavesDoubt = true }
        let (chat, doubtful) = try await workingChild(scene)
        #expect(try await scene.ask(request(chat)) == .refused(.stopUnconfirmed))
        #expect(await scene.until { doubtful.hasEnded })
        for chat in [silent, chat] { #expect(try !scene.saved(chat).record.isArchived) }
        guard case .list(let list) = try await scene.ask(.list(project: scene.project, after: nil)) else { return #expect(Bool(false)) }
        #expect(Set(list.chats.map(\.chat)) == [silent, chat] && list.chats.allSatisfy { !$0.isActive })
        // By now nothing of them is going on.
        for chat in [silent, chat] {
            if case .refused(let refusal) = try await scene.ask(request(chat)) { Issue.record("\(refusal)") }
        }
    }

    // MARK: Deleting

    @Test func `a deleted chat leaves nothing of it, and everything else stays`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), other = try await scene.chat()
        try scene.file("keep.txt")
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        let revision = try await scene.snapshot(chat).draft.revision
        guard case .draftSaved = try await scene.ask(.saveDraft(chat, ChatDTO.Draft(text: "later"), expecting: revision)) else { return #expect(Bool(false)) }
        guard case .attached = try await scene.ask(.attachFile(chat, path: scene.folder.path + "/keep.txt", mediaType: "text/plain")) else { return #expect(Bool(false)) }
        let deleted = ChatReply.deleted(.init(isComplete: true, session: .kept))
        #expect(try await scene.ask(.delete(chat, isConfirmed: false)) == deleted)
        #expect(cli.hasEnded)
        // Whoever had it open asks again, and hears that it is gone.
        #expect(scene.screen.updates.last?.change == .resync)
        #expect(try await scene.ask(.attach(chat)) == .refused(.unknownChat))
        #expect(try await scene.ask(.delete(chat, isConfirmed: false)) == deleted)
        #expect(entries(scene.service.appending(path: "chats/\(scene.project.uuidString.lowercased())")) == [other.id.uuidString.lowercased()])
        #expect(entries(scene.folder) == ["keep.txt"])
        // It was the only one in that conversation of the CLI, and the other one never had any.
        #expect(try await scene.ask(.delete(other, isConfirmed: false)) == .deleted(.init(isComplete: true, session: .none)))
    }

    @Test func `a session that another chat has is told apart`() async throws {
        let scene = try ChatScene()
        for _ in 0..<2 {
            let (chat, _, cli) = try await working(scene)
            cli.complete()
            #expect(try await scene.until { try await scene.state(chat) == .completed })
        }
        guard case .list(let list) = try await scene.ask(.list(project: scene.project, after: nil)) else { return #expect(Bool(false)) }
        // Both are in the one that this CLI always says.
        #expect(try await scene.ask(.delete(list.chats[0].chat, isConfirmed: false)) == .deleted(.init(isComplete: true, session: .shared)))
        #expect(try await scene.ask(.delete(list.chats[1].chat, isConfirmed: false)) == .deleted(.init(isComplete: true, session: .kept)))
    }

    @Test func `a chat that works is deleted only when the person says so, and after it stopped`() async throws {
        let scene = try ChatScene(timing: ChatScene.patientTiming), (chat, _, cli) = try await working(scene)
        cli.ask()
        #expect(await scene.until { scene.desk.live.first?.chat.activity == .waiting })
        #expect(try await scene.ask(.delete(chat, isConfirmed: false)) == .refused(.confirmationRequired))
        #expect(!cli.hasEnded)
        let deleting = Task { try await scene.ask(.delete(chat, isConfirmed: true), on: FakeChatWindow()) }
        #expect(await scene.until { cli.lines.contains { $0.contains("turn/interrupt") } })
        #expect(scene.store.read(chat.id, in: scene.project) != .missing)
        cli.complete("interrupted")
        #expect(try await deleting.value == .deleted(.init(isComplete: true, session: .kept)))
        #expect(cli.hasEnded && scene.desk.live.isEmpty && scene.store.read(chat.id, in: scene.project) == .missing)
    }

    @Test func `a subagent that works also needs the person, after the answer is over`() async throws {
        let scene = try ChatScene(), (chat, cli) = try await workingChild(scene)
        #expect(try await scene.ask(.delete(chat, isConfirmed: false)) == .refused(.confirmationRequired))
        #expect(try await scene.ask(.archive(chat, isArchived: true, isConfirmed: false)) == .refused(.confirmationRequired))
        #expect(!cli.hasEnded)
        #expect(try await scene.ask(.delete(chat, isConfirmed: true)) == .deleted(.init(isComplete: true, session: .kept)))
        #expect(cli.hasEnded && scene.desk.live.isEmpty)
    }

    @Test func `what nobody can read stays as it is, and is not tried again`() async throws {
        let scene = try ChatScene(), newer = try await scene.chat(), linked = try await scene.chat(), next = scene.nextDesk()
        let chats = scene.service.appending(path: "chats/\(scene.project.uuidString.lowercased())")
        let head = chats.appending(path: "\(newer.id.uuidString.lowercased())/chat.json")
        let json = try String(contentsOf: head, encoding: .utf8)
        let changed = json.replacing(/"version" ?: ?[0-9]+/, with: #""version":999"#)
        try #require(changed != json)
        try Data(changed.utf8).write(to: head)
        let folder = chats.appending(path: linked.id.uuidString.lowercased()), away = scene.base.appending(path: "away")
        try FileManager.default.moveItem(at: folder, to: away)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: away)
        let before = entries(away)
        #expect(try await scene.ask(.delete(newer, isConfirmed: true), next) == .refused(.newerVersion))
        #expect(try await scene.ask(.delete(linked, isConfirmed: true), next) == .refused(.unreadable))
        scene.store.removeLeftovers()
        #expect(try String(contentsOf: head, encoding: .utf8) == changed && entries(away) == before)
        guard case .list(let list) = try await scene.ask(.list(project: scene.project, after: nil), next) else { return #expect(Bool(false)) }
        #expect(list.newer == 1 && list.unreadable == 1)
    }

    @Test func `what the disk kept is out of the list, and goes away with the next service`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(place: .noProject)
        let (_, cli) = try await scene.send("Hello", to: chat)
        cli.accept()
        cli.complete()
        #expect(try await scene.until { try await scene.state(chat) == .completed })
        // What the CLI left there and only the person could delete.
        let own = URL(filePath: cli.launch.directory), stuck = own.appending(path: "stuck")
        try FileManager.default.createDirectory(at: stuck, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: stuck.appending(path: "file"))
        chmod(stuck.path, 0o500)
        #expect(try await scene.ask(.delete(chat, isConfirmed: false)) == .deleted(.init(isComplete: false, session: .kept)))
        #expect(!FileManager.default.fileExists(atPath: own.path))
        #expect(try await scene.ask(.attach(chat)) == .refused(.unknownChat))
        #expect(try await scene.ask(.list(project: nil, after: nil)) == .list(.init(chats: [])))
        // Nobody makes it again with the same name meanwhile.
        #expect(try await scene.ask(.open(id: chat.id, place: .noProject, provider: .codex)) == .refused(.unknownChat))
        #expect(try await scene.ask(.delete(chat, isConfirmed: false)) == .deleted(.init(isComplete: false, session: .kept)))

        let folders = scene.service.appending(path: "chat-folders")
        for name in entries(folders) { chmod(folders.appending(path: name + "/stuck").path, 0o700) }
        #expect(try await scene.ask(.list(project: nil, after: nil), scene.nextDesk()) == .list(.init(chats: [])))
        #expect(entries(folders).isEmpty)
        #expect(entries(scene.service.appending(path: "chats/\(ChatPlaces.noProject.uuidString.lowercased())")).isEmpty)
    }

    @Test func `a deletion that the service did not finish is finished by the next one`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat(), other = try await scene.chat()
        let chats = scene.service.appending(path: "chats/\(scene.project.uuidString.lowercased())")
        // Only the intention got to the disk.
        try Data().write(to: chats.appending(path: "\(chat.id.uuidString.lowercased())/removed"))
        #expect(scene.store.read(chat.id, in: scene.project) == .missing)
        guard case .list(let list) = try await scene.ask(.list(project: scene.project, after: nil), scene.nextDesk()) else { return #expect(Bool(false)) }
        #expect(list.chats.map(\.chat) == [other] && entries(chats) == [other.id.uuidString.lowercased()])
    }

    @Test func `the folder of a chat without a project goes with it, and no other does`() async throws {
        let scene = try ChatScene()
        try scene.file("keep.txt")
        var folders: [String] = [], chats: [ChatDTO.Reference] = []
        for _ in 0..<2 {
            let chat = try await scene.chat(place: .noProject), (_, cli) = try await scene.send("Hello", to: chat)
            cli.accept()
            cli.complete()
            #expect(try await scene.until { try await scene.state(chat) == .completed })
            try Data("x".utf8).write(to: URL(filePath: cli.launch.directory + "/made.txt"))
            folders.append(cli.launch.directory)
            chats.append(chat)
        }
        #expect(try await scene.ask(.delete(chats[0], isConfirmed: false)) == .deleted(.init(isComplete: true, session: .shared)))
        #expect(!FileManager.default.fileExists(atPath: folders[0]))
        #expect(entries(URL(filePath: folders[1])) == ["made.txt"] && entries(scene.folder) == ["keep.txt"])
    }

    @Test func `when the disk refuses the intention nothing is deleted, and the chat goes on`() async throws {
        let scene = try ChatScene(), chat = try await scene.chat()
        let folder = scene.service.appending(path: "chats/\(scene.project.uuidString.lowercased())/\(chat.id.uuidString.lowercased())")
        chmod(folder.path, 0o500)
        #expect(try await scene.ask(.delete(chat, isConfirmed: false)) == .refused(.storageFailed))
        chmod(folder.path, 0o700)
        #expect(!entries(folder).contains("removed"))
        try await scene.send("Hello", to: chat)
    }
}
