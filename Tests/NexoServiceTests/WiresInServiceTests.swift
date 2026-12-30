import CNexoPosix
import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

private let conversation = "0198a4c2-1111-7000-8000-0123456789ab"
private let otherConversation = "0198a4c2-2222-7000-8000-0123456789ab"
/// As Codex shows it.
private func title(_ conversation: String) -> String { "\u{1B}]0;\(conversation.prefix(29))...\u{07}" }

/// Processes that do nothing, each one in the place of an agent.
private final class Sleepers: Sendable {
    private let runs = Mutex<[ProcessRun]>([])

    func new() throws -> ProcessRun {
        var arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("100"), nil]
        var pid: pid_t = 0
        defer { arguments.forEach { free($0) } }
        try #require(nexo_spawn_detached("/bin/sleep", &arguments, nil, nil, 0, &pid) == 0)
        let run = try #require(ProcessRecord.read(pid)?.run)
        runs.withLock { $0.append(run) }
        return run
    }

    func end(_ run: ProcessRun) {
        guard runs.withLock({ runs in runs.firstIndex(of: run).map { runs.remove(at: $0) } }) != nil else { return }
        kill(run.pid, SIGKILL)
        waitpid(run.pid, nil, 0)
    }

    deinit {
        for run in runs.withLock({ $0 }) {
            kill(run.pid, SIGKILL)
            waitpid(run.pid, nil, 0)
        }
    }
}

/// An agent in a terminal, and its own way to the service. What the system says of who asks is of the test.
private final class Side: Sendable {
    let terminal: TerminalID, agent: Agent, run: ProcessRun
    private let door: AgentDoor
    private let seen: Seen

    private final class Seen: Sendable {
        let caller: Mutex<AgentCaller?>
        let isHelper = Mutex(true)
        init(_ caller: AgentCaller) { self.caller = Mutex(caller) }
    }

    init(_ core: ServiceCore, _ terminal: TerminalID, _ agent: Agent, _ run: ProcessRun, shell: pid_t) {
        self.terminal = terminal
        self.agent = agent
        self.run = run
        let shell = ProcessRun(pid: shell, seconds: 1, microseconds: 0)
        let seen = Seen(AgentCaller(terminal: terminal, shell: shell, agent: agent, run: run, chain: [run, shell]))
        self.seen = seen
        door = AgentDoor(core: core, sources: AgentDoor.Sources(
            peer: { _ in ProcessToken(pid: run.pid, version: 1) },
            caller: { _, _, _ in seen.caller.withLock { $0.map { .success($0) } ?? .failure(.outside) } },
            conversations: { _, _, _, _ in .failure(AgentFailure(.unavailable)) }, files: { _, _, _, _ in .failure(AgentFailure(.unavailable)) },
            hook: { _, _ in seen.caller.withLock { $0.map { .success($0) } ?? .failure(.outside) } }, isHelper: { _ in seen.isHelper.withLock { $0 } }
        ))
    }

    var end: WireEnd { WireEnd(terminal: terminal, agent: agent) }
    func member(isOutside: Bool = false) -> GroupMember { GroupMember(terminal: terminal, agent: agent, isOutside: isOutside) }
    /// The next requests come from this one. `nil` is a program that is not recognized.
    func recognize(_ change: (AgentCaller) -> AgentCaller?) { seen.caller.withLock { $0 = $0.flatMap(change) } }

    /// What waits is another program that the same agent started.
    func waitWithAnotherProgram() { seen.isHelper.withLock { $0 = false } }

    func connect() throws -> Channel {
        let (agentSide, serviceSide) = try socketPair()
        Task { [door] in await door.receive(serviceSide) }
        return Channel(descriptor: agentSide, inputLimit: AgentMessage.answerLimit)
    }

    func say(_ request: AgentRequest) async throws -> AgentAnswer? {
        let channel = try connect()
        defer { channel.close() }
        channel.send(try AgentMessage.encode(request))
        return try await channel.next().flatMap(AgentMessage.readAnswer)
    }

    /// As the hook of Claude Code does: what woke it, or nothing.
    /// Without `takes`, it leaves with the question and does not say that it got it.
    func listen(takes: Bool = true) -> Task<String?, any Error> {
        Task {
            let channel = try connect()
            defer { channel.close() }
            channel.send(try AgentMessage.encode(.listen))
            guard case .woken(let text)? = try await channel.next().flatMap(AgentMessage.readAnswer) else { return nil }
            guard takes else { return text }
            channel.send(AgentMessage.taken)
            _ = try? await channel.next()
            return text
        }
    }

    /// The state of its question in each one that it was for.
    func askAll(_ group: UUID, _ text: String = "Alguém mexeu?") async throws -> [AgentQuestion.State]? {
        guard case .askedAll(let all)? = try await say(.ask(to: AgentTag(of: group), text: text)) else { return nil }
        return all.map(\.state)
    }

    /// What was asked of it, and still has no answer.
    func received() async throws -> [ReceivedQuestion] {
        guard case .agents(_, _, let questions)? = try await say(.connectedAgents) else { return [] }
        return questions
    }

    /// The first of them.
    func answer(_ text: String) async throws -> AgentAnswer? {
        guard let id = try await received().first?.id else { return nil }
        return try await say(.answer(id, text: text))
    }

    /// The state of its question, when the answer has one.
    func ask(_ text: String = "Qual filtro?", wire: UUID? = nil) async throws -> AgentQuestion.State? {
        guard case .asked(let question)? = try await say(.ask(to: wire.map(AgentTag.init(of:)), text: text)) else { return nil }
        return question.state
    }
}

/// A service with terminals where agents are. The processes are real, and what they say is not.
private final class House: Sendable {
    let core: ServiceCore
    let factory = Factory()
    let live: ScriptedServer
    let sleepers = Sleepers()
    private let folder = TestFolder.new("wires")
    private let project = UUID()
    private let server: ProcessRun, keeper: ProcessRun
    /// What each Claude Code says that it is doing.
    let moments: Moments

    final class Moments: Sendable {
        private let all = Mutex<[ProcessRun: ClaudeSession.Moment]>([:])
        /// Whether the terminals also hear of them.
        let areFollowed = Mutex(false)
        /// Happens before the service hears what a Claude Code is doing, with how many times it has asked that one.
        let onAsked = Mutex<@Sendable (ProcessRun, _ time: Int) -> Void>({ _, _ in })
        private let times = Mutex<[ProcessRun: Int]>([:])
        /// Where it started, which is a conversation of its own.
        func set(_ run: ProcessRun, isIdle: Bool) { self[run] = ClaudeSession.Moment(id: "a\(run.pid).", isIdle: isIdle) }
        func ask(_ run: ProcessRun) -> ClaudeSession.Moment? {
            let time = times.withLock { times in
                times[run, default: 0] += 1
                return times[run, default: 0]
            }
            let happen = onAsked.withLock { $0 }
            happen(run, time)
            return self[run]
        }
        subscript(run: ProcessRun) -> ClaudeSession.Moment? {
            get { all.withLock { $0[run] } }
            set { all.withLock { $0[run] = newValue } }
        }
    }

    init(_ change: (inout ServiceCore.Timing) -> Void = { _ in }) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let live = ScriptedServer(home: try #require(CodexHome.realFolder(folder.path))), factory = factory, moments = Moments()
        self.live = live
        self.moments = moments
        live.conversations = [conversation: .init()]
        server = try sleepers.new()
        keeper = try sleepers.new()
        var servers = CodexServers(folder: folder)
        servers.connect = { _ in live.connect() }
        servers.peer = { [server] _ in server.pid }
        servers.folderOf = { _ in nil }
        var timing = ServiceCore.Timing()
        timing.wirePause = .milliseconds(20)
        change(&timing)
        core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .seconds(60), timing: timing, power: FakePower(),
            opener: { _, folder, _, queue throws(NexoError) in factory.create(queue, folder: folder) },
            inspectFolder: { await inspector(nil).inspect($0, $1) }, findConversation: { seen in
                guard moments.areFollowed.withLock({ $0 }), let moment = moments[seen.run] else { return .nothing }
                return .found(id: moment.id, folder: nil, hasStarted: true)
            }, lookAtLeft: { _ in nil },
            lookAtClaude: { moments.ask($0) }, codex: servers
        )
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func open() async throws -> (NexoClient, Inbox) {
        let (client, inbox) = try window(core)
        _ = try await client.request(.list, as: Session.self)
        return (client, inbox)
    }

