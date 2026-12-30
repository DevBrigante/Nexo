import Foundation
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

/// Writes a text of two pages, in the place of the real reading. Each one says which writing it came from.
private final class Writer: HandoffWriting {
    struct Call: Sendable {
        let sources: [ConversationSource], head: HandoffHead?, files: [HandoffFile], mayMiss: [Agent]
    }

    private let state = Mutex<(calls: [Call], package: Result<HandoffPackage, AgentFailure>?)>(([], nil))
    /// Happens during the writing.
    let meanwhile = Mutex<(@Sendable () -> Void)?>(nil)
    /// What the last writing was told about when to end.
    let time = Mutex<(remaining: Double, stop: GitCommand.Stop)?>(nil)
    var calls: [Call] { state.withLock { $0.calls } }
    var count: Int { calls.count }
    /// In the place of the two pages.
    func answer(_ package: Result<HandoffPackage, AgentFailure>?) { state.withLock { $0.package = package } }

    func prepare(
        sources: [ConversationSource], head: HandoffHead?, files: [HandoffFile], mayMiss: [Agent],
        until deadline: GitCommand.Deadline, stop: GitCommand.Stop
    ) throws(AgentFailure) -> HandoffPackage {
        let (count, package) = state.withLock { state in
            state.calls.append(Call(sources: sources, head: head, files: files, mayMiss: mayMiss))
            return (state.calls.count, state.package)
        }
        time.withLock { $0 = (deadline.remaining(), stop) }
        meanwhile.withLock { $0 }?()
        return try package?.get() ?? Self.pages(count)
    }

    static func pages(_ count: Int, leftOutBeginning: Bool = false) -> HandoffPackage {
        HandoffPackage(leftOutBeginning: leftOutBeginning) { cursor, limit in
            guard limit == 24_000 else { return nil }
            return switch cursor {
            case nil: HandoffPage(text: "O-QUE-FOI-DITO \(count)", next: "p2", wasCut: false)
            case "p2": HandoffPage(text: "ANTES \(count)", next: nil, wasCut: false)
            default: nil
            }
        }
    }
}

/// What the system and the disk say.
private final class Facts: Sendable {
    /// Who the next requests come from. `nil` is a program that is not recognized.
    let caller = Mutex<AgentCaller?>(nil)
    let peer = Mutex<ProcessToken?>(ProcessToken(pid: 4242, version: 1))
    let changes = Mutex<Result<FolderChanges, AgentFailure>>(
        .success(FolderChanges(head: .branch("feat/one"), files: [HandoffFile(path: "novo.txt", isCommitted: false)]))
    )
    let isGone = Mutex(false)
    /// Happens while the conversations are looked for, and while Git is asked.
    let duringSearch = Mutex<(@Sendable () -> Void)?>(nil)
    let duringGit = Mutex<(@Sendable () -> Void)?>(nil)
    /// The Codexes that are linked, with the conversation of each one.
    let codexes = Mutex<[ProcessRun: AgentTrail.Reading]>([:])
    let unfollowed = Mutex<(@Sendable ([UnfollowedCodex], GitCommand.Deadline, GitCommand.Stop) -> FollowedWork)?>(nil)
    /// How long Git had, each time, in seconds.
    let gitTimes = Mutex<[Double]>([])
}

/// A service with one terminal, where Claude Code was before and Codex is now. The system, the disk and Git are of the test.
private final class House: Sendable {
    let core: ServiceCore
    let door: AgentDoor
    let factory = Factory()
    let writer = Writer()
    let terminal = TerminalID()
    let facts = Facts()
    private let hooks = Mutex<Int64>(1000)
    /// The conversation that each Antigravity said last.
    private let told = Mutex<[ProcessRun: String]>([:])

    static let conversation = "11111111-2222-3333-4444-555555555555"
    /// It is alive, which is all that is looked at.
    static let codex = ProcessRecord.read(getpid())!.run
    static let claude = ProcessRun(pid: 999_999, seconds: 1, microseconds: 0)
    static let antigravity = ProcessRun(pid: 999_997, seconds: 1, microseconds: 0)

    /// With a `home`, the conversations are found and read there, as the service does.
    init(
        home: URL? = nil, limits: AgentDoor.Limits = AgentDoor.Limits(), timing: ServiceCore.Timing = ServiceCore.Timing(), hasWriter: Bool = true,
        conversation: AgentTrail.Reading = .found(id: House.conversation, folder: "/private/tmp", hasStarted: true),
        clock: any Clock<Duration> = SuspendingClock()
    ) {
        let factory = factory, facts = facts
        core = ServiceCore(
            shell: { UserShell(path: "/bin/zsh", environment: [:]) }, idleTimeout: .seconds(60), timing: timing, power: FakePower(),
            opener: { _, folder, _, queue throws(NexoError) in factory.create(queue, folder: folder) },
            inspectFolder: { await inspector(nil).inspect($0, $1) },
            findConversation: { seen in
                seen.agent == .claudeCode ? conversation : facts.codexes.withLock { $0[seen.run] } ?? .nothing
            },
            lookAtLeft: { left in
                if let home { return ConversationFinder(home: home).ending(of: left) }
                return left.conversation == nil ? nil : .file(SessionMark(stat()))
            }
        )
        let sources = AgentDoor.Sources(
            peer: { _ in facts.peer.withLock { $0 } },
            caller: { _, _, _ in facts.caller.withLock { $0.map { .success($0) } ?? .failure(.outside) } },
            conversations: { conversations, silent, _, _ in
                facts.duringSearch.withLock { $0 }?()
                if let home {
                    do throws(AgentFailure) { return .success(try ConversationFinder(home: home).find(conversations, silent: silent)) } catch {
                        return .failure(error)
                    }
                }
                if facts.isGone.withLock({ $0 }) { return .failure(AgentFailure(.conversationUnreadable, agent: .claudeCode)) }
                let sources = conversations.map {
                    ConversationSource(agent: $0.agent, id: $0.id, content: .file(SessionFile(root: "/", names: ["a"])), began: $0.began)
                }
                let missing = silent.isEmpty ? nil : AgentFailure(.conversationUnknown, agent: .antigravity)
                return .success(FoundConversations(sources: sources, missing: missing))
            },
            files: { _, _, deadline, _ in
                facts.gitTimes.withLock { $0.append(deadline.remaining()) }
                facts.duringGit.withLock { $0 }?()
                return facts.changes.withLock { $0 }
            },
            unfollowed: { work, deadline, stop in
                facts.unfollowed.withLock { $0 }?(work, deadline, stop) ?? FollowedWork(isMissing: true)
            }
        )
        let real: (any HandoffWriting)? = home == nil ? writer : ConversationWriter()
        door = AgentDoor(core: core, writer: hasWriter ? real : nil, limits: limits, sources: sources, clock: clock)
    }

    /// The terminal with a window that shows it.
    func open() async throws -> (NexoClient, Inbox) {
        let (client, inbox) = try window(core)
        _ = try await client.request(.list, as: Session.self)
        _ = try await NexoServiceTests.open(client, terminal)
        return (client, inbox)
    }

    /// Claude Code was in front, and then Codex.
    func switchAgents(_ inbox: Inbox, to run: ProcessRun = House.codex) async throws {
        try await bringToFront(.claudeCode, Self.claude, inbox)
        try await bringToFront(.codex, run, inbox)
        recognize(run)
    }

    func bringToFront(_ agent: Agent, _ run: ProcessRun, _ inbox: Inbox) async throws {
        try await bringToFront(agent, run, inbox, in: 0, terminal)
    }

    /// In the terminal that was opened in this place.
    func bringToFront(_ agent: Agent, _ run: ProcessRun, _ inbox: Inbox, in place: Int, _ terminal: TerminalID) async throws {
        let shell = factory.created[place]
        shell.putInFront(SeenAgent(agent: agent, run: run))
        shell.emit("x")
        try #require(await waitUntil { await inbox.states(terminal).last?.agent == agent })
    }

    /// The next requests come from this agent, in the terminal that was opened in this place.
    func recognize(_ run: ProcessRun, _ agent: Agent, in place: Int, _ terminal: TerminalID) {
        let shell = ProcessRun(pid: factory.created[place].pid, seconds: 1, microseconds: 0)
        facts.caller.withLock { $0 = AgentCaller(terminal: terminal, shell: shell, agent: agent, run: run, chain: [run, shell]) }
    }

    /// What the service would go on with, for who the next requests come from. By then it looked at each agent that left.
    @discardableResult
    func work() async throws -> ServiceCore.EarlierWork {
        let caller = try #require(facts.caller.withLock { $0 })
        return try await core.earlierWork(for: caller, core.admit(caller))
    }

