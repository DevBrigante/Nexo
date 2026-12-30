import Dispatch
import Foundation
import NexoProcess
import NexoProtocol
import Synchronization

/// The socket of the agents: what was said in a terminal before, for the agent that is there now, which conversation that agent is
/// in, and what it asks and answers through a wire. Nothing here gets to the requests of the window.
///
/// One request in each connection. The service finds out by itself which terminal it came from, writes the text, asks the person,
/// and only then lets it go. All the reading happens away from the queue of the terminals.
final class AgentDoor: Sendable {
    struct Limits: Sendable {
        /// Each one may be waiting for the person, or for another agent.
        var connections = 16
        /// The hooks that wait for a question, one for each Claude Code that is doing nothing.
        var listeners = 64
        /// How many threads may be in the disk.
        var readings = 3
        var firstFrame = Duration.seconds(5)
        /// For the request of who finds no place, and then for the answer to be taken.
        var refusal = Duration.seconds(1)
        /// To find the files of the conversations.
        var search = Duration.seconds(2)
        /// For a server of Codex to open and to tell whose the time was that nobody followed.
        var unfollowed = Duration.seconds(5)
        /// To ask Git, and then to have the whole text.
        var git = Duration.seconds(5)
        var writing = Duration.seconds(15)
        /// Until the agent takes the answer.
        var farewell = Duration.seconds(10)
        /// In bytes of UTF-8. A page is at most this, and what comes much larger is a mistake that does not leave.
        var page = 24_000
        var largestPage = 64 << 10
    }

    /// What the system and the disk tell.
    struct Sources: Sendable {
        /// Who is on the other side.
        var peer: @Sendable (Channel) -> ProcessToken?
        var caller: @Sendable (pid_t, [AgentCaller.Shell], [LinkedCodex]) -> Result<AgentCaller, AgentCaller.Refusal>
        var conversations: @Sendable ([PastConversation], [SilentSession], GitCommand.Deadline, GitCommand.Stop)
            -> Result<FoundConversations, AgentFailure>
        var files: @Sendable (_ folder: String, _ since: Date, GitCommand.Deadline, GitCommand.Stop)
            -> Result<FolderChanges, AgentFailure>
        /// The conversations that each one was in.
        var unfollowed: @Sendable ([UnfollowedCodex], GitCommand.Deadline, GitCommand.Stop) -> FollowedWork = { _, _, _ in
            FollowedWork(isMissing: true)
        }
        /// The same as `caller`, for who only waits for a question.
        var hook: @Sendable (pid_t, [AgentCaller.Shell]) -> Result<AgentCaller, AgentCaller.Refusal> = { _, _ in .failure(.outside) }
        /// Whether who waits runs the helper of this very app, and not something else that Claude Code started.
        var isHelper: @Sendable (Channel) -> Bool = { _ in false }

        static func local(_ finder: ConversationFinder = .ofAccount(), helper: CodeHash? = nil) -> Sources {
            Sources(
                peer: { $0.ownPeer },
                caller: { pid, shells, linked in
                    do throws(AgentCaller.Refusal) {
                        return .success(try AgentCaller.find(pid, among: shells, linked: linked))
                    } catch {
                        return .failure(error)
                    }
                },
                conversations: { conversations, silent, deadline, stop in
                    do throws(AgentFailure) {
                        return .success(try finder.find(conversations, silent: silent) {
                            stop.isAsked || deadline.remaining() <= 0
                        })
                    } catch {
                        return .failure(error)
                    }
                },
                files: { folder, start, deadline, stop in
                    do throws(AgentFailure) {
                        guard let git = GitCommand() else { throw AgentFailure(.filesUnreadable) }
                        return .success(try ChangedFiles(git: git, stop: stop).list(in: folder, since: start, until: deadline))
                    } catch {
                        return .failure(error)
                    }
                },
                unfollowed: { passages, deadline, stop in
                    finder.codex?.follow(passages, until: deadline, stop: stop) ?? FollowedWork(isMissing: true)
                },
                hook: { pid, shells in
                    do throws(AgentCaller.Refusal) { return .success(try AgentCaller.findHook(pid, among: shells)) } catch {
                        return .failure(error)
                    }
                },
                isHelper: { channel in helper.map(channel.isPeer) ?? false }
            )
        }
    }

    private let core: ServiceCore
    private let writer: (any HandoffWriting)?
    private let limits: Limits
    private let sources: Sources
    /// For what is read. It stops while the Mac sleeps.
    private let clock: any Clock<Duration>
    /// A conversation that an agent said and the terminal kept. Only the tests listen.
    private let onNotice: @Sendable (UUID) -> Void
    /// One look at a time: a flood of requests takes one thread.
    private let looking = DispatchQueue(label: "nexo.agent-caller")
    private let disk = DispatchQueue(label: "nexo.handoff", attributes: .concurrent)
    private let connections = Mutex(0)
    /// How many have a place now.
    var placesTaken: Int { connections.withLock { $0 } }
    private let refusals = Mutex(0)
    private let listeners = Mutex(0)
    private let readings = Mutex(0)