    /// The last window. Comes back when the service knows of it.
    func leave(_ client: NexoClient) async throws {
        client.close()
        try #require(await waitUntil { await self.core.windowCount == 0 })
    }

    func list(without side: Side) -> Request { .listKeeping(projects: [], terminals: [project: [side.terminal]]) }

    /// A terminal of the same project, with this agent in front. Without `hasTitle`, a Codex did not show its conversation yet.
    func add(
        _ agent: Agent, _ window: (NexoClient, Inbox), project: UUID? = nil, isLinked: Bool = true, hasTitle: Bool = true
    ) async throws -> Side {
        let terminal = TerminalID(), place = factory.created.count
        _ = try await NexoServiceTests.open(window.0, terminal, project: project ?? self.project)
        let shell = factory.created[place]
        // This process stands for Codex, which has to be in the group of the screen.
        let run = agent == .codex ? ProcessRecord.read(getpid())!.run : try sleepers.new()
        if agent == .codex, isLinked {
            shell.group = getpgid(getpid())
            let interface = AgentCaller.Place(terminal: terminal, shell: ProcessRun(pid: shell.pid, seconds: 1, microseconds: 0), run: run)
            let name = try #require(await core.openCodex(at: interface))
            let program = try #require(ProcessRecord.program(of: server.pid).flatMap(CodexHome.Place.program))
            try #require(await core.linkCodex(name, keeper: keeper, server: server, program: program))
            if hasTitle {
                shell.emit(title(conversation))
                try #require(await waitUntil { await core.codex(named: name)?.hasScreen == true })
            }
        }
        moments.set(run, isIdle: true)
        try await bringToFront(agent, run, in: place, terminal, window.1)
        return Side(core, terminal, agent, run, shell: shell.pid)
    }

    func bringToFront(_ agent: Agent, _ run: ProcessRun, in place: Int, _ terminal: TerminalID, _ inbox: Inbox) async throws {
        factory.created[place].putInFront(SeenAgent(agent: agent, run: run))
        factory.created[place].emit("x")
        try #require(await waitUntil { await inbox.states(terminal).last?.agent == agent })
    }

    func connect(_ first: Side, _ second: Side, _ client: NexoClient, firstAsks: Bool = true, secondAsks: Bool = false) async throws -> UUID {
        let wire = Wire(id: UUID(), first: first.end, second: second.end, firstAsks: firstAsks, secondAsks: secondAsks)
        try #require(try await client.connect(wire) == .connected(LiveWire(wire: wire)))
        return wire.id
    }

    func form(_ inside: [Side], outside: [Side] = [], _ client: NexoClient) async throws -> UUID {
        let group = AgentGroup(id: UUID(), name: "Filtros", members: inside.map { $0.member() } + outside.map { $0.member(isOutside: true) })
        guard case .done(let live) = try await client.form(group) else { throw CocoaError(.featureUnsupported) }
        try #require(live.id == group.id && live.members.allSatisfy(\.isAllowed))
        return group.id
    }
}

private extension Inbox {
    /// Each question, as it was last told.
    var questions: [AgentQuestion] {
        var order: [UUID] = [], last: [UUID: AgentQuestion] = [:]
        for case .wireQuestion(let question) in events {
            if last.updateValue(question, forKey: question.id) == nil { order.append(question.id) }
        }
        return order.compactMap { last[$0] }
    }
    /// The same, of the groups.
    var groupQuestions: [GroupQuestion] {
        var order: [UUID] = [], last: [UUID: GroupQuestion] = [:]
        for case .groupQuestion(let question) in events {
            if last.updateValue(question, forKey: question.id) == nil { order.append(question.id) }
        }
        return order.compactMap { last[$0] }
    }
    var groups: [LiveGroup] { events.compactMap { if case .group(let state) = $0 { state } else { nil } } }
    var endedGroups: [EndedGroup] { events.compactMap { if case .groupEnded(let group) = $0 { group } else { nil } } }
    var erasedGroups: [UUID] { events.compactMap { if case .groupErased(let id) = $0 { id } else { nil } } }
    var wires: [LiveWire] { events.compactMap { if case .wire(let state) = $0 { state } else { nil } } }
    var endings: [UUID: WireEnding] {
        Dictionary(events.compactMap { if case .wireEnded(let id, let reason) = $0 { (id, reason) } else { nil } }, uniquingKeysWith: { $1 })
    }
}

/// The last question that the window heard of, once it is as `isRight` says.
private func question(_ inbox: Inbox, _ isRight: @escaping @Sendable (AgentQuestion.State) -> Bool) async throws -> AgentQuestion {
    try #require(await waitUntil { await inbox.questions.last.map { isRight($0.state) } == true })
    return try #require(await inbox.questions.last)
}

/// The last question to a group, once each one that it is for is as it should.
private func groupQuestion(
    _ inbox: Inbox, _ areRight: @escaping @Sendable ([AgentQuestion.State]) -> Bool
) async throws -> GroupQuestion {
    try #require(await waitUntil { await inbox.groupQuestions.last.map { areRight($0.receipts.map(\.state)) } == true })
    return try #require(await inbox.groupQuestions.last)
}

/// In a thread of its own: waiting holds the one that it is in.
private func comes(_ signal: DispatchSemaphore) async -> Bool {
    await withCheckedContinuation { done in
        Thread.detachNewThread { done.resume(returning: signal.wait(timeout: .now() + 20) == .success) }
    }
}

private func isAnswered(_ state: AgentQuestion.State?, _ expected: String) -> Bool {
    if case .answered(expected, at: _, isLate: false)? = state { true } else { false }
}

