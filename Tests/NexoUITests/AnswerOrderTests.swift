import Foundation
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

/// What an answer says and what the events around it say, about the same terminal.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct AnswerOrderTests {
    private let service = ScriptedService()

    /// True in the task that asks, and in the ones it starts. What the window does with an answer in there comes after `request`
    /// returned, and by then newer events may have passed. The task that reads the connection began before.
    private enum Asking {
        @TaskLocal static var isCurrent: Bool = false
    }

    private func asking<R>(_ work: () -> R) -> R { Asking.$isCurrent.withValue(true) { work() } }

    /// Whether each change of the terminals came from who asked, from now on.
    private func watchChanges(of connection: ServiceConnection) -> Record<Bool> {
        let changes = Record<Bool>(), tell = connection.onTerminalsChange
        connection.onTerminalsChange = {
            changes.add(Asking.isCurrent)
            tell?()
        }
        return changes
    }

    /// The gate stays closed for as long as the test wants, with the next event already sent.
    @Test func `nothing behind an answer is received before who asked is done with it`() async throws {
        let (windowSide, far) = try TestService.pair()
        let log = Record<String>(), (gate, open) = AsyncStream.makeStream(of: Void.self)
        let client = NexoClient(channel: windowSide) { notice in
            if case .event(.storage(let saved)) = notice { log.add(saved ? "ahead" : "behind") }
        }
        let request = Task {
            try await client.request(.clock, as: Int.self) { answer in
                log.add("answer \(answer)")
                for await _ in gate { break }
                log.add("done")
            }
        }
        let frame = try #require(try await far.next())
        let call = try Message.readCall(frame.body)
        far.send(try Message.encode(.storage(saved: true)))
        far.send(try Message.encode(Result<Int, NexoError>.success(7), n: call.n))
        far.send(try Message.encode(.storage(saved: false)))
        #expect(await waitUntil { log.all == ["ahead", "answer 7"] })
        #expect(await !waitUntil(.milliseconds(200)) { log.all.count > 2 })
        open.yield()
        #expect(try await request.value == 7)
        #expect(await waitUntil { log.all == ["ahead", "answer 7", "done", "behind"] })
        client.close()
    }

    enum Place: CaseIterable { case ahead, behind }

    /// Whoever comes last is right.
    @Test(arguments: Place.allCases, [true, false])
    func `the list and an event count in the order the service sent them`(event place: Place, hasEnded: Bool) async throws {
        let idle = TerminalState(
            id: TerminalID(), project: Scene.project, pid: 1, folder: Scene.home, branch: nil, shell: "zsh", agent: nil,
            program: nil, grid: Grid(columns: 62, rows: 13)
        )
        var changed = idle
        changed.program = "npm"
        let busy = changed, event = hasEnded ? Event.ended(idle.id) : .changed(busy)
        service.script.withLock { $0.terminals = [idle] }
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        let connection = scene.controller.connection
        try #require(connection.terminals == [idle])

        service.script.withLock {
            switch place {
            case .ahead: $0.aheadOfList = [event]
            case .behind: $0.behindList = [event]
            }
        }
        let changes = watchChanges(of: connection)
        await asking { Task { await connection.refreshTerminals { true } } }.value
        // Its answer comes after the event.
        let client = try #require(connection.client)
        _ = try await client.request(.clock, as: Int.self)
        let last = hasEnded ? [] : [busy]
        #expect(connection.terminals == (place == .ahead ? [idle] : last))
        // One for the list and one for the event, both by who reads the connection.
        #expect(changes.all == [false, false])
    }

    /// With the list, the service lets go what waited for a window.
    @Test func `what the person cuts while the list is on its way goes before it`() async throws {
        service.script.withLock { $0.holdsList = true }
        let scene = Scene(connect: service.connect)
        defer { scene.controller.shutDown() }
        let start = Task { await scene.controller.start() }
        // Also when something here fails first.
        defer { service.script.withLock { $0.holdsList = false } }
        try #require(await waitUntil { service.script.withLock { $0.isListing } })
        let connection = scene.controller.connection, first = UUID(), second = UUID()
        #expect(connection.client == nil)
        #expect(await connection.cut(.wire(first), within: .seconds(60)) == .done)
        connection.owe(.wire(second))
        #expect(await waitUntil { service.script.withLock { $0.cutWires } == [first, second] })
        #expect(connection.client == nil)
        service.script.withLock { $0.holdsList = false }
        await start.value
        #expect(connection.client != nil)
    }

    @Test(arguments: [Session.Previous.ok, .unreadable, .newerVersion], [true, false])
    func `a retry counts only the terminals still alive when the reply arrives`(
        previous: Session.Previous, exits: Bool
    ) async throws {
        let terminal = TerminalState(
            id: TerminalID(), project: Scene.project, pid: 1, folder: Scene.home, branch: nil, shell: "zsh", agent: nil,
            program: nil, grid: Grid(columns: 62, rows: 13)
        )
        service.script.withLock {
            $0.previous = previous
            $0.terminals = [terminal]
        }
        let scene = Scene(connect: service.connect)
        defer { scene.controller.shutDown() }
        await scene.controller.start()
        let connection = scene.controller.connection
        try #require(connection.terminals == [terminal])
        connection.openings.retry(Scene.project, including: [terminal.id])
        if exits {
            service.script.withLock {
                $0.aheadOfList = [.ended(terminal.id)]
                $0.terminals = []
            }
        }
        // With no terminal left, only a readable session proves that the empty list is complete.
        let succeeds = !exits || previous == .ok
        #expect(await connection.restoreKept() == succeeds)
        #expect((connection.client != nil) == succeeds)
        #expect(connection.terminals == (exits ? [] : [terminal]))
    }

    @Test func `a retry with an unreadable previous session succeeds when one kept shell exits and another remains`() async throws {
        let first = TerminalState(
            id: TerminalID(), project: Scene.project, pid: 1, folder: Scene.home, branch: nil, shell: "zsh", agent: nil,
            program: nil, grid: Grid(columns: 62, rows: 13)
        )
        let second = TerminalState(
            id: TerminalID(), project: Scene.project, pid: 2, folder: Scene.home, branch: nil, shell: "zsh", agent: nil,
            program: nil, grid: Grid(columns: 62, rows: 13)
        )
        service.script.withLock {
            $0.previous = .unreadable
            $0.terminals = [first, second]
        }
        let scene = Scene(connect: service.connect)
        defer { scene.controller.shutDown() }
        await scene.controller.start()
        let connection = scene.controller.connection
        try #require(connection.terminals == [first, second])
        connection.openings.retry(Scene.project, including: [first.id, second.id])
        service.script.withLock {
            $0.aheadOfList = [.ended(first.id)]
            $0.terminals = [second]
        }
        #expect(await connection.restoreKept())
        #expect(connection.client != nil)
        #expect(connection.terminals == [second])
    }

    /// The service tells the open ones again with each list.
    @Test func `the questions of the agents stay until someone answers, and one answer goes out for each`() async throws {
        let questions = (0..<3).map { _ in
            HandoffQuestion(id: UUID(), terminal: TerminalID(), from: [.claudeCode], to: .codex, leftOutBeginning: false)
        }
        service.script.withLock { $0.behindList = questions.map { .handoffAsked($0) } }
        let scene = Scene(connect: service.connect)
        await scene.controller.start()
        let connection = scene.controller.connection, changes = Record<Int>()
        #expect(await waitUntil { connection.handoffs == questions })
        connection.onHandoffsChange = { [weak connection] in changes.add(connection?.handoffs.count ?? -1) }

        // This one was over somewhere else.
        service.script.withLock { $0.behindList.append(.handoffSettled(questions[1].id)) }
        await connection.refreshTerminals { true }
        #expect(await waitUntil { connection.handoffs == [questions[0], questions[2]] })
        #expect(changes.all == [2])

        service.script.withLock { $0.behindList = [] }
        connection.answer(questions[0], allow: true)
        connection.answer(questions[0], allow: false)
        connection.answer(questions[1], allow: true)
        #expect(connection.handoffs == [questions[2]])
        let client = try #require(connection.client)
        _ = try await client.request(.clock, as: Int.self)
        #expect(service.script.withLock { $0.handoffAnswers } == [questions[0].id: true])

        scene.controller.shutDown()
        #expect(connection.handoffs.isEmpty)
        #expect(changes.all == [2, 1, 0])
    }

    /// Out of view nothing else asks the service about it, and it would count as open for as long as the window lives.
    @Test(arguments: [true, false])
    func `a terminal that exits right behind its opening leaves nothing`(isInView: Bool) async throws {
        let other = Workspace(id: UUID(), folder: "/private/tmp/other")
        let scene = Scene(
            projects: [Workspace(id: Scene.project, folder: Scene.home), other], connect: service.connect
        )
        await scene.controller.start()
        service.script.withLock {
            $0.holdsOpening = true
            $0.exitsAtOnce = true
        }
        asking { scene.drawArea() }
        try #require(await waitUntil { service.script.withLock { $0.isOpening } })
        if !isInView {
            await scene.controller.enter(other.id)
            try #require(scene.controller.document.id == other.id)
        }
        let connection = scene.controller.connection, changes = watchChanges(of: connection)
        service.script.withLock { $0.holdsOpening = false }
        try #require(await waitUntil { !service.script.withLock { $0.isOpening } })

        let client = try #require(connection.client)
        _ = try await client.request(.clock, as: Int.self)
        #expect(connection.terminals.isEmpty && scene.canvas.frameViews.isEmpty)
        // It opened and it ended, both by who reads the connection.
        #expect(changes.all == [false, false])
        scene.controller.shutDown()
        switch scene.layoutFile.read() {
        case .missing: break
        case .current(let document): #expect(document.nodes.isEmpty)
        default: Issue.record("the layout is damaged")
        }
    }
}