    /// Without a `writer`, nobody is asked, nothing is read, and every request that is recognized gets `unavailable`.
    init(
        core: ServiceCore, writer: (any HandoffWriting)? = nil, limits: Limits = Limits(), sources: Sources = .local(),
        clock: any Clock<Duration> = SuspendingClock(), onNotice: @escaping @Sendable (UUID) -> Void = { _ in }
    ) {
        self.core = core
        self.writer = writer
        self.limits = limits
        self.sources = sources
        self.clock = clock
        self.onNotice = onNotice
    }

    /// Takes ownership of the descriptor. Returns when the connection is over.
    func receive(_ descriptor: Int32) async {
        let channel = Channel(descriptor: descriptor, inputLimit: AgentMessage.requestLimit)
        let hasRoom = connections.withLock { count in
            guard count < limits.connections else { return false }
            count += 1
            return true
        }
        guard hasRoom else { return await refuse(channel) }
        let isListening = await serve(channel)
        connections.withLock { $0 -= 1 }
        if let isListening { await listen(isListening, channel) }
    }

    /// Closing before the request arrives would take the answer away from who is still sending it. There is little time for that,
    /// and only for as many as the ones that have a place.
    private func refuse(_ channel: Channel) async {
        let hasRoom = refusals.withLock { count in
            guard count < limits.connections else { return false }
            count += 1
            return true
        }
        guard hasRoom else { return channel.close() }
        let first = Task { try? await channel.next() }
        if let asked = await Self.wait(for: first, limits.refusal, closing: channel), let answer = Self.tooMany(for: asked) {
            channel.send(answer)
            let end = Task { _ = try? await channel.next() }
            await Self.wait(for: end, limits.refusal, closing: channel)
        }
        channel.close()
        refusals.withLock { $0 -= 1 }
    }

    /// In the words of whoever asked: the two answers have a refusal, and each side only reads its own.
    private static func tooMany(for asked: Frame) -> Frame? {
        if AgentMessage.isOfCodex(asked) { return try? AgentMessage.encode(CodexAnswer.refused(.tooMany)) }
        return try? AgentMessage.encode(AgentAnswer.refused(.tooMany))
    }

    /// The request of who only waits for a question comes back, with the channel still open: that takes no place from the others.
    private func serve(_ channel: Channel) async -> Frame? {
        let first = Task { try? await channel.next() }
        guard let frame = await Self.wait(for: first, limits.firstFrame, closing: channel) else {
            channel.close()
            return nil
        }
        if AgentMessage.isListening(frame) { return frame }

        let work = Task { () -> Frame? in
            if AgentMessage.isOfCodex(frame) { return try? AgentMessage.encode(await CodexDoor(core, sources.peer).answer(frame, channel)) }
            return try? AgentMessage.encode(await self.answer(frame, channel))
        }
        // The other side left, or sent something else, which it has no reason to.
        let end = Task {
            _ = try? await channel.next()
            work.cancel()
        }
        let answer = await work.value
        if !work.isCancelled, let answer {
            channel.send(answer)
            // It looks at who answered before it leaves.
            _ = await Self.wait(for: end, limits.farewell, closing: channel)
        }
        channel.close()
        await end.value
        return nil
    }

    /// The hook of Claude Code, for as long as there is nothing to say to it. One that is not recognized ends at once.
    private func listen(_ frame: Frame, _ channel: Channel) async {
        defer { channel.close() }
        let hasRoom = listeners.withLock { count in
            guard count < limits.listeners else { return false }
            count += 1
            return true
        }
        guard hasRoom else { return }
        defer { listeners.withLock { $0 -= 1 } }
        // It only says that it got the question. Whatever else comes, or its end, is not that.
        let receipt = Task { try? await channel.next() }
        let work = Task { () -> (ProcessToken, AgentCaller, CodexServers.Message)? in
            do throws(AgentFailure) {
                let (peer, caller) = try await recognize(channel, isHook: true)
                guard try AgentMessage.readRequest(frame).get() == .listen, let message = try await core.listen(caller, UUID()) else { return nil }
                return (peer, caller, message)
            } catch {
                return nil
            }
        }
        let end = Task {
            _ = await receipt.value
            work.cancel()
        }
        guard let (peer, caller, message) = await work.value else {
            channel.close()
            return await end.value
        }
        // As with any text, right before it leaves.
        if let last = try? await recognize(channel, isHook: true), last == (peer, caller),
           let answer = try? AgentMessage.encode(.woken(message.text)), await core.mayGo(message.id) {
            channel.send(answer)
            let isTaken = await Self.wait(for: receipt, limits.farewell, closing: channel) == AgentMessage.taken
            await core.handedOver(message.id, isTaken ? .taken : .untold)
        } else {
            await core.handedOver(message.id, .notSent)
            channel.close()
        }
        await end.value
    }