@Suite(.timeLimit(.minutes(2))) struct WiresInServiceTests {
    @Test func `a question to Codex starts there, and its answer comes back in the same call`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        async let answer = claude.ask("Qual filtro?")
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(asked.text == "Qual filtro?" && asked.from == claude.terminal && asked.deliveredAt != nil)
        let text = try #require(house.live.started.first?.text)
        #expect(house.live.started.count == 1 && text.contains("Qual filtro?") && text.hasPrefix("Pergunta do Claude Code pelo Nexo"))
        guard case .agents(let agents, _, let questions)? = try await codex.say(.connectedAgents) else {
            Issue.record("no list")
            return
        }
        #expect(agents.map(\.agent) == [.claudeCode] && agents.map(\.mayAsk) == [false] && questions.map(\.id) == [asked.id])
        #expect(try await codex.say(.answer(asked.id, text: "O de data")) == .noted)
        #expect(isAnswered(try await answer, "O de data"))
        #expect(isAnswered(try await question(window.1) { !$0.isOpen }.state, "O de data"))
        // Nothing was ever typed for anyone.
        #expect(house.factory.created.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `a question to Claude Code wakes the hook of its last turn`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        // It ended its turn before there was any wire.
        let hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        _ = try await house.connect(codex, claude, window.0)
        async let answer = codex.ask()
        let text = try #require(try await hook.value)
        #expect(text.hasPrefix("Pergunta do Codex pelo Nexo") && text.contains("Qual filtro?"))
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await claude.say(.answer(asked.id, text: "O de data")) == .noted)
        #expect(isAnswered(try await answer, "O de data"))
        #expect(await house.core.listenerCount == 0)
    }

    @Test func `with Claude Code busy, or without its hook, the question waits and says why`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        _ = try await house.connect(asker, claude, window.0)
        async let state = asker.ask()
        _ = try await question(window.1) { $0 == .waiting(.notListening) }
        house.moments.set(claude.run, isIdle: false)
        let hook = claude.listen()
        let asked = try await question(window.1) { $0 == .waiting(.busy) }
        #expect(try await window.0.cancel(question: asked.id))
        #expect(try await state == .notDelivered(.canceled))
        #expect(try await !window.0.cancel(question: asked.id))
        // The hook still waits, for the next one.
        #expect(await house.core.listenerCount == 1)
        house.moments.set(claude.run, isIdle: true)
        async let next = asker.ask("E agora?")
        #expect(try await hook.value?.contains("E agora?") == true)
        let second = try await question(window.1) { $0 == .delivered }
        #expect(try await claude.say(.answer(second.id, text: "Sim")) == .noted)
        #expect(isAnswered(try await next, "Sim"))
    }

    /// Claude Code may have it. Another one would be the same question twice.
    @Test func `a hook that does not say that it got the question leaves it in doubt, and it does not go again`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let hook = claude.listen(takes: false)
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        _ = try await house.connect(asker, claude, window.0)
        async let state = asker.ask()
        #expect(try await hook.value?.contains("Qual filtro?") == true)
        #expect(try await state == .unanswered(.notConfirmed))
        let asked = try #require(await window.1.questions.last)
        let next = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        // The next question is the one that goes.
        async let other = asker.ask("E agora?")
        #expect(try await next.value?.contains("E agora?") == true)
        let second = try await question(window.1) { $0 == .delivered }
        #expect(try await claude.say(.answer(second.id, text: "b")) == .noted)
        #expect(isAnswered(try await other, "b"))
        // It had got there, and the answer still counts.
        #expect(try await claude.say(.answer(asked.id, text: "a")) == .noted)
        guard case .asked(let read)? = try await asker.say(.readAnswer(asked.id)) else {
            Issue.record("no answer")
            return
        }
        #expect(isAnswered(read.state, "a"))
    }

    // MARK: Which conversation

    @Test func `after another conversation starts, the agent neither sees, answers nor reads what was of the one before`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let hook = claude.listen()
        _ = try await house.connect(asker, claude, window.0)
        async let state = asker.ask()
        #expect(try await hook.value != nil)
        let asked = try await question(window.1) { $0 == .delivered }
        house.moments[claude.run] = .init(id: "b", isIdle: false)
        #expect(try await claude.say(.answer(asked.id, text: "de outra")) == .refused(.questionUnknown))
        guard case .agents(_, groups: [], questions: [])? = try await claude.say(.connectedAgents) else {
            Issue.record("another conversation saw the question")
            return
        }
        #expect(try await state == .unanswered(.conversationChanged))
        // Back in the one that got it.
        house.moments.set(claude.run, isIdle: false)
        #expect(try await claude.say(.answer(asked.id, text: "a")) == .noted)
        house.moments[asker.run] = .init(id: "b", isIdle: false)
        #expect(try await asker.say(.readAnswer(asked.id)) == .refused(.questionUnknown))
        house.moments.set(asker.run, isIdle: false)
        guard case .asked(let read)? = try await asker.say(.readAnswer(asked.id)) else {
            Issue.record("no answer")
            return
        }
        #expect(isAnswered(read.state, "a"))
    }

    @Test func `a question that waits does not go after who asked it went to another conversation`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        house.live.isWorking = true
        async let state = claude.ask()
        _ = try await question(window.1) { $0 == .waiting(.busy) }
        house.moments[claude.run] = .init(id: "b", isIdle: false)
        #expect(try await state == .notDelivered(.conversationChanged))
        #expect(house.live.started.isEmpty)
    }

    /// The server already said that the first one is on the screen, and only the last step is missing.
    @Test func `a question does not go to a conversation that left the screen meanwhile`() async throws {
        let house = try House(), window = try await house.open()
        house.live.conversations[otherConversation] = .init()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        let isThere = DispatchSemaphore(value: 0), mayGo = DispatchSemaphore(value: 0)
        house.live.onAsked = {
            guard $0 == "thread/queue/list" else { return }
            isThere.signal()
            _ = mayGo.wait(timeout: .now() + 20)
        }
        async let state = claude.ask()
        defer { mayGo.signal() }
        #expect(await comes(isThere))
        house.factory.created[1].emit(title(otherConversation))
        try #require(await waitUntil { await house.core.linkedTitle(of: codex.terminal) == String(otherConversation.prefix(29)) })
        house.live.onAsked = { _ in }
        mayGo.signal()
        #expect(try await state == .notDelivered(.conversationChanged))
        // Nor in the next looks, while another question goes to the one that is there now.
        async let next = claude.ask("E agora?")
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(asked.text == "E agora?" && house.live.started.map(\.conversation) == [otherConversation])
        #expect(try await codex.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await next, "a"))
    }

    @Test func `a question to a Codex without a conversation waits, and is for the first one that comes`() async throws {
        let house = try House(), window = try await house.open()
        house.live.conversations[otherConversation] = .init()
        house.live.isWorking = true
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window, hasTitle: false)
        _ = try await house.connect(claude, codex, window.0)
        async let state = claude.ask()
        _ = try await question(window.1) { $0 == .waiting(.notListening) }
        house.factory.created[1].emit(title(conversation))
        _ = try await question(window.1) { $0 == .waiting(.busy) }
        house.factory.created[1].emit(title(otherConversation))
        #expect(try await state == .notDelivered(.conversationChanged))
        #expect(house.live.started.isEmpty)
    }

    /// The first look at the question starts with who asked, and that is when the other one goes away.
    @Test func `a question does not go to a conversation that Claude Code opened after it was asked`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        _ = try await house.connect(asker, claude, window.0)
        let moments = house.moments, first = asker.run, second = claude.run
        moments.onAsked.withLock {
            $0 = { run, time in
                if run == first, time == 2 { moments[second] = .init(id: "b", isIdle: true) }
            }
        }
        #expect(try await asker.ask() == .notDelivered(.conversationChanged))
        #expect(await house.core.listenerCount == 1)
        house.sleepers.end(claude.run)
        #expect(try await hook.value == nil)
    }

    @Test func `an agent only asks once its conversation is known`() async throws {
        let house = try House(), window = try await house.open()
        let codex = try await house.add(.codex, window, hasTitle: false), claude = try await house.add(.claudeCode, window)
        let gemini = try await house.add(.antigravity, window), hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        let wire = try await house.connect(codex, claude, window.0, secondAsks: true)
        _ = try await house.connect(gemini, claude, window.0)
        #expect(try await codex.say(.ask(to: nil, text: "a")) == .refused(.askerUnknown))
        #expect(try await gemini.say(.ask(to: nil, text: "a")) == .refused(.askerUnknown))
        house.moments[claude.run] = nil
        #expect(try await claude.say(.ask(to: AgentTag(of: wire), text: "a")) == .refused(.askerUnknown))
        #expect(await window.1.questions.isEmpty)
        // As the hook of Antigravity does when a conversation starts.
        house.moments.set(claude.run, isIdle: true)
        #expect(try await gemini.say(.conversation(id: UUID(), hasStarted: false)) == .noted)
        async let state = gemini.ask()
        #expect(try await hook.value != nil)
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await claude.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await state, "a"))
    }

    @Test func `with the conversation of a Claude Code in two terminals, the question waits for one of them to close`() async throws {
        let house = try House(), window = try await house.open()
        house.moments.areFollowed.withLock { $0 = true }
        let codex = try await house.add(.codex, window), claude = try await house.add(.claudeCode, window)
        let twin = try await house.add(.claudeCode, window), hook = claude.listen()
        house.moments[twin.run] = house.moments[claude.run]
        _ = try await house.connect(codex, claude, window.0)
        async let state = codex.ask()
        _ = try await question(window.1) { $0 == .waiting(.openElsewhere) }
        #expect(await house.core.listenerCount == 1)
        house.sleepers.end(twin.run)
        #expect(try await hook.value != nil)
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await claude.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await state, "a"))
    }

    /// Nothing came out of the terminal of the other one since, and what is known of it is what it was in before.
    @Test func `another Claude Code that has just opened the conversation is found before the question goes`() async throws {
        let house = try House(), window = try await house.open()
        let codex = try await house.add(.codex, window), claude = try await house.add(.claudeCode, window)
        let twin = try await house.add(.claudeCode, window), hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        _ = try await house.connect(codex, claude, window.0)
        house.moments[twin.run] = house.moments[claude.run]
        async let state = codex.ask()
        _ = try await question(window.1) { $0 == .waiting(.openElsewhere) }
        #expect(await house.core.listenerCount == 1)
        // It goes to another one.
        house.moments[twin.run] = .init(id: "b", isIdle: true)
        #expect(try await hook.value != nil)
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await claude.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await state, "a"))
    }

    @Test func `a Claude Code that has just opened says where it is before the question goes, up to a point`() async throws {
        let house = try House { $0.arrival = .seconds(600) }, window = try await house.open()
        let codex = try await house.add(.codex, window), claude = try await house.add(.claudeCode, window)
        let twin = try await house.add(.claudeCode, window), hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        _ = try await house.connect(codex, claude, window.0)
        let moments = house.moments, first = claude.run, second = twin.run
        moments[second] = nil
        // Each look asks three times. This is in the one after the first.
        moments.onAsked.withLock { $0 = { run, time in if run == second, time == 5 { moments[second] = moments[first] } } }
        async let state = codex.ask()
        _ = try await question(window.1) { $0 == .waiting(.openElsewhere) }
        #expect(await house.core.listenerCount == 1)
        house.sleepers.end(claude.run)
        #expect(try await hook.value == nil)
        #expect(try await state == nil)

        // One that never says it does not hold the questions of the others.
        let other = try House { $0.arrival = .zero }, view = try await other.open()
        let asker = try await other.add(.codex, view), last = try await other.add(.claudeCode, view)
        other.moments[try await other.add(.claudeCode, view).run] = nil
        let next = last.listen()
        _ = try await other.connect(asker, last, view.0)
        async let answer = asker.ask()
        #expect(try await next.value != nil)
        let asked = try await question(view.1) { $0 == .delivered }
        #expect(try await last.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await answer, "a"))
    }

    /// The others were already read, and this one was not there yet.
    @Test func `a Claude Code that comes at the last moment is also looked at`() async throws {
        let house = try House(), window = try await house.open()
        let codex = try await house.add(.codex, window), claude = try await house.add(.claudeCode, window)
        _ = try await house.add(.antigravity, window)
        let hook = claude.listen(), twin = try house.sleepers.new()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        _ = try await house.connect(codex, claude, window.0)
        let place = house.factory.created[2], moments = house.moments, run = claude.run
        moments[twin] = moments[run]
        // The first time is when the question is asked, and the second is right before it goes.
        moments.onAsked.withLock {
            $0 = { asked, time in
                if asked == run, time == 2 { place.putInFront(SeenAgent(agent: .claudeCode, run: twin)) }
            }
        }
        async let state = codex.ask()
        _ = try await question(window.1) { $0 == .waiting(.openElsewhere) }
        #expect(await house.core.listenerCount == 1)
        house.sleepers.end(twin)
        #expect(try await hook.value != nil)
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await claude.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await state, "a"))
    }

    @Test func `with the conversation of a Codex in two terminals, nothing goes to either`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        async let state = claude.ask()
        _ = try await question(window.1) { $0 == .waiting(.openElsewhere) }
        #expect(house.live.started.isEmpty)
        // The person goes to another one there.
        house.factory.created[2].emit("\u{1B}]0;0198a4c2-2222-7000-8000-01234...\u{07}")
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await codex.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await state, "a"))
    }

    @Test func `a turn that ends without an answer is not asked again, and a later answer is kept for who asked`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let hook = claude.listen()
        _ = try await house.connect(asker, claude, window.0)
        async let state = asker.ask()
        #expect(try await hook.value != nil)
        let asked = try await question(window.1) { $0 == .delivered }
        // The next end of a turn.
        let next = claude.listen()
        #expect(try await state == .unanswered(.turnEnded))
        #expect(try await claude.say(.answer(asked.id, text: "Era o de data")) == .noted)
        guard case .asked(let read)? = try await asker.say(.readAnswer(asked.id)) else {
            Issue.record("no answer")
            return
        }
        #expect(isAnswered(read.state, "Era o de data"))
        // Only who asked reads it.
        #expect(try await claude.say(.readAnswer(asked.id)) == .refused(.questionUnknown))
        // Without its agent there is no reason to wait.
        house.sleepers.end(claude.run)
        #expect(try await next.value == nil)
    }

    @Test func `an interrupted Claude Code ends the wait of who asked`() async throws {
        let house = try House { $0.interruption = .milliseconds(100) }, window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        _ = try await house.connect(asker, claude, window.0)
        async let state = asker.ask()
        #expect(try await hook.value != nil)
        #expect(try await state == .unanswered(.turnEnded))
    }

    @Test func `whoever asks stops waiting before the agent gives up, and reads the answer later`() async throws {
        let house = try House { $0.answerLimit = .milliseconds(200) }, window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        house.live.isWorking = true
        #expect(try await claude.ask() == .waiting(.busy))
        #expect(house.live.started.isEmpty)
        house.live.isWorking = false
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await codex.say(.answer(asked.id, text: "a")) == .noted)
        guard case .asked(let read)? = try await claude.say(.readAnswer(asked.id)) else {
            Issue.record("no answer")
            return
        }
        #expect(isAnswered(read.state, "a") && house.live.started.count == 1)
    }

    @Test func `half an hour later nobody waits anymore`() async throws {
        let house = try House { $0.wires.time = .milliseconds(300) }, window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        house.live.isWorking = true
        #expect(try await claude.ask() == .notDelivered(.timedOut))
        #expect(house.live.started.isEmpty)
    }

    @Test func `a Codex whose last turn failed gets the question, and one that fails with it ends the wait`() async throws {
        let house = try House(), window = try await house.open()
        house.live.rest = "systemError"
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        async let first = claude.ask()
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await codex.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await first, "a"))
        house.live.isWorking = false
        async let second = claude.ask("E agora?")
        _ = try await question(window.1) { $0 == .delivered }
        // The person had already left something for later.
        house.live.isWorking = false
        house.live.leave("depois", in: conversation)
        #expect(try await second == .unanswered(.turnEnded))
        #expect(house.live.started.count == 2)
    }

    @Test func `an agent that gives up its question is not taken for the person`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        _ = try await house.connect(asker, claude, window.0)
        let channel = try asker.connect()
        channel.send(try AgentMessage.encode(.ask(to: nil, text: "Qual filtro?")))
        _ = try await question(window.1) { $0 == .waiting(.notListening) }
        channel.close()
        _ = try await question(window.1) { $0 == .notDelivered(.askerGaveUp) }
    }

    @Test func `a Codex that does not take questions says so at once`() async throws {
        let house = try House(), window = try await house.open()
        house.live.unknownMethods = ["thread/queue/add"]
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        #expect(try await claude.ask() == .notDelivered(.refused))
    }

    // MARK: Who may

    @Test func `the service only connects what is there, and of the same project`() async throws {
        let house = try House(), window = try await house.open(), client = window.0
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let far = try await house.add(.claudeCode, window, project: UUID()), gemini = try await house.add(.antigravity, window)
        func outcome(_ first: WireEnd, _ second: WireEnd) async throws -> WireOutcome {
            try await client.connect(Wire(id: UUID(), first: first, second: second, firstAsks: true, secondAsks: false))
        }
        #expect(try await outcome(claude.end, far.end) == .refused(.otherProject, terminal: nil))
        #expect(try await outcome(claude.end, gemini.end) == .refused(.cannotReceive, terminal: gemini.terminal))
        let nowhere = TerminalID()
        #expect(try await outcome(claude.end, WireEnd(terminal: nowhere, agent: .codex)) == .refused(.unknownTerminal, terminal: nowhere))
        // Not the one that the person saw.
        #expect(try await outcome(claude.end, WireEnd(terminal: codex.terminal, agent: .claudeCode)) == .refused(.agentChanged, terminal: codex.terminal))
        #expect(await window.1.endings.isEmpty)
        let wire = try await house.connect(claude, codex, client)
        #expect(try await outcome(codex.end, claude.end) == .exists(wire))
        _ = try await house.connect(gemini, claude, client)
    }

    /// The window has nothing else to know who may be in a wire.
    @Test func `each terminal says what it may be in a wire`() async throws {
        let house = try House(), window = try await house.open()
        func role(_ side: Side) async -> WireRole? { await window.1.states(side.terminal).last?.wireRole }
        let claude = try await house.add(.claudeCode, window), gemini = try await house.add(.antigravity, window)
        #expect(await role(claude) == .asksAndAnswers)
        #expect(await role(gemini) == .onlyAsks)
        let codex = try await house.add(.codex, window)
        #expect(await role(codex) == .asksAndAnswers)
        house.factory.created[0].putInFront(nil)
        house.factory.created[0].emit("x")
        #expect(await waitUntil { await role(claude) == .noAgent })
    }

    @Test func `a Codex that is not linked is not connected`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window, isLinked: false)
        #expect(await window.1.states(codex.terminal).last?.wireRole == .notLinked)
        let wire = Wire(id: UUID(), first: claude.end, second: codex.end, firstAsks: true, secondAsks: false)
        #expect(try await window.0.connect(wire) == .refused(.codexNotLinked, terminal: codex.terminal))
    }

    @Test func `only the agent of the wire asks, whatever it says it is`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let other = try await house.add(.claudeCode, window)
        let wire = try await house.connect(claude, codex, window.0)
        #expect(try await codex.say(.ask(to: nil, text: "a")) == .refused(.notConnected))
        #expect(try await other.say(.ask(to: AgentTag(of: wire), text: "a")) == .refused(.notConnected))
        #expect(try await other.say(.connectedAgents) == .agents([], questions: []))
        // One that another agent started.
        claude.recognize { AgentCaller(terminal: $0.terminal, shell: $0.shell, agent: $0.agent, run: $0.run, chain: $0.chain, isDirect: false) }
        #expect(try await claude.say(.ask(to: AgentTag(of: wire), text: "a")) == .refused(.unrecognized))
        #expect(try await claude.listen().value == nil)
        // The one of the wire again. Something else that it started may not wait in the place of the helper.
        claude.recognize { AgentCaller(terminal: $0.terminal, shell: $0.shell, agent: $0.agent, run: $0.run, chain: $0.chain) }
        claude.waitWithAnotherProgram()
        #expect(try await claude.listen().value == nil)
        claude.recognize { _ in nil }
        #expect(try await claude.say(.ask(to: AgentTag(of: wire), text: "a")) == .refused(.unrecognized))
        #expect(try await claude.listen().value == nil)
        #expect(await window.1.questions.isEmpty && house.live.started.isEmpty)
    }

    @Test func `after too many messages a question waits for the person, and then goes by itself`() async throws {
        let house = try House { $0.wires.row = 2 }, window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let wire = try await house.connect(claude, codex, window.0)
        func answer() async throws -> UUID {
            let asked = try await question(window.1) { $0 == .delivered }
            #expect(try await codex.say(.answer(asked.id, text: "a")) == .noted)
            house.live.isWorking = false
            return asked.id
        }
        async let first = claude.ask()
        _ = try await answer()
        #expect(isAnswered(try await first, "a"))
        // Who asks hears of the pause at once.
        #expect(try await claude.ask("b") == .waiting(.paused))
        let paused = await window.1.wires.last
        #expect(paused?.wire.id == wire && paused?.isPaused == true && house.live.started.count == 1)
        #expect(try await question(window.1) { $0 == .waiting(.paused) }.number == 2)
        #expect(try await window.0.goOn(wire: wire))
        let second = try await answer()
        guard case .asked(let read)? = try await claude.say(.readAnswer(second)) else {
            Issue.record("no answer")
            return
        }
        #expect(isAnswered(read.state, "a") && house.live.started.count == 2)
        // It counted, and so this one waits again. Writing is not enough, and sending is.
        #expect(try await claude.ask("a terceira") == .waiting(.paused))
        window.0.sendInput(codex.terminal, Data("olá".utf8))
        #expect(try await claude.ask("d") == .waiting(.paused))
        window.0.sendInput(codex.terminal, Data("\r".utf8))
        #expect(await waitUntil { house.live.started.count == 3 })
        #expect(house.live.started.last?.text.contains("a terceira") == true)
    }

    @Test func `with another agent there, the end of a pause lets nothing go`() async throws {
        let house = try House { $0.wires.row = 1 }, window = try await house.open()
        let codex = try await house.add(.codex, window), claude = try await house.add(.claudeCode, window)
        let wire = try await house.connect(claude, codex, window.0)
        async let first = claude.ask()
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await codex.say(.answer(asked.id, text: "a")) == .noted)
        #expect(isAnswered(try await first, "a"))
        house.live.isWorking = false
        #expect(try await claude.ask("b") == .waiting(.paused))
        // Nothing came out of the terminal since.
        house.factory.created[1].putInFront(SeenAgent(agent: .claudeCode, run: try house.sleepers.new()))
        #expect(try await !window.0.goOn(wire: wire))
        #expect(await waitUntil { await window.1.endings[wire] == .agentChanged })
        #expect(house.live.started.count == 1)
        #expect(try await claude.say(.connectedAgents) == .agents([], questions: []))
    }

    // MARK: The end of a wire

    @Test func `cutting a wire ends the wait, and says what had already gone`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let wire = try await house.connect(claude, codex, window.0)
        async let answer = claude.say(.ask(to: nil, text: "a"))
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await window.0.disconnect(wire: wire) == WireCut(alreadyGone: [asked.id]))
        #expect(try await answer == .refused(.questionUnknown))
        #expect(try await codex.say(.answer(asked.id, text: "b")) == .refused(.questionUnknown))
        #expect(try await claude.say(.ask(to: AgentTag(of: wire), text: "a")) == .refused(.notConnected))
        #expect(await waitUntil { await window.1.endings == [wire: .disconnected] })
        // The agents and their terminals go on.
        #expect(claude.run.isAlive && codex.run.isAlive)
        #expect(try await claude.say(.connectedAgents) == .agents([], questions: []))
    }

    /// The connection with Codex is already open, and only the last step is missing.
    @Test func `a question that is about to go does not go when the wire is cut`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let wire = try await house.connect(claude, codex, window.0)
        let isThere = DispatchSemaphore(value: 0), mayGo = DispatchSemaphore(value: 0)
        house.live.onAsked = {
            guard $0 == "thread/queue/list" else { return }
            isThere.signal()
            _ = mayGo.wait(timeout: .now() + 20)
        }
        async let answer = claude.say(.ask(to: nil, text: "a"))
        // Also when something here fails first. This runs before the answer is waited for.
        defer { mayGo.signal() }
        #expect(await comes(isThere))
        #expect(try await window.0.disconnect(wire: wire) == WireCut())
        house.live.onAsked = { _ in }
        mayGo.signal()
        #expect(try await answer == .refused(.questionUnknown))
        // Another one shows that the first was looked at, and only this one went.
        _ = try await house.connect(claude, codex, window.0)
        async let next = claude.ask("depois")
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(house.live.started.count == 1 && house.live.started.first?.text.contains("depois") == true)
        #expect(try await codex.say(.answer(asked.id, text: "b")) == .noted)
        #expect(isAnswered(try await next, "b"))
    }

    @Test func `closing the terminal, or another agent in it, ends the wire and the hook`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), other = try await house.add(.claudeCode, window)
        let third = try await house.add(.claudeCode, window)
        let first = try await house.connect(claude, other, window.0), second = try await house.connect(claude, third, window.0)
        let hooks = [other.listen(), third.listen()]
        try #require(await waitUntil { await house.core.listenerCount == 2 })
        _ = try await window.0.request(.close(other.terminal, evenIfRunning: true), as: CloseResult.self)
        #expect(try await hooks[0].value == nil)
        #expect(await waitUntil { await window.1.endings[first] == .terminalClosed })
        #expect(await window.1.endings[second] == nil)

        let next = try house.sleepers.new()
        house.factory.created[2].putInFront(SeenAgent(agent: .claudeCode, run: next))
        house.factory.created[2].emit("x")
        #expect(await waitUntil { await window.1.endings[second] == .agentChanged })
        #expect(try await claude.say(.connectedAgents) == .agents([], questions: []))
        // The one before is still alive, and the hook ends with it.
        house.sleepers.end(third.run)
        #expect(try await hooks[1].value == nil)
        #expect(await house.core.listenerCount == 0)
    }

    @Test func `the next end of a turn takes the place of the hook before it`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window)
        let first = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        let second = claude.listen()
        #expect(try await first.value == nil)
        #expect(await house.core.listenerCount == 1)
        _ = try await window.0.request(.shutdownService, as: Done.self)
        #expect(try await second.value == nil)
    }

    // MARK: Nobody to see it

    @Test func `without a window a wire stays, and the next one hears of it and of what was answered meanwhile`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let wire = try await house.connect(claude, codex, window.0)
        async let answer = claude.ask("Qual filtro?")
        let asked = try await question(window.1) { $0 == .delivered }
        let (client, inbox) = try await house.open()
        #expect(await waitUntil { await inbox.questions.map(\.id) == [asked.id] })
        #expect(await inbox.wires.map(\.wire.id) == [wire])
        window.0.close()
        // The second one is still there.
        #expect(try await claude.say(.connectedAgents) != .agents([], questions: []))
        try await house.leave(client)
        #expect(try await claude.say(.connectedAgents) != .agents([], questions: []))
        #expect(try await claude.say(.ask(to: nil, text: "sem janela")) == .refused(.noWindow))
        #expect(try await codex.answer("o de data") == .noted)

        let (_, last) = try await house.open()
        // Who asked waited all this time.
        #expect(isAnswered(try await answer, "o de data"))
        #expect(await waitUntil { await last.questions.count == 1 })
        #expect(await last.wires.map(\.wire) == inbox.wires.map(\.wire))
        #expect(await last.endings.isEmpty)
        let told = await last.questions.first
        #expect(told?.id == asked.id && isAnswered(told?.state, "o de data"))
        #expect(house.live.started.count == 1)
    }

    @Test func `an answer that nobody could see waits for a window`() async throws {
        let house = try House { $0.answerLimit = .milliseconds(300) }, window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        _ = try await house.connect(claude, codex, window.0)
        #expect(try await claude.ask() == .delivered)
        let asked = try await question(window.1) { $0 == .delivered }
        try await house.leave(window.0)
        #expect(try await codex.say(.answer(asked.id, text: "a")) == .noted)
        guard case .asked(let held)? = try await claude.say(.readAnswer(asked.id)) else {
            Issue.record("no question")
            return
        }
        #expect(held.state == .delivered)
        _ = try await house.open()
        guard case .asked(let read)? = try await claude.say(.readAnswer(asked.id)) else {
            Issue.record("no question")
            return
        }
        #expect(isAnswered(read.state, "a"))
    }

    @Test func `a question that waits when the window leaves goes when there is one again`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let wire = try await house.connect(asker, claude, window.0)
        async let answer = asker.ask("Qual filtro?")
        let asked = try await question(window.1) { $0 == .waiting(.notListening) }
        try await house.leave(window.0)
        let hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        // The service goes on looking at the one that has to get it, which is now free.
        let looks = Mutex(0)
        house.moments.onAsked.withLock { $0 = { [run = claude.run] seen, _ in if seen == run { looks.withLock { $0 += 1 } } } }
        try #require(await waitUntil { looks.withLock { $0 } > 5 })
        #expect(await house.core.listenerCount == 1)
        let (_, inbox) = try await house.open()
        #expect(try await hook.value?.contains("Qual filtro?") == true)
        _ = try await question(inbox) { $0 == .delivered }
        // The first that this window heard of it is that it still waited.
        let first = await inbox.events.compactMap { if case .wireQuestion(let question) = $0 { question } else { nil } }.first
        #expect(first?.id == asked.id && first?.deliveredAt == nil && first?.wire == wire)
        #expect(try await claude.answer("a") == .noted)
        #expect(isAnswered(try await answer, "a"))
    }

    @Test(arguments: [0, 1]) func `with another agent in one of the terminals meanwhile, the wire does not come back`(place: Int) async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        _ = try await house.connect(asker, claude, window.0)
        async let answer = asker.say(.ask(to: nil, text: "a"))
        _ = try await question(window.1) { $0 == .waiting(.notListening) }
        try await house.leave(window.0)
        // The one before still runs, and nothing came out of the terminal.
        let run = try house.sleepers.new(), shell = house.factory.created[place]
        house.moments.set(run, isIdle: true)
        shell.putInFront(SeenAgent(agent: .claudeCode, run: run))
        let (client, inbox) = try await house.open()
        #expect(try await answer == .refused(.questionUnknown))
        // What comes with the list is here by now.
        _ = try await client.request(.clock, as: Int.self)
        #expect(await inbox.wires.isEmpty)
        #expect(await inbox.questions.isEmpty)
        let next = Side(house.core, [asker, claude][place].terminal, .claudeCode, run, shell: shell.pid)
        for side in [asker, claude, next] {
            #expect(try await side.say(.connectedAgents) == .agents([], questions: []))
            #expect(try await side.say(.ask(to: nil, text: "a")) == .refused(.notConnected))
        }
    }

    /// As with a project that the person left closed.
    @Test func `with one of its terminals set aside a wire stays, and nothing goes by in it`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let wire = try await house.connect(claude, codex, window.0)
        try await house.leave(window.0)
        let (client, inbox) = try NexoServiceTests.window(house.core)
        _ = try await client.request(house.list(without: codex), as: Session.self)
        #expect(try await claude.say(.ask(to: nil, text: "a")) == .refused(.noWindow))
        _ = try await client.request(.list, as: Session.self)
        async let answer = claude.ask("b")
        _ = try await question(inbox) { $0 == .delivered }
        #expect(try await codex.answer("c") == .noted)
        #expect(isAnswered(try await answer, "c"))
        #expect(await inbox.wires.last?.wire.id == wire)
        #expect(await inbox.endings.isEmpty)
    }
}