    /// Antigravity comes to the front, and its hook says the conversations, one after the other: the end of a turn in each, and
    /// before it the start of every one but the first.
    func runAntigravity(_ inbox: Inbox, _ conversations: String..., as run: ProcessRun = House.antigravity) async throws {
        try await bringToFront(.antigravity, run, inbox)
        recognize(run, .antigravity)
        for id in conversations {
            let last = told.withLock { $0.updateValue(id, forKey: run) }
            if let last, last != id { try #require(try await tell(id, hasStarted: false) == .noted) }
            try #require(try await tell(id) == .noted)
        }
    }

    /// What the hook of Antigravity sends. Without `start`, it started after all the ones before it.
    func tell(
        _ id: String, hasStarted: Bool = true, start: Int64? = nil, by hook: ProcessRun? = nil
    ) async throws -> AgentAnswer? {
        let hook = hook ?? ProcessRun(
            pid: 999_000, seconds: start ?? hooks.withLock { $0 += 1; return $0 }, microseconds: 0
        )
        facts.caller.withLock { caller in
            caller = caller.map {
                AgentCaller(
                    terminal: $0.terminal, shell: $0.shell, agent: $0.agent, run: $0.run,
                    chain: [hook] + $0.chain.filter { $0.pid != hook.pid }, isDirect: $0.isDirect
                )
            }
        }
        return try await send(AgentMessage.encode(.conversation(id: #require(UUID(uuidString: id)), hasStarted: hasStarted)))
    }

    func recognize(_ run: ProcessRun = House.codex, _ agent: Agent = .codex, isDirect: Bool = true) {
        let shell = ProcessRun(pid: factory.created[0].pid, seconds: 1, microseconds: 0)
        facts.caller.withLock {
            $0 = AgentCaller(terminal: terminal, shell: shell, agent: agent, run: run, chain: [run, shell], isDirect: isDirect)
        }
    }

    func connect() throws -> Channel {
        let (agentSide, serviceSide) = try socketPair()
        Task { await door.receive(serviceSide) }
        return Channel(descriptor: agentSide, inputLimit: AgentMessage.answerLimit)
    }

    func ask(_ cursor: String? = nil) async throws -> AgentAnswer? {
        try await send(AgentMessage.encode(.previousContext(cursor: cursor)))
    }

    func send(_ frame: Frame) async throws -> AgentAnswer? {
        let channel = try connect()
        defer { channel.close() }
        channel.send(frame)
        return try await channel.next().flatMap(AgentMessage.readAnswer)
    }

    /// The open question, once there is one that is not in `earlier`.
    func question(_ inbox: Inbox, after earlier: [UUID] = []) async throws -> HandoffQuestion {
        var found: HandoffQuestion?
        _ = await waitUntil {
            for case .handoffAsked(let question) in await inbox.events where !earlier.contains(question.id) { found = question }
            return found != nil
        }
        return try #require(found)
    }
}

private extension Inbox {
    var refusals: [HandoffRefusal] { events.compactMap { if case .handoffRefused(let refusal) = $0 { refusal } else { nil } } }
    func hasSettled(_ question: HandoffQuestion) -> Bool { events.contains(.handoffSettled(question.id)) }
    var questions: [HandoffQuestion] { events.compactMap { if case .handoffAsked(let question) = $0 { question } else { nil } } }
}

private func first(_ count: Int = 1) -> AgentAnswer { .page(text: "O-QUE-FOI-DITO \(count)", next: "p2", wasCut: false) }
private func second(_ count: Int = 1) -> AgentAnswer { .page(text: "ANTES \(count)", next: nil, wasCut: false) }

@Suite(.timeLimit(.minutes(2))) struct AgentDoorTests {
    @Test func `with a yes that text goes out, page by page, and nothing else is asked`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(question.terminal == house.terminal && question.from == [.claudeCode] && question.to == .codex && !question.leftOutBeginning)
        // It is already written, and nobody has it.
        #expect(house.writer.count == 1)
        #expect(try await house.ask("p2") == .refused(.cursorExpired))
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
        #expect(await waitUntil { await inbox.hasSettled(question) })

        #expect(try await house.ask("p2") == second())
        #expect(try await house.ask("p3") == .refused(.cursorExpired))
        // Again from the start, it is the same text: what was said since then is not in it.
        #expect(try await house.ask() == first())
        #expect(try await house.ask("p2") == second())
        #expect(await inbox.questions == [question])
        let calls = house.writer.calls
        #expect(calls.count == 1 && calls[0].sources.map(\.id) == [House.conversation])
        #expect(calls[0].files.map(\.path) == ["novo.txt"])
        #expect(calls[0].head == .branch("feat/one") && question.head == .branch("feat/one"))
        // Answered already.
        #expect(try await !client.answer(question, allow: true))
    }

    @Test func `after a no nothing goes, and the same agent does not ask again by itself`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(try await client.answer(question, allow: false))
        #expect(try await answer == .refused(.denied))
        for _ in 0..<3 { #expect(try await house.ask() == .refused(.denied)) }
        #expect(try await house.ask("p2") == .refused(.cursorExpired))
        #expect(await inbox.questions == [question])
        #expect(house.writer.count == 1)
    }

    @Test func `the same agent opened again is another text and another question`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
        // The parent of these tests, which is alive too.
        let again = try #require(ProcessRecord.read(getppid())).run
        house.factory.created[0].putInFront(SeenAgent(agent: .codex, run: again))
        house.recognize(again)
        #expect(try await house.ask("p2") == .refused(.cursorExpired))
        // Nobody can tell the conversation of the Codex before it.
        #expect(try await house.ask() == .refused(.conversationUnknown, agent: .codex))
        // With another one in front, the first does not have its text anymore either.
        house.recognize()
        house.factory.created[0].emit("x")
        #expect(await waitUntil { (try? await house.ask("p2")) == .refused(.cursorExpired) })
    }

    @Test func `whoever is not recognized hears only that, whatever it says`() async throws {
        let house = House()
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        house.facts.caller.withLock { $0 = nil }
        #expect(try await house.ask() == .refused(.unrecognized))
        let channel = try house.connect()
        channel.send(Frame(kind: .control, body: Data("{".utf8)))
        #expect(try await channel.next().flatMap(AgentMessage.readAnswer) == .refused(.unrecognized))
        channel.close()

        house.recognize()
        house.facts.peer.withLock { $0 = nil }
        #expect(try await house.ask() == .refused(.unrecognized))
        #expect(house.writer.count == 0)
        #expect(await inbox.questions.isEmpty)
    }

    @Test func `a program that takes the place of the agent during the question gets nothing`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        house.facts.peer.withLock { $0 = ProcessToken(pid: 4242, version: 2) }
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == .refused(.unrecognized))
    }

    @Test func `requests of the window, other versions and noise are refused`() async throws {
        let house = House()
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        func answer(_ frame: Frame) async throws -> AgentAnswer? {
            let channel = try house.connect()
            defer { channel.close() }
            channel.send(frame)
            return try? await channel.next().flatMap(AgentMessage.readAnswer)
        }
        for request in [Request.list, .shutdownService, .close(house.terminal, evenIfRunning: true), .hello(version: protocolVersion)] {
            #expect(try await answer(Message.encode(request, n: 1)) == .refused(.invalidRequest))
        }
        #expect(try await answer(AgentMessage.encode(.previousContext(cursor: nil), version: 28)) == .refused(.versionMismatch))
        #expect(try await answer(Frame(kind: .control, body: Data("[]".utf8))) == .refused(.invalidRequest))
        #expect(try await answer(Frame(kind: .input, terminal: house.terminal, bytes: Data("exit\r".utf8))) == .refused(.invalidRequest))
        // Larger than any request: it is not even read.
        #expect(try await answer(Frame(kind: .control, body: Data(count: AgentMessage.requestLimit + 1))) == nil)
        #expect(house.factory.created[0].typed.isEmpty && !house.factory.created[0].terminated)
        // And the door goes on.
        #expect(try await house.ask("p9") == .refused(.cursorExpired))
    }