    /// Closing the channel ends the task.
    private static func wait<Value: Sendable>(for task: Task<Value, Never>, _ limit: Duration, closing channel: Channel) async -> Value {
        let timer = Task {
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { channel.close() }
        }
        defer { timer.cancel() }
        return await task.value
    }

    private func answer(_ frame: Frame, _ channel: Channel) async -> AgentAnswer {
        do throws(AgentFailure) {
            let (peer, caller) = try await recognize(channel)
            // Only now is what it says looked at. Whoever is not recognized hears nothing else.
            let cursor: String?
            switch try AgentMessage.readRequest(frame).get() {
            case .previousContext(let asked): cursor = asked
            case .conversation(let id, let hasStarted):
                try await core.hear(id, hasStarted: hasStarted, from: caller)
                onNotice(id)
                return .noted
            case .connectedAgents:
                let found = try await core.connectedAgents(to: caller)
                return .agents(found.agents, groups: found.groups, questions: found.questions)
            case .ask(let to, let text):
                if let to, let asked = try await core.askAll(caller, to, text) { return .askedAll(asked) }
                return .asked(try await core.ask(caller, to: to, text))
            case .readAnswer(let id): return try await core.readAnswer(caller, to: id)
            case .answer(let id, let text):
                try await core.answer(caller, id, text)
                return .noted
            // Not in a place like this one.
            case .listen: throw AgentFailure(.invalidRequest)
            }
            guard let writer else { throw AgentFailure(.unavailable) }
            let asker = try await core.admit(caller)
            if cursor == nil, try await !allow(asker, caller, writer) { return .nothingEarlier }

            let (lastPeer, lastCaller) = try await recognize(channel)
            guard lastPeer == peer, lastCaller == caller else { throw AgentFailure(.unrecognized) }
            guard !Task.isCancelled else { throw AgentFailure(.unavailable) }
            // The last look, right before it leaves. From here on there is nothing to wait for.
            guard let package = await core.package(for: asker), let page = package.page(cursor, limits.page) else {
                throw AgentFailure(cursor == nil ? .unavailable : .cursorExpired)
            }
            guard page.text.utf8.count <= limits.largestPage,
                  page.next.map({ !$0.isEmpty && $0.utf8.count <= AgentRequest.maxCursor }) ?? true
            else { throw AgentFailure(.unavailable) }
            return .page(text: page.text, next: page.next, wasCut: page.wasCut || package.leftOutBeginning)
        } catch {
            return error.answer
        }
    }

    /// Has the text written and the person asked, unless that was done before for this same process. False when there is nothing
    /// to ask about.
    private func allow(_ asker: HandoffAsker, _ caller: AgentCaller, _ writer: any HandoffWriting) async throws(AgentFailure) -> Bool {
        let place = UUID()
        if try await core.startHandoff(asker, place) { return true }
        // The ones whose work it is, as soon as they are known.
        var earlier: [Agent] = []
        do throws(AgentFailure) {
            guard let package = try await prepare(asker, caller, writer, &earlier) else {
                await core.leaveHandoff(place)
                return false
            }
            try await core.askPerson(place, asker, about: package, from: earlier, to: caller.agent)
            return true
        } catch {
            await core.leaveHandoff(place)
            await core.tellRefusal(error, of: asker, from: earlier, to: caller.agent)
            throw error
        }
    }