@Suite(.timeLimit(.minutes(2))) struct GroupsInServiceTests {
    @Test func `a question to a whole group goes to each one, and each answer comes back`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let codex = try await house.add(.codex, window), gemini = try await house.add(.antigravity, window)
        let hook = claude.listen()
        try #require(await waitUntil { await house.core.listenerCount == 1 })
        let group = try await house.form([asker, claude, codex], outside: [gemini], window.0)
        async let answers = asker.askAll(group)
        let text = try #require(try await hook.value)
        #expect(text.contains("Alguém mexeu?") && text.contains("pelo grupo “Filtros”") && text.contains("A pergunta foi a todos do grupo"))
        let asked = try await groupQuestion(window.1) { $0 == [.delivered, .delivered] }
        #expect(asked.group == group && asked.isToAll && asked.from.terminal == asker.terminal)
        #expect(asked.receipts.map(\.to.terminal) == [claude.terminal, codex.terminal])
        #expect(house.live.started.count == 1 && house.live.started.first?.text.contains("Alguém mexeu?") == true)
        for side in [claude, codex] {
            let received = try await side.received()
            #expect(received.map(\.text) == ["Alguém mexeu?"])
            let id = try #require(received.first?.id)
            // Only the one that got it answers it.
            #expect(try await asker.say(.answer(id, text: "x")) == .refused(.questionUnknown))
            #expect(try await side.say(.answer(id, text: "\(side.agent)")) == .noted)
        }
        let states = try #require(try await answers)
        #expect(states.count == 2 && isAnswered(states[0], "claudeCode") && isAnswered(states[1], "codex"))
        #expect(try await gemini.received().isEmpty)
        guard case .agents(let alone, let groups, _)? = try await gemini.say(.connectedAgents) else {
            Issue.record("no list")
            return
        }
        #expect(alone.isEmpty && groups.map(\.id) == [AgentTag(of: group)] && groups.first?.agents.count == 3)
        // Nothing was ever typed for anyone, and none of it is of a wire.
        #expect(house.factory.created.allSatisfy { $0.typed.isEmpty })
        #expect(await window.1.questions.isEmpty)
    }

    /// Nothing came out of the terminal since, and what is known of it is the agent of before.
    @Test func `another agent in the terminal is found before the question goes, and has nothing until the person says so`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let group = try await house.form([asker, claude], window.0)
        async let state = asker.askAll(group, "do anterior")
        _ = try await groupQuestion(window.1) { $0 == [.waiting(.notListening)] }
        let run = try house.sleepers.new(), place = house.factory.created[1]
        house.moments.set(run, isIdle: true)
        place.putInFront(SeenAgent(agent: .claudeCode, run: run))
        let hook = claude.listen()
        #expect(try await state == [.notDelivered(.receiverGone)])
        house.sleepers.end(claude.run)
        #expect(try await hook.value == nil)

        let next = Side(house.core, claude.terminal, .claudeCode, run, shell: place.pid)
        place.emit("x")
        #expect(await waitUntil { await window.1.groups.last?.members.last?.needsConfirmation == true })
        #expect(try await next.say(.connectedAgents) == .agents([], questions: []))
        #expect(try await next.say(.ask(to: AgentTag(of: group), text: "a")) == .refused(.notConnected))
        #expect(try await asker.say(.ask(to: AgentTag(of: group), text: "a")) == .refused(.nobodyInGroup))
        guard case .done(let live) = try await window.0.join(next.member(), group: group) else {
            Issue.record("it was refused")
            return
        }
        #expect(live.members.count == 2 && live.members.allSatisfy(\.mayBeAsked))
        #expect(try await next.received().isEmpty)
        let listening = next.listen()
        async let answer = asker.askAll(group, "do novo")
        let text = try #require(try await listening.value)
        #expect(text.contains("do novo") && !text.contains("do anterior"))
        _ = try await groupQuestion(window.1) { $0 == [.delivered] }
        #expect(try await next.answer("a") == .noted)
        #expect(isAnswered(try await answer?.first, "a"))
    }

    @Test func `an agent that gives up a question to all is not taken for the person, and what went goes on`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let codex = try await house.add(.codex, window)
        let group = try await house.form([asker, claude, codex], window.0)
        let channel = try asker.connect()
        channel.send(try AgentMessage.encode(.ask(to: AgentTag(of: group), text: "Alguém mexeu?")))
        _ = try await groupQuestion(window.1) { $0 == [.waiting(.notListening), .delivered] }
        channel.close()
        _ = try await groupQuestion(window.1) { $0 == [.notDelivered(.askerGaveUp), .delivered] }
        #expect(try await codex.answer("a") == .noted)
    }

    /// The other side of the same look, right before it goes: what was asked is of an agent that is not there anymore.
    @Test(arguments: [true, false])
    func `another agent in the terminal of who asked is found before the question goes`(isInGroup: Bool) async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        if isInGroup { _ = try await house.form([asker, claude], window.0) } else { _ = try await house.connect(asker, claude, window.0) }
        async let answer = asker.say(.ask(to: nil, text: "do anterior"))
        if isInGroup {
            _ = try await groupQuestion(window.1) { $0 == [.waiting(.notListening)] }
        } else {
            _ = try await question(window.1) { $0 == .waiting(.notListening) }
        }
        // The one that asked still runs, and says that it is in the same conversation. It is only not the one in front.
        let run = try house.sleepers.new()
        house.moments.set(run, isIdle: true)
        house.factory.created[0].putInFront(SeenAgent(agent: .claudeCode, run: run))
        let hook = claude.listen()
        #expect(try await answer == .refused(.questionUnknown))
        if isInGroup { _ = try await groupQuestion(window.1) { $0 == [.notDelivered(.askerGone)] } }
        #expect(asker.run.isAlive)
        #expect(try await claude.received().isEmpty)
        house.sleepers.end(claude.run)
        #expect(try await hook.value == nil)
    }

    @Test func `taking one out ends its part at once, and the others go on`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), claude = try await house.add(.claudeCode, window)
        let codex = try await house.add(.codex, window)
        let group = try await house.form([asker, claude, codex], window.0)
        async let answers = asker.askAll(group)
        let asked = try await groupQuestion(window.1) { $0 == [.waiting(.notListening), .delivered] }
        let id = try #require(try await codex.received().first?.id)
        #expect(try await window.0.leave(codex.terminal, group: group) == .left(WireCut(alreadyGone: [asked.id])))
        #expect(try await codex.say(.answer(id, text: "tarde")) == .refused(.questionUnknown))
        #expect(try await codex.say(.connectedAgents) == .agents([], questions: []))
        #expect(try await window.0.leave(claude.terminal, group: group) == .wouldEnd)
        let hook = claude.listen()
        #expect(try await hook.value != nil)
        _ = try await groupQuestion(window.1) { $0 == [.delivered, .unanswered(.cut)] }
        #expect(try await claude.answer("a") == .noted)
        let states = try #require(try await answers)
        #expect(states.count == 2 && isAnswered(states[0], "a") && states[1] == .unanswered(.cut))
        // The agents and their terminals go on.
        #expect(claude.run.isAlive && codex.run.isAlive)
    }

    @Test func `an answer that waited for a window does not go when the person takes out who gave it`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), out = try await house.add(.claudeCode, window)
        let stays = try await house.add(.claudeCode, window), group = try await house.form([asker, out, stays], window.0)
        async let first = asker.askAll(group, "antes")
        for side in [out, stays] { #expect(try await side.listen().value != nil) }
        let before = try await groupQuestion(window.1) { $0 == [.delivered, .delivered] }
        #expect(try await out.answer("a") == .noted)
        #expect(try await stays.answer("b") == .noted)
        #expect(try await first?.count == 2)

        async let second = asker.askAll(group, "depois")
        for side in [out, stays] { #expect(try await side.listen().value != nil) }
        _ = try await groupQuestion(window.1) { $0 == [.delivered, .delivered] }
        try await house.leave(window.0)
        #expect(try await out.answer("sai") == .noted)
        #expect(try await stays.answer("fica") == .noted)
        // As the window does: the cut comes before the list.
        let (client, inbox) = try NexoServiceTests.window(house.core)
        #expect(try await client.leave(out.terminal, group: group) == .left(WireCut()))
        _ = try await client.request(.list, as: Session.self)
        let states = try #require(try await second)
        #expect(states.count == 2 && states[0] == .unanswered(.cut) && isAnswered(states[1], "fica"))
        // The person reads both, and which one did not go.
        #expect(await waitUntil { await inbox.groupQuestions.last?.receipts.map { $0.isWithheld == true } == [true, false] })
        let shown = await inbox.groupQuestions.last?.receipts.map(\.state) ?? []
        #expect(shown.count == 2 && isAnswered(shown[0], "sai") && isAnswered(shown[1], "fica"))
        // What had gone before is not taken back.
        guard case .askedAll(let old)? = try await asker.say(.readAnswer(before.id)) else {
            Issue.record("no question")
            return
        }
        #expect(old.count == 2 && isAnswered(old[0].state, "a") && isAnswered(old[1].state, "b"))
    }

    /// The connection with Codex is already open, and only the last step is missing.
    @Test func `a question that is about to go does not go when the group is dissolved`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let group = try await house.form([claude, codex], window.0)
        let isThere = DispatchSemaphore(value: 0), mayGo = DispatchSemaphore(value: 0)
        house.live.onAsked = {
            guard $0 == "thread/queue/list" else { return }
            isThere.signal()
            _ = mayGo.wait(timeout: .now() + 20)
        }
        async let answer = claude.say(.ask(to: AgentTag(of: group), text: "a"))
        // Also when something here fails first. This runs before the answer is waited for.
        defer { mayGo.signal() }
        #expect(await comes(isThere))
        #expect(try await window.0.dissolve(group: group) == WireCut())
        house.live.onAsked = { _ in }
        mayGo.signal()
        #expect(try await answer == .refused(.questionUnknown))
        #expect(await waitUntil { await window.1.endedGroups.map(\.reason) == [.dissolved] })
        #expect(await window.1.endedGroups.first?.hasConversation == false)
        // Another one shows that the first was looked at, and only this one went.
        let next = try await house.form([claude, codex], window.0)
        async let states = claude.askAll(next, "depois")
        _ = try await groupQuestion(window.1) { $0 == [.delivered] }
        #expect(house.live.started.count == 1 && house.live.started.first?.text.contains("depois") == true)
        #expect(try await codex.answer("b") == .noted)
        #expect(isAnswered(try await states?.first, "b"))
    }

    @Test func `a group and a wire between the same two take each question once`() async throws {
        let house = try House(), window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let group = try await house.form([claude, codex], window.0), wire = try await house.connect(claude, codex, window.0)
        async let all = claude.askAll(group, "pelo grupo")
        _ = try await groupQuestion(window.1) { $0 == [.delivered] }
        // Without saying whom: there is only one agent, and the wire is what the person made for these two.
        async let single = claude.ask("pelo cabo")
        #expect(try await question(window.1) { $0 == .waiting(.busy) }.wire == wire)
        let first = try await codex.received()
        #expect(first.map(\.text) == ["pelo grupo"])
        #expect(try await codex.answer("a") == .noted)
        #expect(isAnswered(try await all?.first, "a"))
        house.live.isWorking = false
        let asked = try await question(window.1) { $0 == .delivered }
        #expect(try await codex.say(.answer(asked.id, text: "b")) == .noted)
        #expect(isAnswered(try await single, "b"))
        let texts = house.live.started.map(\.text)
        #expect(texts.count == 2 && texts[0].contains("pelo grupo") && texts[1].contains("pelo cabo"))
    }

    @Test func `after too many messages a group waits for the person, in any of its terminals`() async throws {
        let house = try House { $0.wires.row = 2 }, window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let gemini = try await house.add(.antigravity, window)
        let group = try await house.form([claude, codex], outside: [gemini], window.0)
        async let first = claude.askAll(group)
        _ = try await groupQuestion(window.1) { $0 == [.delivered] }
        #expect(try await codex.answer("a") == .noted)
        #expect(isAnswered(try await first?.first, "a"))
        house.live.isWorking = false
        #expect(try await claude.askAll(group, "a segunda") == [.waiting(.paused)])
        #expect(await waitUntil { await window.1.groups.last?.isPaused == true })
        #expect(house.live.started.count == 1)
        window.0.sendInput(gemini.terminal, Data("\r".utf8))
        _ = try await groupQuestion(window.1) { $0 == [.delivered] }
        #expect(house.live.started.count == 2 && house.live.started.last?.text.contains("a segunda") == true)
        #expect(try await window.0.goOn(group: group))
        #expect(try await !window.0.goOn(group: UUID()))
    }

    @Test func `the service only puts in a group what is there, and of the same project`() async throws {
        let house = try House(), window = try await house.open(), client = window.0
        let claude = try await house.add(.claudeCode, window), other = try await house.add(.claudeCode, window)
        let far = try await house.add(.claudeCode, window, project: UUID()), gemini = try await house.add(.antigravity, window)
        func refusal(_ members: [GroupMember]) async throws -> GroupDenial? {
            guard case .refused(let reason) = try await client.form(AgentGroup(id: UUID(), name: "a", members: members)) else { return nil }
            return reason
        }
        #expect(try await refusal([claude.member(), far.member()]) == .terminal(far.terminal, .otherProject))
        #expect(try await refusal([claude.member(), gemini.member()]) == .tooFew)
        #expect(try await refusal([claude.member(), gemini.member(isOutside: true)]) == .tooFew)
        let nowhere = TerminalID()
        #expect(try await refusal([claude.member(), GroupMember(terminal: nowhere, agent: .codex)]) == .terminal(nowhere, .unknownTerminal))
        // Not the one that the person saw.
        let wrong = GroupMember(terminal: other.terminal, agent: .codex)
        #expect(try await refusal([claude.member(), wrong]) == .terminal(other.terminal, .agentChanged))
        #expect(await window.1.groups.isEmpty)
        let group = try await house.form([claude, other], client)
        #expect(try await client.join(far.member(), group: group) == .refused(.terminal(far.terminal, .otherProject)))
        #expect(try await client.join(gemini.member(), group: UUID()) == .refused(.gone))
    }

    // MARK: Windows

    @Test func `another window hears of the groups that are there, and of the ones that are over, until they are erased`() async throws {
        let house = try House(), window = try await house.open()
        let asker = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let third = try await house.add(.claudeCode, window), fourth = try await house.add(.claudeCode, window)
        let over = try await house.form([asker, codex], window.0)
        async let answers = asker.askAll(over)
        _ = try await groupQuestion(window.1) { $0 == [.delivered] }
        #expect(try await codex.answer("a") == .noted)
        #expect(isAnswered(try await answers?.first, "a"))
        _ = try await window.0.request(.close(codex.terminal, evenIfRunning: true), as: CloseResult.self)
        #expect(await waitUntil { await window.1.endedGroups.last?.id == over })
        let live = try await house.form([third, fourth], window.0)

        // With nobody there in between.
        window.0.close()
        #expect(await waitUntil { await house.core.windowCount == 0 })
        let (client, inbox) = try await house.open()
        #expect(await waitUntil { await inbox.endedGroups.map(\.id) == [over] })
        #expect(await waitUntil { await inbox.groupQuestions.count == 1 })
        let ended = try #require(await inbox.endedGroups.first)
        #expect(ended.reason == .terminalClosed && ended.hasConversation && ended.name == "Filtros")
        #expect(await inbox.groups.last?.id == live)
        let question = try #require(await inbox.groupQuestions.first)
        #expect(question.group == over && question.text == "Alguém mexeu?" && isAnswered(question.receipts.first?.state, "a"))
        try await client.erase(group: over)
        #expect(await waitUntil { await inbox.erasedGroups == [over] })
        let (_, last) = try await house.open()
        #expect(await waitUntil { await last.groups.map(\.id) == [live] })
        #expect(await last.endedGroups.isEmpty)
        #expect(await last.groupQuestions.isEmpty)
    }

    @Test func `without a window a group stays, nothing goes in it, and an answer waits for one`() async throws {
        let house = try House { $0.answerLimit = .milliseconds(300) }, window = try await house.open()
        let claude = try await house.add(.claudeCode, window), codex = try await house.add(.codex, window)
        let group = try await house.form([claude, codex], window.0)
        async let first = claude.askAll(group)
        let asked = try await groupQuestion(window.1) { $0 == [.delivered] }
        #expect(try await first?.count == 1)
        house.live.isWorking = false
        window.0.close()
        #expect(await waitUntil { await house.core.windowCount == 0 })
        #expect(try await claude.say(.ask(to: AgentTag(of: group), text: "sem janela")) == .refused(.noWindow))
        #expect(try await codex.answer("a") == .noted)
        guard case .asked(let held)? = try await claude.say(.readAnswer(asked.id)) else {
            Issue.record("no question")
            return
        }
        #expect(held.state == .delivered)
        let (_, inbox) = try await house.open()
        guard case .asked(let read)? = try await claude.say(.readAnswer(asked.id)) else {
            Issue.record("no question")
            return
        }
        #expect(isAnswered(read.state, "a") && house.live.started.count == 1)
        #expect(await waitUntil { await inbox.groups.last?.members.allSatisfy(\.isAllowed) == true })
    }
}