    @Test func `without a window nobody is asked`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        client.close()
        #expect(await waitUntil { (try? await house.ask()) == .refused(.noWindow) })
    }

    @Test func `a window that leaves with the question open is an answer, and with another one it goes on`() async throws {
        let house = House()
        let (first, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        let (second, other) = try window(house.core)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        // The one that comes later hears of it with the list.
        _ = try await second.request(.list, as: Session.self)
        #expect(try await house.question(other) == question)
        first.close()
        #expect(await waitUntil { await house.core.windowCount == 1 })
        #expect(await !other.hasSettled(question))
        second.close()
        #expect(try await answer == .refused(.noWindow))
    }

    @Test func `without an answer the agent goes on, and a later yes is for its next request`() async throws {
        var timing = ServiceCore.Timing()
        timing.handoffLimit = .milliseconds(300)
        let house = House(timing: timing)
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        for _ in 0..<2 { #expect(try await house.ask() == .refused(.noAnswer)) }
        let question = try await house.question(inbox)
        #expect(await inbox.questions == [question])
        #expect(await !inbox.hasSettled(question))
        #expect(try await client.answer(question, allow: true))
        #expect(try await house.ask() == first())
        #expect(house.writer.count == 1)
    }

    @Test func `a text nobody answers about, or uses, does not stay in memory`() async throws {
        var timing = ServiceCore.Timing()
        timing.handoffLimit = .milliseconds(100)
        // Long enough for the question to be there first, also on a busy Mac.
        timing.handoffs.package = .seconds(3)
        let house = House(timing: timing)
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        #expect(try await house.ask() == .refused(.noAnswer))
        let question = try await house.question(inbox)
        #expect(await waitUntil { await inbox.hasSettled(question) })
        #expect(try await !client.answer(question, allow: true))
        #expect(try await house.ask("p2") == .refused(.cursorExpired))
    }

    @Test func `two requests at the same time are one question`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(try await house.ask() == .refused(.alreadyAsking))
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
    }

    @Test func `an agent that leaves in the middle leaves the question for the next request`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        let channel = try house.connect()
        channel.send(try AgentMessage.encode(.previousContext(cursor: nil)))
        let question = try await house.question(inbox)
        channel.close()
        #expect(await waitUntil { await house.core.waiterCount == 0 })
        #expect(await !inbox.hasSettled(question))
        async let answer = house.ask()
        #expect(await waitUntil { await house.core.waiterCount == 1 })
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
    }

    /// Its last look at the text comes after it was written, and there is nobody to ask for anymore.
    @Test func `an agent that exits while its text is written leaves no question`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        let agent = Process()
        agent.executableURL = URL(filePath: "/bin/sleep")
        agent.arguments = ["60"]
        try agent.run()
        defer { agent.terminate() }
        let run = try #require(ProcessRecord.read(agent.processIdentifier)).run
        try await house.switchAgents(inbox, to: run)
        house.writer.meanwhile.withLock {
            $0 = {
                kill(run.pid, SIGKILL)
                while run.isAlive { usleep(1000) }
            }
        }
        #expect(try await house.ask() == .refused(.unavailable))
        #expect(house.writer.count == 1)
        // Whatever the service had to tell came before this answer.
        _ = try await client.request(.list, as: Session.self)
        #expect(await inbox.questions.isEmpty)
    }

    @Test func `a second request in the same connection ends it`() async throws {
        let house = House()
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        let channel = try house.connect()
        let request = try AgentMessage.encode(.previousContext(cursor: nil))
        channel.send(request)
        _ = try await house.question(inbox)
        channel.send(request)
        #expect(try await channel.next() == nil)
    }

    @Test func `the question goes away with the terminal, and with another agent in front`() async throws {
        for isClosed in [true, false] {
            let house = House()
            let (client, inbox) = try await house.open()
            try await house.switchAgents(inbox)
            async let answer = house.ask()
            let question = try await house.question(inbox)
            if isClosed {
                _ = try await client.request(.close(house.terminal, evenIfRunning: true), as: CloseResult.self)
            } else {
                let next = SeenAgent(agent: .antigravity, run: ProcessRun(pid: 999_998, seconds: 1, microseconds: 0))
                house.factory.created[0].putInFront(next)
                house.factory.created[0].emit("x")
            }
            #expect(try await answer == .refused(.unavailable))
            #expect(await waitUntil { await inbox.hasSettled(question) })
            #expect(try await !client.answer(question, allow: true))
        }
    }

    @Test func `the end of the service is an answer`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        async let answer = house.ask()
        _ = try await house.question(inbox)
        _ = try await client.request(.shutdownService, as: Done.self)
        #expect(try await answer == .refused(.serviceEnding))
        #expect(try await house.ask() != first())
    }

    @Test func `nobody is asked about a text that could not be written whole`() async throws {
        let house = House()
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        house.facts.isGone.withLock { $0 = true }
        #expect(try await house.ask() == .refused(.conversationUnreadable, agent: .claudeCode))
        house.facts.isGone.withLock { $0 = false }
        house.facts.changes.withLock { $0 = .failure(AgentFailure(.filesUnreadable)) }
        for _ in 0..<2 { #expect(try await house.ask() == .refused(.filesUnreadable)) }
        #expect(house.writer.count == 0)
        house.facts.changes.withLock { $0 = .success(FolderChanges()) }
        house.writer.answer(.failure(AgentFailure(.conversationUnreadable, agent: .claudeCode)))
        #expect(try await house.ask() == .refused(.conversationUnreadable, agent: .claudeCode))
        #expect(await inbox.questions.isEmpty)
        // Each thing twice, from the same agent.
        #expect(await inbox.refusals == [HandoffRefusal.Reason.unreadable, .notGathered].map {
            HandoffRefusal(terminal: house.terminal, from: [.claudeCode], to: .codex, reason: $0)
        })
    }

    /// Whatever takes too long, the person hears the same.
    @Test(arguments: ["search", "git", "writing"])
    func `a text that is not ready in time is told to the person and to the agent`(slow: String) async throws {
        let limits = AgentDoor.Limits(), limit = slow == "search" ? limits.search : limits.writing
        let clock = ManualClock(), house = House(limits: limits, clock: clock)
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        // Only the end of the test lets it go on.
        let end = DispatchSemaphore(value: 0), hasStarted = Mutex(false)
        defer { end.signal() }
        let wait: @Sendable () -> Void = {
            hasStarted.withLock { $0 = true }
            end.wait()
        }
        switch slow {
        case "search": house.facts.duringSearch.withLock { $0 = wait }
        case "git": house.facts.duringGit.withLock { $0 = wait }
        default: house.writer.meanwhile.withLock { $0 = wait }
        }
        async let answer = house.ask()
        try #require(await waitUntil { hasStarted.withLock { $0 } && clock.waits.contains(limit) })
        clock.advance(by: limit)
        #expect(try await answer == .refused(.notGathered))
        #expect(await waitUntil { await !inbox.refusals.isEmpty })
        #expect(await inbox.refusals == [
            HandoffRefusal(terminal: house.terminal, from: [.claudeCode], to: .codex, reason: .notGathered),
        ])
        #expect(await inbox.questions.isEmpty)
    }

    /// The next test needs it: whoever sleeps would end it by itself.
    @Test func `the clock that wakes nobody does not let go of who comes after the deadline`() async throws {
        let clock = ManualClock(wakes: false), hasEnded = Mutex(false)
        clock.advance(by: .seconds(2))
        let sleep = Task {
            defer { hasEnded.withLock { $0 = true } }
            try await clock.sleep(until: clock.now.advanced(by: .seconds(-1)), tolerance: nil)
        }
        #expect(await waitUntil { !clock.waits.isEmpty || hasEnded.withLock { $0 } })
        #expect(clock.waits == [.seconds(-1)] && !hasEnded.withLock { $0 })
        sleep.cancel()
        await #expect(throws: CancellationError.self) { try await sleep.value }
    }

    /// The reading ends right at the deadline, and whoever waits for it never gives up: only the reading can say it.
    @Test func `what was cut short by the deadline is not told as something else`() async throws {
        let clock = ManualClock(wakes: false), limits = AgentDoor.Limits(), house = House(limits: limits, clock: clock)
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        house.writer.meanwhile.withLock { $0 = { clock.advance(by: limits.writing) } }
        house.writer.answer(.failure(AgentFailure(.conversationUnreadable, agent: .claudeCode)))
        #expect(try await house.ask() == .refused(.notGathered))
        #expect(await waitUntil { await !inbox.refusals.isEmpty })
        #expect(await inbox.refusals.map(\.reason) == [.notGathered])
    }

    @Test(arguments: [(writing: 15, git: 5), (3, 3)])
    func `Git has its own time, and never more than what is left for the whole text`(writing: Int, git: Int) async throws {
        var limits = AgentDoor.Limits()
        limits.writing = .seconds(writing)
        let house = House(limits: limits, clock: ManualClock())
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        async let answer = house.ask()
        #expect(try await client.answer(try await house.question(inbox), allow: false))
        #expect(try await answer == .refused(.denied))
        #expect(house.facts.gitTimes.withLock { $0 } == [Double(git)])
    }

    @Test func `an agent that leaves while the text is put together is not something the person hears of`() async throws {
        var timing = ServiceCore.Timing()
        timing.handoffs.requests = .max
        let house = House(timing: timing)
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        let hasStarted = Mutex(false), end = DispatchSemaphore(value: 0)
        house.facts.duringGit.withLock {
            $0 = {
                hasStarted.withLock { $0 = true }
                end.wait()
            }
        }
        let channel = try house.connect()
        channel.send(try AgentMessage.encode(.previousContext(cursor: nil)))
        try #require(await waitUntil { hasStarted.withLock { $0 } })
        channel.close()
        house.facts.duringGit.withLock { $0 = nil }
        defer { end.signal() }
        // Its place is free once the service is done with it.
        async let answer = {
            while true {
                let answer = try await house.ask()
                guard answer == .refused(.alreadyAsking) else { return answer }
                await Task.yield()
            }
        }()
        let question = try await house.question(inbox)
        #expect(try await client.answer(question, allow: false))
        #expect(try await answer == .refused(.denied))
        #expect(await inbox.refusals.isEmpty)
    }

    /// The window never reads it by itself: the branch may be another one by then.
    @Test func `the question says where the folder is as the text does`() async throws {
        for head in [HandoffHead.commit("4c1e9ab"), nil] {
            let house = House()
            let (client, inbox) = try await house.open()
            try await house.switchAgents(inbox)
            house.facts.changes.withLock { $0 = .success(FolderChanges(head: head)) }
            async let answer = house.ask()
            let question = try await house.question(inbox)
            house.facts.changes.withLock { $0 = .success(FolderChanges(head: .branch("another"))) }
            #expect(question.head == head && house.writer.calls.map(\.head) == [head])
            #expect(try await client.answer(question, allow: true))
            #expect(try await answer == first())
        }
    }

    @Test func `an agent that insists does not make the person hear the same again, not even opened again`() async throws {
        let house = House(conversation: .doubtful)
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        let refusal = HandoffRefusal(terminal: house.terminal, from: [.claudeCode], to: .codex, reason: .unknown)
        for _ in 0..<3 { #expect(try await house.ask() == .refused(.conversationUnknown, agent: .claudeCode)) }
        // Whatever was told is ahead of this answer.
        _ = try await client.request(.list, as: Session.self)
        #expect(await inbox.refusals == [refusal])

        // The parent of these tests, which is alive too.
        let next = try #require(ProcessRecord.read(getppid())).run
        try await house.switchAgents(inbox, to: next)
        #expect(try await house.ask() == .refused(.conversationUnknown, agent: .claudeCode))
        _ = try await client.request(.list, as: Session.self)
        #expect(await inbox.refusals == [refusal])
    }

    @Test func `the writing knows until when it may go on, and that nobody waits for it anymore`() async throws {
        let limits = AgentDoor.Limits(), clock = ManualClock(), house = House(limits: limits, clock: clock)
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        let writer = house.writer, isReleased = Mutex(false)
        // As an agent that does not answer, and whoever waits for it looks at the stop.
        writer.meanwhile.withLock {
            $0 = {
                while writer.time.withLock({ $0?.stop.isAsked }) == false { usleep(1000) }
                isReleased.withLock { $0 = true }
            }
        }
        async let answer = house.ask()
        try #require(await waitUntil { writer.time.withLock { $0 != nil } && clock.waits.contains(limits.writing) })
        #expect(!isReleased.withLock { $0 })
        clock.advance(by: limits.writing)
        #expect(try await answer == .refused(.notGathered))
        #expect(await waitUntil { isReleased.withLock { $0 } })
        #expect(writer.time.withLock { $0?.remaining } == 15)
    }

    @Test func `what stays is said to the person and to the agent`() async throws {
        for isBeginning in [true, false] {
            let house = House()
            let (client, inbox) = try await house.open()
            try await house.switchAgents(inbox)
            // The beginning of the conversation, or the names of some files.
            house.writer.answer(.success(Writer.pages(1, leftOutBeginning: isBeginning)))
            house.facts.changes.withLock { $0 = .success(FolderChanges(isWhole: isBeginning)) }
            async let answer = house.ask()
            let question = try await house.question(inbox)
            #expect(question.leftOutBeginning == isBeginning)
            #expect(try await client.answer(question, allow: true))
            #expect(try await answer == .page(text: "O-QUE-FOI-DITO 1", next: "p2", wasCut: true))
        }
    }

    @Test func `a page much larger than what was asked for does not leave`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        house.writer.answer(.success(HandoffPackage(leftOutBeginning: false) { _, _ in
            HandoffPage(text: String(repeating: "a", count: 65 << 10), next: nil, wasCut: false)
        }))
        async let answer = house.ask()
        #expect(try await client.answer(house.question(inbox), allow: true))
        #expect(try await answer == .refused(.unavailable))
    }

    @Test func `an earlier agent nobody can tell the conversation of is a refusal with its name`() async throws {
        let house = House(conversation: .doubtful)
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        #expect(try await house.ask() == .refused(.conversationUnknown, agent: .claudeCode))
    }

    // MARK: A Codex that nobody followed

    private static let work = "0198a4c2-1111-7000-8000-0123456789ab", otherWork = "0198a4c2-2222-7000-8000-0123456789ab"

    /// A terminal, and a server of Codex that knows when something was asked. Each plain one started some seconds before it is seen.
    private final class Codexes: Sendable {
        let house: House
        private let server: ScriptedServer
        private let folder = TestFolder.new("codex")
        private let count = Mutex<Int32>(0)

        /// `home` is where the plain ones keep their conversations, when it is not in the same folder as the linked one.
        init(home: String? = nil, isHomeKnown: Bool = true) throws {
            house = House()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let path = try #require(CodexHome.realFolder(folder.path)), program = path + "/codex", me = House.codex
            try Data().write(to: URL(filePath: program))
            let server = ScriptedServer(home: path)
            self.server = server
            server.conversations = [:]
            var servers = CodexServers(folder: folder)
            servers.connect = { _ in server.connect() }
            servers.peer = { _ in getpid() }
            var link = CodexLink(name: "0123456789abcdef", terminal: house.terminal, interface: me, server: me, hasTitle: true)
            link.program = CodexHome.Place.program(program)
            link.home = try CodexHome(program: #require(link.program), folder: path)
            house.facts.unfollowed.withLock { [servers, link] in
                $0 = { passages, deadline, stop in
                    let passages = passages.map { passage in
                        var passage = passage
                        passage.home = isHomeKnown ? home ?? path : nil
                        passage.later = passage.later.map { var past = $0; past.codex = link; return past }
                        return passage
                    }
                    return servers.follow(passages, until: deadline, stop: stop)
                }
            }
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        private func newRun(age: Int = 0) -> ProcessRun {
            ProcessRun(pid: 999_000 + count.withLock { $0 += 1; return $0 }, seconds: Int64(Date().timeIntervalSince1970) - Int64(age), microseconds: 0)
        }

        /// `codex`, open for this many seconds, where something is asked in these conversations right after it started, if any.
        func plain(_ ids: String?..., age: Int = 2, inbox: Inbox) async throws {
            let run = newRun(age: age), then = Int(run.start.timeIntervalSince1970) + 1
            try await house.bringToFront(.codex, run, inbox)
            for id in ids.compactMap(\.self) {
                server.conversations[id, default: .init(turns: [], began: then)].turns.append("olá")
                server.conversations[id]?.times.append(then)
            }
        }

        /// Something was said in it, some time ago.
        func keep(_ id: String) { server.conversations[id] = .init(times: [1000]) }

        /// `nexo codex resume`, and the conversation. Nothing is asked in it.
        func resume(_ id: String, _ inbox: Inbox) async throws {
            let run = newRun()
            house.facts.codexes.withLock { $0[run] = .found(id: id, folder: "/a", hasStarted: true) }
            try await house.bringToFront(.codex, run, inbox)
        }

        /// The same, in another terminal, where something is asked.
        func workElsewhere(in id: String, _ client: NexoClient, _ inbox: Inbox) async throws {
            let terminal = TerminalID(), run = newRun(), now = Int(Date().timeIntervalSince1970)
            _ = try await NexoServiceTests.open(client, terminal)
            house.facts.codexes.withLock { $0[run] = .found(id: id, folder: "/a", hasStarted: true) }
            let shell = house.factory.created[1]
            shell.putInFront(SeenAgent(agent: .codex, run: run))
            shell.emit("x")
            try #require(await waitUntil { await inbox.states(terminal).last?.agent == .codex })
            server.conversations[id] = .init(times: [now], began: now)
        }

        /// Claude Code asks for the earlier work.
        func claude(_ inbox: Inbox) async throws {
            try await house.bringToFront(.claudeCode, House.codex, inbox)
            house.recognize(House.codex, .claudeCode)
        }
    }

    /// All that the window says to do: leave Claude Code, `nexo codex resume`, choose, leave Codex, and open Claude Code again.
    @Test func `the conversation of a plain Codex goes to the next agent once the person went back to it`() async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        try await codexes.plain(Self.work, age: 6, inbox: inbox)
        try await codexes.claude(inbox)
        #expect(try await house.ask() == .refused(.conversationUnknown, agent: .codex))
        try await codexes.resume(Self.work, inbox)
        try await codexes.claude(inbox)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(question.from == [.codex] && question.to == .claudeCode)
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
        #expect(house.writer.calls.map { $0.sources.map(\.id) } == [[Self.work]])
    }

    @Test(arguments: [false, true]) func `of two conversations of plain Codexes, one may stay, and the person hears of it`(isWhole: Bool) async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        try await codexes.plain(Self.work, age: 10, inbox: inbox)
        try await codexes.claude(inbox)
        try await codexes.plain(Self.otherWork, inbox: inbox)
        try await codexes.claude(inbox)
        try await codexes.resume(Self.work, inbox)
        try await codexes.claude(inbox)
        if isWhole {
            try await codexes.resume(Self.otherWork, inbox)
            try await codexes.claude(inbox)
        }
        try await expectWarning(isWhole ? [Self.work, Self.otherWork] : [Self.work], house, client, inbox)
    }

    /// Claude Code asks, and what goes is of these conversations.
    private func expectWarning(
        _ ids: [String], of agents: [Agent] = [.codex], _ house: House, _ client: NexoClient, _ inbox: Inbox
    ) async throws {
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(question.from == [.codex] && question.mayMiss == agents)
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
        #expect(house.writer.calls.map(\.mayMiss) == [agents] && house.writer.calls.map { $0.sources.map(\.id) } == [ids])
    }

    /// `/new` in the same Codex, and only one of the two is gone back to. Or only one, and where it was kept is not known.
    @Test(arguments: [true, false]) func `whatever a plain Codex had, the person and the agent hear that one may be missing`(isHomeKnown: Bool) async throws {
        let codexes = try Codexes(isHomeKnown: isHomeKnown), house = codexes.house, (client, inbox) = try await house.open()
        try await codexes.plain(Self.work, isHomeKnown ? Self.otherWork : nil, inbox: inbox)
        try await codexes.claude(inbox)
        try await codexes.resume(Self.work, inbox)
        try await codexes.claude(inbox)
        try await expectWarning([Self.work], house, client, inbox)
    }

    /// The first conversation goes up to where the linked one left it, and the plain one went on with it.
    @Test func `a plain Codex that went back to a conversation that goes is not known as a whole`() async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        codexes.keep(Self.work)
        try await codexes.resume(Self.work, inbox)
        try await codexes.claude(inbox)
        try await codexes.plain(Self.work, Self.otherWork, inbox: inbox)
        try await codexes.claude(inbox)
        try await codexes.resume(Self.otherWork, inbox)
        try await codexes.claude(inbox)
        try await expectWarning([Self.work, Self.otherWork], house, client, inbox)
    }

    /// The same in a few seconds, also without anyone going back to the other one. A command as `codex --version` says nothing.
    /// Far from the five seconds from which it is refused, for a slow machine.
    @Test(arguments: [(2, true), (2, false), (0, false)])
    func `a plain Codex of a few seconds may have had something, and a command did not`(age: Int, isBack: Bool) async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        codexes.keep(Self.work)
        try await codexes.resume(Self.work, inbox)
        try await codexes.claude(inbox)
        if age == 0 { try await codexes.plain(nil, age: age, inbox: inbox) } else {
            try await codexes.plain(Self.work, Self.otherWork, age: age, inbox: inbox)
        }
        try await codexes.claude(inbox)
        if isBack {
            try await codexes.resume(Self.otherWork, inbox)
            try await codexes.claude(inbox)
        }
        try await expectWarning(isBack ? [Self.work, Self.otherWork] : [Self.work], of: age == 0 ? [] : [.codex], house, client, inbox)
    }

    /// Nobody can tell in which of the two terminals that work was.
    @Test func `a conversation that another terminal goes to later does not take the warning away`() async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        try await codexes.plain(Self.work, Self.otherWork, inbox: inbox)
        // While it is still here.
        try await codexes.workElsewhere(in: Self.otherWork, client, inbox)
        try await codexes.claude(inbox)
        try await codexes.resume(Self.work, inbox)
        try await codexes.claude(inbox)
        try await expectWarning([Self.work], house, client, inbox)
    }

    /// With work in another conversation of that folder meanwhile, nothing says that it was not here.
    @Test(arguments: [false, true]) func `a plain Codex that was open for nothing holds nothing, when that can be seen`(isBusy: Bool) async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        try await codexes.plain(nil, inbox: inbox)
        codexes.keep(Self.work)
        if isBusy { try await codexes.workElsewhere(in: Self.otherWork, client, inbox) }
        try await codexes.claude(inbox)
        try await codexes.resume(Self.work, inbox)
        try await codexes.claude(inbox)
        try await expectWarning([Self.work], of: isBusy ? [.codex] : [], house, client, inbox)
    }

    /// Claude Code, then `codex`, which the window says to open again with `nexo codex`. That one asks.
    @Test(arguments: [false, true]) func `a plain Codex between the work and the linked one does not hold it`(hasWork: Bool) async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        try await house.bringToFront(.claudeCode, House.claude, inbox)
        try await codexes.plain(hasWork ? Self.work : nil, inbox: inbox)
        codexes.keep(Self.otherWork)
        house.facts.codexes.withLock { $0[House.codex] = .found(id: Self.otherWork, folder: "/a", hasStarted: true) }
        house.factory.created[0].putInFront(SeenAgent(agent: .codex, run: House.codex))
        house.recognize()
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(question.from == [.claudeCode] && question.to == .codex && question.mayMiss == (hasWork ? [.codex] : []))
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
    }

    /// `CODEX_HOME=… codex`, and later `nexo codex`, which knows nothing of it.
    @Test func `an agent that nobody followed holds nothing, and what may be missing is never silent`() async throws {
        let codexes = try Codexes(home: "/elsewhere"), house = codexes.house, (client, inbox) = try await house.open()
        try await codexes.plain(Self.work, inbox: inbox)
        func askAsCodex() async throws -> AgentAnswer? {
            house.facts.codexes.withLock { $0[House.codex] = .found(id: Self.otherWork, folder: "/a", hasStarted: true) }
            try await house.bringToFront(.codex, House.codex, inbox)
            house.recognize()
            return try await house.ask()
        }
        codexes.keep(Self.otherWork)
        // There is nothing else, and so no question where to say it.
        #expect(try await askAsCodex() == .refused(.conversationUnknown, agent: .codex))
        try await house.bringToFront(.claudeCode, House.claude, inbox)
        try await house.bringToFront(.antigravity, House.antigravity, inbox)
        async let answer = askAsCodex()
        let question = try await house.question(inbox)
        #expect(question.from == [.claudeCode] && question.mayMiss == [.codex, .antigravity])
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
        #expect(house.writer.calls.map(\.mayMiss) == [[.codex, .antigravity]])
    }

    /// As when the disk does not answer. Without anything else to send there is no question where to say it.
    @Test func `when nobody can tell of a plain Codex, only one with nothing else to send is a refusal`() async throws {
        let codexes = try Codexes(), house = codexes.house, (client, inbox) = try await house.open()
        try await codexes.plain(Self.work, inbox: inbox)
        codexes.keep(Self.otherWork)
        house.facts.unfollowed.withLock { $0 = nil }
        house.facts.codexes.withLock { $0[House.codex] = .found(id: Self.otherWork, folder: "/a", hasStarted: true) }
        house.factory.created[0].putInFront(SeenAgent(agent: .codex, run: House.codex))
        house.recognize()
        #expect(try await house.ask() == .refused(.conversationUnknown, agent: .codex))
        #expect(house.writer.count == 0)
        // The parent of these tests, which is alive too.
        let next = try #require(ProcessRecord.read(getppid())).run
        try await house.bringToFront(.claudeCode, next, inbox)
        house.recognize(next, .claudeCode)
        try await expectWarning([Self.otherWork], house, client, inbox)
    }

    @Test func `the first agent of a terminal finds nothing before it`() async throws {
        let house = House()
        _ = try await house.open()
        house.recognize()
        #expect(try await house.ask() == .nothingEarlier)
    }

    @Test func `without who writes the text nobody is asked`() async throws {
        let house = House(hasWriter: false)
        let (_, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        #expect(try await house.ask() == .refused(.unavailable))
    }

    @Test func `an agent that does not stop asking is held back`() async throws {
        var timing = ServiceCore.Timing()
        timing.handoffs.requests = 3
        let house = House(timing: timing)
        let (client, inbox) = try await house.open()
        try await house.switchAgents(inbox)
        for _ in 0..<3 { #expect(try await house.ask("p") == .refused(.cursorExpired)) }
        for cursor in ["p", nil] { #expect(try await house.ask(cursor) == .refused(.tooMany)) }
        #expect(try await client.request(.list, as: Session.self).terminals.count == 1)
    }

    @Test func `connections that say nothing are closed, and only so many fit`() async throws {
        var limits = AgentDoor.Limits()
        limits.connections = 2
        limits.firstFrame = .seconds(2)
        let house = House(limits: limits)
        let silent = [try house.connect(), try house.connect()]
        // A request before that would take the place of one of them.
        try #require(await waitUntil { house.door.placesTaken == silent.count })
        #expect(try await house.ask() == .refused(.tooMany))
        for channel in silent { #expect(try await channel.next() == nil) }
        #expect(await waitUntil { (try? await house.ask()) == .refused(.unrecognized) })
    }

    /// `nexo-mcp` and `nexo codex` each read only their own answers.
    @Test func `with no place left, each one is refused in its own words`() async throws {
        var limits = AgentDoor.Limits()
        limits.connections = 2
        limits.firstFrame = .seconds(60)
        let house = House(limits: limits)
        let silent = [try house.connect(), try house.connect()]
        defer { silent.forEach { $0.close() } }
        // A request before that would take the place of one of them.
        try #require(await waitUntil { house.door.placesTaken == silent.count })
        #expect(try await house.ask() == .refused(.tooMany))
        let asking = try house.connect()
        defer { asking.close() }
        asking.send(try AgentMessage.encode(CodexRequest.open))
        #expect(try await asking.next().flatMap(AgentMessage.readCodexAnswer) == .refused(.tooMany))
    }

    @Test func `an agent that never takes the answer does not keep its place`() async throws {
        var limits = AgentDoor.Limits()
        limits.connections = 1
        limits.farewell = .milliseconds(300)
        let house = House(limits: limits)
        let channel = try house.connect()
        channel.send(try AgentMessage.encode(.previousContext(cursor: nil)))
        #expect(try await channel.next().flatMap(AgentMessage.readAnswer) == .refused(.unrecognized))
        #expect(try await channel.next() == nil)
        #expect(await waitUntil { (try? await house.ask()) == .refused(.unrecognized) })
    }

    // MARK: Which conversation Antigravity is in

    private static let one = "aaaaaaaa-2222-3333-4444-555555555555", two = "bbbbbbbb-2222-3333-4444-555555555555"

    /// As Antigravity keeps it, with something that never goes out.
    private func write(_ said: String, as id: String, in home: URL) throws {
        let folder = home.appending(path: ".gemini/antigravity-cli/brain/\(id)/.system_generated/logs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\n\#(said)\n</USER_REQUEST>"}"#,
            #"{"step_index":1,"source":"MODEL","type":"RUN_COMMAND","status":"DONE","content":"SAIDA-DE-COMANDO"}"#,
            #"{"step_index":2,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","content":"RESPOSTA-\#(said)"}"#,
        ]
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: folder.appending(path: "transcript.jsonl"))
    }

    @Test(arguments: [Agent.codex, .claudeCode])
    func `the work of Antigravity goes to the next agent, from the conversation it said last`(next: Agent) async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try write("PRIMEIRA", as: Self.one, in: home)
        try write("SEGUNDA", as: Self.two, in: home)
        let house = House(home: home)
        let (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.one, Self.two)
        try await house.bringToFront(next, House.codex, inbox)
        house.recognize(House.codex, next)
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(question.from == [.antigravity] && question.to == next)
        #expect(try await client.answer(question, allow: true))
        guard case .page(let text, nil, false) = try await answer else {
            Issue.record("no text")
            return
        }
        #expect(text.contains("Antigravity") && text.contains("SEGUNDA") && text.contains("RESPOSTA-SEGUNDA"))
        #expect(!text.contains("PRIMEIRA") && !text.contains("SAIDA-DE-COMANDO"))
    }

    @Test func `one that comes back from being suspended says its new conversation, and goes to the end`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.one)
        try await house.bringToFront(.claudeCode, House.claude, inbox)
        try await house.runAntigravity(inbox, Self.two)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        async let answer = house.ask()
        #expect(try await client.answer(house.question(inbox), allow: true))
        #expect(try await answer == first())
        #expect(house.writer.calls[0].sources.map(\.id) == [House.conversation, Self.two])
    }

    @Test func `nobody else says the conversation of an Antigravity`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.one)
        // From outside, or from no agent.
        house.facts.caller.withLock { $0 = nil }
        #expect(try await house.tell(Self.two) == .refused(.unrecognized))
        for agent in [Agent.codex, .claudeCode] {
            house.recognize(House.codex, agent)
            #expect(try await house.tell(Self.two) == .refused(.unrecognized))
        }
        // One Antigravity that another one called.
        house.recognize(House.antigravity, .antigravity, isDirect: false)
        #expect(try await house.tell(Self.two) == .refused(.unrecognized))
        // One in another terminal only speaks for that one.
        let other = TerminalID()
        _ = try await NexoServiceTests.open(client, other)
        let shell = ProcessRun(pid: house.factory.created[1].pid, seconds: 1, microseconds: 0)
        let neighbor = ProcessRun(pid: 999_996, seconds: 1, microseconds: 0)
        house.facts.caller.withLock {
            $0 = AgentCaller(terminal: other, shell: shell, agent: .antigravity, run: neighbor, chain: [neighbor, shell])
        }
        #expect(try await house.tell(Self.two) == .noted)
        // One of a shell that is not there anymore.
        house.facts.caller.withLock {
            $0 = AgentCaller(terminal: house.terminal, shell: neighbor, agent: .antigravity, run: House.antigravity, chain: [neighbor])
        }
        #expect(try await house.tell(Self.two) == .refused(.unrecognized))

        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        async let answer = house.ask()
        #expect(try await client.answer(house.question(inbox), allow: true))
        #expect(try await answer == first())
        #expect(house.writer.calls[0].sources.map(\.id) == [Self.one])
    }

    @Test func `what is no id, or comes from another version, is not kept`() async throws {
        let house = House()
        let (_, inbox) = try await house.open()
        try await house.runAntigravity(inbox)
        for id in ["../../../../etc/passwd", "one", Self.one + "/..", "", "\\n" + Self.one.dropFirst(), "0x" + Self.one.dropFirst(2)] {
            let body = #"{"version":30,"conversation":{"id":"\#(id)","hasStarted":true}}"#
            #expect(try await house.send(Frame(kind: .control, body: Data(body.utf8))) == .refused(.invalidRequest))
        }
        let told = AgentRequest.conversation(id: try #require(UUID(uuidString: Self.one)), hasStarted: true)
        #expect(try await house.send(AgentMessage.encode(told, version: 28)) == .refused(.versionMismatch))
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        #expect(try await house.work().conversations.isEmpty)
    }

    @Test func `one that worked and never said its conversation is a refusal, until it says it`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        // It is alive too, as whoever asks has to be.
        let run = try #require(ProcessRecord.read(getppid())).run
        try await house.bringToFront(.antigravity, run, inbox)
        house.recognize(run, .antigravity)
        #expect(try await house.ask() == .nothingEarlier)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        #expect(try await house.ask() == .refused(.conversationUnknown, agent: .antigravity))
        house.recognize(run, .antigravity)
        #expect(try await house.tell(Self.one) == .noted)
        house.recognize()
        async let answer = house.ask()
        #expect(try await client.answer(house.question(inbox), allow: true))
        #expect(try await answer == first())
    }

    /// The end of a turn, with a long text to read, gets here after the start of the next conversation.
    @Test func `the conversation is the one of the hook that started last, and not of the one that came last`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox)
        #expect(try await house.tell(Self.two, hasStarted: false, start: 20) == .noted)
        #expect(try await house.tell(Self.one, start: 10) == .noted)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        async let answer = house.ask()
        #expect(try await client.answer(house.question(inbox), allow: true))
        #expect(try await answer == first())
        #expect(house.writer.calls[0].sources.map(\.id) == [Self.two])
    }

    /// However short: something may be sent in it right away, and with `agy --version` nothing changes.
    @Test(arguments: [false, true])
    func `an Antigravity that said nothing is passed over in silence only when no conversation changed`(hasChanged: Bool) async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try say("PRIMEIRA", 0, to: .antigravity, in: home)
        let before = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: before], ofItemAtPath: file(of: .antigravity, in: home).path)
        let house = House(home: home)
        let (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.one)
        try await leave(house, inbox)
        try await house.bringToFront(.antigravity, startingNow(999_995), inbox)
        if hasChanged { try write("SEGUNDA", as: Self.two, in: home) }
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        let text = try await read(house, client, inbox, mayMiss: hasChanged ? [.antigravity] : [])
        #expect(text.contains("PRIMEIRA") && !text.contains("SEGUNDA"))
        #expect(text.contains("pode haver outra conversa do Antigravity") == hasChanged)
        #expect(await inbox.refusals.isEmpty)
    }

    /// Nobody is in front anymore.
    private func leave(_ house: House, _ inbox: Inbox) async throws {
        house.factory.created[0].putInFront(nil)
        house.factory.created[0].emit("x")
        try #require(await waitUntil { await inbox.states(house.terminal).last?.agent == nil })
    }

    /// It was in the first one, and nothing after that says where it was in the end.
    @Test func `a conversation in doubt does not go as if it were sure, and the rest does`() async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try write("CERTA", as: House.conversation, in: home)
        let house = House(home: home), (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox, House.conversation)
        try await leave(house, inbox)
        let run = startingNow(999_995)
        try await house.bringToFront(.antigravity, run, inbox)
        house.recognize(run, .antigravity)
        for id in [Self.one, Self.two] {
            try write("DUVIDA", as: id, in: home)
            #expect(try await house.tell(id, by: startingNow(999_000)) == .noted)
        }
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        let text = try await read(house, client, inbox, mayMiss: [.antigravity])
        #expect(text.contains("CERTA") && !text.contains("DUVIDA"))
    }

    /// As after the person links Nexo and Antigravity: only one that opens from then on runs the hook.
    private func installHook(in home: URL) throws {
        let config = home.appending(path: ".gemini/config"), plugin = AppChannel.current.pluginName, folder = config.appending(path: "plugins/\(plugin)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"\#(plugin)":{}}"#.utf8).write(to: folder.appending(path: "hooks.json"))
        try Data(#"{"imports":[{"name":"\#(plugin)"}]}"#.utf8).write(to: config.appending(path: "import_manifest.json"))
    }

    @Test(arguments: [false, true])
    func `an Antigravity that was open before Nexo was linked does not hold the work once the person goes back to it`(hasOther: Bool) async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try installHook(in: home)
        let house = House(home: home), (client, inbox) = try await house.open()
        // The same conversation of Claude Code, each time it is opened.
        func askAgain(as run: ProcessRun) async throws {
            try await house.bringToFront(.claudeCode, run, inbox)
            house.recognize(run, .claudeCode)
        }
        func goBack(to id: String, _ pid: pid_t) async throws {
            let run = startingNow(pid)
            try await house.bringToFront(.antigravity, run, inbox)
            house.recognize(run, .antigravity)
            #expect(try await house.tell(id, by: startingNow(999_000)) == .noted)
        }
        try await house.bringToFront(.antigravity, startingNow(999_991), inbox)
        try say("PRIMEIRA", 0, to: .antigravity, in: home)
        if hasOther { try write("OUTRA", as: Self.two, in: home) }
        try await askAgain(as: House.codex)
        #expect(try await answerWithoutQuestion(house, inbox) == .refused(.conversationToResume, agent: .antigravity))
        #expect(await waitUntil { await inbox.refusals.map(\.reason) == [.toResume] })

        try await goBack(to: Self.one, 999_992)
        try say("SEGUNDA", 1, to: .antigravity, in: home)
        try await askAgain(as: #require(ProcessRecord.read(getppid())).run)
        let text = try await read(house, client, inbox, mayMiss: hasOther ? [.antigravity] : [])
        #expect(text.contains("PRIMEIRA") && text.contains("SEGUNDA") && !text.contains("OUTRA"))
        guard hasOther else { return }
        // The person knows which one it was, and goes back to it too.
        try await goBack(to: Self.two, 999_993)
        try await askAgain(as: House.codex)
        let whole = try await read(house, client, inbox, after: inbox.questions.map(\.id))
        #expect(whole.contains("PRIMEIRA") && whole.contains("SEGUNDA") && whole.contains("OUTRA"))
    }

    @Test func `the person hears of the way back again each time Antigravity is opened, and not each time the agent asks`() async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try installHook(in: home)
        let house = House(home: home), (client, inbox) = try await house.open()
        func ask(_ expected: AgentRefusal = .conversationToResume) async throws {
            try await house.bringToFront(.codex, House.codex, inbox)
            house.recognize()
            for _ in 0..<2 { #expect(try await answerWithoutQuestion(house, inbox) == .refused(expected, agent: .antigravity)) }
        }
        try await house.bringToFront(.antigravity, startingNow(999_991), inbox)
        try say("PRIMEIRA", 0, to: .antigravity, in: home)
        // Nobody could tell the conversation of this Codex once it left, and going back would not be enough.
        try await ask(.conversationUnknown)
        house.facts.codexes.withLock { $0[House.codex] = .found(id: House.conversation, folder: "/private/tmp", hasStarted: true) }
        try await ask()
        try await house.bringToFront(.antigravity, startingNow(999_992), inbox)
        try await ask()
        // What the service said before this is here by now.
        _ = try await client.request(.list, as: Session.self)
        #expect(await inbox.refusals.map(\.reason) == [.unknown, .toResume, .toResume])
    }

    // MARK: The same conversation in another terminal

    /// One that starts now, as its hooks do.
    private func startingNow(_ pid: pid_t) -> ProcessRun {
        let now = Date().timeIntervalSince1970
        return ProcessRun(pid: pid, seconds: Int64(now), microseconds: Int32((now - now.rounded(.down)) * 1_000_000))
    }

    private func file(of agent: Agent, in home: URL) -> URL {
        agent == .antigravity
            ? home.appending(path: ".gemini/antigravity-cli/brain/\(Self.one)/.system_generated/logs/transcript.jsonl")
            : home.appending(path: ".claude/projects/\(ClaudeSession.projectName("/private/tmp"))/\(Self.one).jsonl")
    }

    /// What the person says in the conversation `one`, at the end of its file.
    private func say(_ text: String, _ number: Int, to agent: Agent, in home: URL) throws {
        let line = agent == .antigravity
            ? #"{"step_index":\#(number),"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"<USER_REQUEST>\n\#(text)\n</USER_REQUEST>"}"#
            : #"{"type":"user","uuid":"u\#(number)","parentUuid":\#(number == 0 ? "null" : "\"u\(number - 1)\""),"isSidechain":false,"promptSource":"typed","origin":{"kind":"human"},"message":{"role":"user","content":"\#(text)"}}"#
        let file = file(of: agent, in: home)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if number == 0 { try Data().write(to: file) }
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line + "\n").utf8))
        try handle.close()
    }

    private func read(
        _ house: House, _ client: NexoClient, _ inbox: Inbox, after earlier: [UUID] = [], mayMiss: [Agent] = []
    ) async throws -> String {
        async let answer = house.ask()
        let question = try await house.question(inbox, after: earlier)
        #expect(question.mayMiss == mayMiss)
        #expect(try await client.answer(question, allow: true))
        guard case .page(let text, nil, !mayMiss.isEmpty) = try await answer else {
            Issue.record("no text")
            return ""
        }
        return text
    }

    /// The answer to a request that nobody should be asked about. With a question it is `nil`, and does not wait for the person.
    private func answerWithoutQuestion(_ house: House, _ inbox: Inbox) async throws -> AgentAnswer? {
        let answer = Mutex<AgentAnswer??>(nil)
        let asking = Task {
            let came = try await house.ask()
            answer.withLock { $0 = .some(came) }
        }
        defer { asking.cancel() }
        var isAsked = false
        _ = await waitUntil {
            isAsked = await !inbox.questions.isEmpty
            return isAsked || answer.withLock { $0 != nil }
        }
        return isAsked ? nil : answer.withLock { $0 ?? nil }
    }

    @Test(arguments: [Agent.antigravity, .claudeCode])
    func `a conversation that went on in another terminal goes up to where it was here`(agent: Agent) async throws {
        let home = TestFolder.new("home"), other = TerminalID()
        defer { try? FileManager.default.removeItem(at: home) }
        try say("PRIMEIRA", 0, to: agent, in: home)
        let house = House(home: home, conversation: .found(id: Self.one, folder: "/private/tmp", hasStarted: true))
        let (client, inbox) = try await house.open()
        let earlier = startingNow(999_991)
        try await house.bringToFront(agent, earlier, inbox)
        if agent == .antigravity {
            house.recognize(earlier, agent)
            #expect(try await house.tell(Self.one, by: startingNow(999_000)) == .noted)
        }
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        try #require(try await house.work().conversations.map(\.id) == [Self.one])

        _ = try await NexoServiceTests.open(client, other)
        let run = startingNow(999_992)
        try await house.bringToFront(agent, run, inbox, in: 1, other)
        if agent == .antigravity {
            house.recognize(run, agent, in: 1, other)
            #expect(try await house.tell(Self.one, hasStarted: false, by: startingNow(999_000)) == .noted)
        }
        try say("DO-VIZINHO", 1, to: agent, in: home)
        house.recognize()
        let here = try await read(house, client, inbox)
        #expect(here.contains("PRIMEIRA") && !here.contains("DO-VIZINHO"))

        // Over there, all of it was said or loaded.
        let next = try #require(ProcessRecord.read(getppid())).run
        try await house.bringToFront(.codex, next, inbox, in: 1, other)
        house.recognize(next, .codex, in: 1, other)
        let there = try await read(house, client, inbox, after: inbox.questions.map(\.id))
        #expect(there.contains("PRIMEIRA") && there.contains("DO-VIZINHO"))
    }

    @Test(arguments: [Agent.antigravity, .claudeCode])
    func `a conversation that is open in two terminals at once goes to neither`(agent: Agent) async throws {
        let home = TestFolder.new("home"), other = TerminalID()
        defer { try? FileManager.default.removeItem(at: home) }
        try say("PRIMEIRA", 0, to: agent, in: home)
        // One more that is alive.
        let sleeper = Process()
        sleeper.executableURL = URL(filePath: "/bin/sleep")
        sleeper.arguments = ["600"]
        sleeper.standardOutput = FileHandle.nullDevice
        sleeper.standardError = FileHandle.nullDevice
        try sleeper.run()
        defer { sleeper.terminate() }
        let next = try #require(ProcessRecord.read(sleeper.processIdentifier)).run, neighbor = try #require(ProcessRecord.read(getppid())).run

        let house = House(home: home, conversation: .found(id: Self.one, folder: "/private/tmp", hasStarted: true))
        let (client, inbox) = try await house.open()
        _ = try await NexoServiceTests.open(client, other)
        for (run, place, terminal) in [(House.codex, 0, house.terminal), (neighbor, 1, other)] {
            try await house.bringToFront(agent, run, inbox, in: place, terminal)
            house.recognize(run, agent, in: place, terminal)
            if agent == .antigravity { #expect(try await house.tell(Self.one, by: startingNow(999_000)) == .noted) }
            // The service knows its conversation by the time it answers.
            try await house.work()
        }
        for (place, terminal) in [(0, house.terminal), (1, other)] {
            try await house.bringToFront(.codex, next, inbox, in: place, terminal)
            house.recognize(next, .codex, in: place, terminal)
            #expect(try await answerWithoutQuestion(house, inbox) == .refused(.conversationShared, agent: agent))
            let refusal = HandoffRefusal(terminal: terminal, from: [agent], to: .codex, reason: .shared)
            #expect(await waitUntil { await inbox.refusals.last == refusal })
        }
    }

    /// Something was said in it, by its own hook. Not even the work of before goes without a word about this one.
    @Test(arguments: ["emptied before it left", "emptied after it left", "without what was said"])
    func `a conversation that lost what was said is a refusal`(how: String) async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try write("ANTES", as: Self.two, in: home)
        try say("PRIMEIRA", 0, to: .antigravity, in: home)
        let house = House(home: home), path = file(of: .antigravity, in: home).path
        let (_, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.two)
        house.factory.created[0].putInFront(nil)
        house.factory.created[0].emit("x")
        try #require(await waitUntil { await inbox.states(house.terminal).last?.agent == nil })
        try await house.runAntigravity(inbox, Self.one, as: ProcessRun(pid: 999_995, seconds: 1, microseconds: 0))
        switch how {
        case "emptied before it left": try #require(truncate(path, 0) == 0)
        case "without what was said":
            try Data(#"{"step_index":0,"source":"MODEL","type":"RUN_COMMAND","status":"DONE","content":"x"}"#.utf8).write(to: URL(filePath: path))
        default: break
        }
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        if how == "emptied after it left" {
            try await house.work()
            try #require(truncate(path, 0) == 0)
        }
        #expect(try await answerWithoutQuestion(house, inbox) == .refused(.conversationUnreadable, agent: .antigravity))
    }

    /// The person goes on with Antigravity in another program, hours later, in a conversation that was already there.
    @Test func `an Antigravity that had nothing when it left is not a doubt later`() async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try say("DE-FORA", 0, to: .antigravity, in: home)
        let outside = file(of: .antigravity, in: home).path
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: outside)
        let house = House(home: home), (_, inbox) = try await house.open()
        try await house.bringToFront(.antigravity, startingNow(999_995), inbox)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        #expect(try await house.work().silent.isEmpty)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: outside)
        #expect(try await house.ask() == .nothingEarlier)
        #expect(await inbox.refusals.isEmpty)
    }

    /// The last change to a file says nothing of the ones before it.
    @Test func `what another terminal writes later hides nothing of what may have been said here`() async throws {
        let home = TestFolder.new("home"), other = TerminalID()
        defer { try? FileManager.default.removeItem(at: home) }
        let house = House(home: home), (client, inbox) = try await house.open()
        _ = try await NexoServiceTests.open(client, other)
        // It works in one conversation, and then in another.
        try await house.bringToFront(.antigravity, startingNow(999_995), inbox)
        try say("DAQUI", 0, to: .antigravity, in: home)
        try write("SEGUNDA", as: Self.two, in: home)
        let neighbor = startingNow(999_996)
        try await house.bringToFront(.antigravity, neighbor, inbox, in: 1, other)
        house.recognize(neighbor, .antigravity, in: 1, other)
        #expect(try await house.tell(Self.one, by: startingNow(999_000)) == .noted)
        try say("DO-VIZINHO", 1, to: .antigravity, in: home)
        // The person only goes back to the second one.
        let run = startingNow(999_994)
        try await house.bringToFront(.antigravity, run, inbox)
        house.recognize(run, .antigravity)
        #expect(try await house.tell(Self.two, by: startingNow(999_000)) == .noted)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        let text = try await read(house, client, inbox, mayMiss: [.antigravity])
        #expect(text.contains("SEGUNDA") && !text.contains("DAQUI"))
    }

    /// The person leaves the first one with a turn still going on.
    @Test(arguments: [false, true])
    func `a turn of the conversation before that ends late does not leave the new one out`(hasEnded: Bool) async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        try write("PRIMEIRA", as: Self.one, in: home)
        let house = House(home: home)
        let (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.one)
        #expect(try await house.tell(Self.two, hasStarted: false) == .noted)
        try write("SEGUNDA", as: Self.two, in: home)
        #expect(try await house.tell(Self.one) == .noted)
        if hasEnded { #expect(try await house.tell(Self.two) == .noted) }
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        guard hasEnded else {
            #expect(try await answerWithoutQuestion(house, inbox) == .refused(.conversationUnknown, agent: .antigravity))
            return
        }
        let text = try await read(house, client, inbox)
        #expect(text.contains("SEGUNDA") && !text.contains("PRIMEIRA"))
    }

    /// `SessionStart` comes before the first answer, and the file may still have nothing.
    @Test(arguments: [nil, ""] as [String?])
    func `a conversation where nothing was said asks nobody`(content: String?) async throws {
        let home = TestFolder.new("home")
        defer { try? FileManager.default.removeItem(at: home) }
        let folder = home.appending(path: ".gemini/antigravity-cli/brain/\(Self.one)/.system_generated/logs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let content { try Data(content.utf8).write(to: folder.appending(path: "transcript.jsonl")) }
        let house = House(home: home)
        let (_, inbox) = try await house.open()
        try await house.runAntigravity(inbox)
        #expect(try await house.tell(Self.one, hasStarted: false) == .noted)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        #expect(try await house.ask() == .nothingEarlier)
        #expect(await inbox.questions.isEmpty)
        #expect(await inbox.refusals.isEmpty)
    }

    @Test func `the question only names the agents that said something`() async throws {
        let house = House()
        let (client, inbox) = try await house.open()
        try await house.bringToFront(.claudeCode, House.claude, inbox)
        try await house.runAntigravity(inbox, Self.one)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        var package = Writer.pages(1)
        package.emptySources = [0]
        house.writer.answer(.success(package))
        async let answer = house.ask()
        let question = try await house.question(inbox)
        #expect(question.from == [.antigravity])
        #expect(try await client.answer(question, allow: true))
        #expect(try await answer == first())
        #expect(house.writer.calls[0].sources.count == 2)
    }

    @Test func `an Antigravity that does not stop saying its conversation is held back, and then it is a doubt`() async throws {
        var timing = ServiceCore.Timing()
        timing.handoffs.notices = 2
        timing.handoffs.requests = 1
        let house = House(timing: timing)
        let (_, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.one, Self.one)
        #expect(try await house.tell(Self.two) == .refused(.tooMany))
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        // Its own request still has a place, and the conversation of before may not be the last one.
        #expect(try await house.ask() == .refused(.conversationUnknown, agent: .antigravity))
    }

    /// At the end of each turn there is one more.
    @Test func `saying the conversation takes no place among the requests, and asks nobody`() async throws {
        var timing = ServiceCore.Timing()
        timing.handoffs.requests = 1
        let house = House(timing: timing)
        let (client, inbox) = try await house.open()
        try await house.runAntigravity(inbox, Self.one, Self.one, Self.one, Self.two)
        _ = try await client.request(.list, as: Session.self)
        #expect(await inbox.questions.isEmpty)
        #expect(await inbox.refusals.isEmpty)
        try await house.bringToFront(.codex, House.codex, inbox)
        house.recognize()
        #expect(try await house.ask("p") == .refused(.cursorExpired))
    }
}