    /// `nil` when nothing was said before.
    private func prepare(
        _ asker: HandoffAsker, _ caller: AgentCaller, _ writer: any HandoffWriting, _ earlier: inout [Agent]
    ) async throws(AgentFailure) -> HandoffPackage? {
        let work = try await core.earlierWork(for: caller, asker)
        guard !work.conversations.isEmpty || !work.silent.isEmpty || !work.unfollowed.isEmpty else { return nil }
        earlier = work.conversations.map(\.agent) + work.unfollowed.map { _ in .codex }
        let (past, followed) = try await follow(work)
        var mayMiss: [Agent] = followed.mayMiss ? [.codex] : [], missing: AgentFailure?
        // Without a question, nobody else would say it.
        func nothing() throws(AgentFailure) -> HandoffPackage? {
            if let missing { throw work.canComeBack ? missing : AgentFailure(.conversationUnknown, agent: missing.agent) }
            if followed.isMissing { throw AgentFailure(.conversationUnknown, agent: .codex) }
            return nil
        }
        guard !past.isEmpty || !work.silent.isEmpty else { return try nothing() }
        let stop = GitCommand.Stop(), search = GitCommand.Deadline(limits.search, on: clock)
        defer { stop.ask() }
        let found = await onDisk(within: limits.search) { [sources] in sources.conversations(past, work.silent, search, stop) }
        guard !Task.isCancelled else { throw AgentFailure(.unavailable) }
        let all = try (found ?? .failure(AgentFailure(.notGathered))).get(), conversations = all.sources
        missing = all.missing
        if missing != nil { mayMiss.append(.antigravity) }
        earlier = conversations.map(\.agent)
        guard let began = conversations.map(\.began).min() else { return try nothing() }

        let deadline = GitCommand.Deadline(limits.writing, on: clock)
        let written = await onDisk(within: limits.writing) { [sources, limits, clock, mayMiss] () -> Result<HandoffPackage, AgentFailure> in
            do throws(AgentFailure) {
                let changes = try sources.files(work.folder, began, deadline.within(limits.git, on: clock), stop).get()
                var package = try writer.prepare(
                    sources: conversations, head: changes.head, files: changes.files, mayMiss: mayMiss,
                    until: deadline, stop: stop
                )
                package.leftOutBeginning = package.leftOutBeginning || work.hasLostOldest
                package.head = changes.head
                package.mayMiss = mayMiss
                if !changes.isWhole {
                    package.page = { [page = package.page] cursor, limit in
                        page(cursor, limit).map { HandoffPage(text: $0.text, next: $0.next, wasCut: true) }
                    }
                }
                return .success(package)
            } catch {
                // Past the deadline, whatever was cut short is not what went wrong.
                return .failure(deadline.remaining() > 0 ? error : AgentFailure(.notGathered))
            }
        }
        guard !Task.isCancelled else { throw AgentFailure(.unavailable) }
        let package = try (written ?? .failure(AgentFailure(.notGathered))).get()
        // One where nothing was said is no work of anyone.
        earlier = conversations.indices.filter { !package.emptySources.contains($0) }.map { conversations[$0].agent }
        return earlier.isEmpty ? try nothing() : package
    }

    /// The conversations of the earlier agents, also since when nobody followed the ones of Codex.
    private func follow(_ work: ServiceCore.EarlierWork) async throws(AgentFailure) -> ([PastConversation], FollowedWork) {
        guard !work.unfollowed.isEmpty else { return (work.conversations, FollowedWork()) }
        let stop = GitCommand.Stop(), deadline = GitCommand.Deadline(limits.unfollowed, on: clock)
        defer { stop.ask() }
        // Past its deadline it still says what it found until then.
        let found = await onDisk(within: limits.unfollowed + .seconds(1)) { [sources] in sources.unfollowed(work.unfollowed, deadline, stop) }
        guard !Task.isCancelled else { throw AgentFailure(.unavailable) }
        let followed = found ?? FollowedWork(isMissing: true)
        return (work.conversations.joining(work.unfollowed, followed.conversations), followed)
    }

    private func recognize(_ channel: Channel, isHook: Bool = false) async throws(AgentFailure) -> (ProcessToken, AgentCaller) {
        let shells = await core.shells(), linked = await core.linkedCodexes()
        let found: (ProcessToken, AgentCaller)? = await withCheckedContinuation { answer in
            looking.async { [sources] in
                guard let peer = sources.peer(channel), !isHook || sources.isHelper(channel),
                      case .success(let caller) = isHook ? sources.hook(peer.pid, shells) : sources.caller(peer.pid, shells, linked),
                      // In between, the number was of the same process, with the same program.
                      sources.peer(channel) == peer else { return answer.resume(returning: nil) }
                answer.resume(returning: (peer, caller))
            }
        }
        guard let found else { throw AgentFailure(.unrecognized) }
        return found
    }

    /// `nil` past the limit, and with too many others there: a stuck disk never holds more than those threads.
    private func onDisk<Value: Sendable>(within limit: Duration, _ work: @escaping @Sendable () -> Value) async -> Value? {
        let hasRoom = readings.withLock { count in
            guard count < limits.readings else { return false }
            count += 1
            return true
        }
        guard hasRoom else { return nil }
        let (values, value) = AsyncStream.makeStream(of: Value.self)
        disk.async {
            value.yield(work())
            value.finish()
            self.readings.withLock { $0 -= 1 }
        }
        let timer = Task { [clock] in
            try? await clock.sleep(for: limit)
            value.finish()
        }
        defer { timer.cancel() }
        return await values.first { _ in true }
    }
}
