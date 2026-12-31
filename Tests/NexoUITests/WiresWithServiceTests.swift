import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Synchronization
import Testing

private let places = [
    CGRect(x: 52, y: 102, width: 482, height: 405), CGRect(x: 637, y: 147, width: 428, height: 299),
    CGRect(x: 760, y: 540, width: 305, height: 200),
]

/// Between the window and the service.
private final class Door: Sendable {
    let isShut = Mutex(false)
    /// Instead of the one that was there.
    let next = Mutex<TestService?>(nil)

    func connect(to service: TestService) async throws -> Channel {
        while isShut.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
        return try (next.withLock { $0 } ?? service).connect()
    }
}

/// A process that does nothing, in the place of a Claude Code. The service follows the process, and never talks to it.
private final class FakeAgent: @unchecked Sendable {
    private let process = Process()
    let run: ProcessRun

    init() throws {
        process.executableURL = URL(filePath: "/bin/sleep")
        process.arguments = ["600"]
        try process.run()
        run = try #require(ProcessRecord.read(process.processIdentifier)?.run)
    }

    func end() { if process.isRunning { process.terminate() } }
    deinit { end() }
}

/// The window and the real service, with a Claude Code in each terminal. What the agents ask comes from the test.
@MainActor
private struct House {
    let scene: Scene
    let agents: [FakeAgent]
    let callers: [AgentCaller]
    private let door: Door

    /// `row` is how many messages go by without the person.
    init(row: Int = 10, terminals: Int = 2) async throws {
        var timing = ServiceCore.Timing()
        timing.wirePause = .milliseconds(20)
        timing.wires.row = row
        // Every Claude Code here says that it is free, also while it has a question. Nobody interrupted it.
        timing.interruption = .seconds(600)
        // The test asks who is connected to whom until it changes.
        timing.wires.requests = .max
        let service = TestService(timing: timing, claude: ClaudeSession.Moment(id: "a", isIdle: true))
        let door = Door(), places = Array(places.prefix(terminals))
        self.door = door
        let (scene, frames) = try await openScene(places, Camera(), service: service) { try await door.connect(to: service) }
        self.scene = scene
        agents = try places.map { _ in try FakeAgent() }
        callers = zip(zip(frames, service.shells), agents).map { place, agent in
            let shell = ProcessRun(pid: place.1.pid, seconds: 1, microseconds: 0)
            return AgentCaller(
                terminal: place.0.id, shell: shell, agent: .claudeCode, run: agent.run, chain: [agent.run, shell]
            )
        }
        for (shell, agent) in zip(service.shells, agents) { shell.putInFront(SeenAgent(agent: .claudeCode, run: agent.run)) }
        try #require(await waitUntil { frames.allSatisfy { $0.state.wireRole == .asksAndAnswers } })
        Self.useWires(in: scene)
    }

    static func useWires(in scene: Scene) {
        scene.controller.environment.wires = { ConnectedWires($0, limit: .seconds(60)) }
        scene.controller.environment.groups = { ConnectedGroups($0, limit: .seconds(60)) }
        scene.controller.wires.start()
        scene.controller.groups.start()
    }

    /// The groups of this agent, with whom it may ask in each.
    static func groups(of caller: AgentCaller, _ service: TestService) async -> [ConnectedGroup] {
        (try? await service.core.connectedAgents(to: caller).groups) ?? []
    }

    /// Whom the service lets this agent talk to.
    static func connections(of caller: AgentCaller, _ service: TestService) async -> [ConnectedAgent] {
        (try? await service.core.connectedAgents(to: caller).agents) ?? []
    }

    var service: TestService { scene.service }
    var core: ServiceCore { service.core }

    /// The person leaves the terminals running.
    func closeWindow() async throws {
        scene.controller.shutDown()
        try #require(await waitUntil { await core.windowCount == 0 })
    }

    /// The connection falls, and the service goes on with no window.
    func goAway() async throws {
        door.isShut.withLock { $0 = true }
        service.crash()
        try #require(await waitUntil { scene.controller.connection.client == nil })
        try #require(await waitUntil { await core.windowCount == 0 })
    }

    /// The window finds the service again, or another one that knows nothing. All that it had to say is here after this.
    func comeBack(to next: TestService? = nil) async throws {
        door.next.withLock { $0 = next }
        door.isShut.withLock { $0 = false }
        try #require(await waitUntil { scene.controller.connection.client != nil })
        for _ in 0..<2 { _ = try await scene.controller.connection.client?.request(.clock, as: Int.self) }
    }

    func ask(_ text: String) -> Task<AskedQuestion, any Error> {
        Task { [core, callers] in try await core.ask(callers[0], to: nil, text) }
    }

    func askAll(_ group: UUID, _ text: String, by asker: Int = 0) -> Task<[AskedQuestion]?, any Error> {
        Task { [core, callers] in try await core.askAll(callers[asker], AgentTag(of: group), text) }
    }

    /// As the hook at the end of a turn. Returns the question that it gets.
    func receive(as receiver: Int = 1) async throws -> UUID {
        let message = try #require(try await core.listen(callers[receiver], UUID()))
        await core.handedOver(message.id, .taken)
        return message.id
    }

    /// The hook is there, and waits for a question.
    func listen(as receiver: Int = 1) async throws -> Task<UUID?, any Error> {
        let count = await core.listenerCount
        let listening = Task { [core, callers] in try await core.listen(callers[receiver], UUID())?.id }
        try #require(await waitUntil { await core.listenerCount == count + 1 })
        return listening
    }

    /// The answers that the one who asked got, once there is nothing else to wait for.
    static func heard(_ asking: Task<[AskedQuestion]?, any Error>) async -> [String] {
        ((try? await asking.value) ?? []).compactMap { if case .answered(let text, _, _) = $0.state { text } else { nil } }
    }
}

@MainActor
private extension Scene {
    var looks: [WireDisplay.Look] { canvas.wireViews.map(\.display.look) }
    var conversation: WireConversation? {
        if case .conversation(let conversation) = canvas.wirePanel?.model.page { conversation } else { nil }
    }
    var form: WireForm? { if case .form(let form) = canvas.wirePanel?.model.page { form } else { nil } }
    var notes: [String?]? { conversation?.messages.map(\.note) }
    var savedWires: [CanvasWire] { if case .current(let document) = layoutFile.read() { document.wires } else { [] } }

    func act(_ action: WireAction) throws { try #require(canvas.wirePanel).model.onAction(action) }

    func connectBoth() async throws {
        let port = shown(534, 244), end = shown(850, 300)
        press(port)
        mouse(.leftMouseDragged, port.x + 40, port.y)
        mouse(.leftMouseDragged, end.x, end.y)
        release(end)
        try act(.connect)
        try #require(await waitUntil { looks == [.active] && canvas.wirePanel == nil })
    }

    func openWire() throws { controller.wires.open(try #require(canvas.wireViews.first).display.wire.id) }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WiresWithServiceTests {
    @Test func `what the person allows lets a question go, and the window shows what comes of it`() async throws {
        let house = try await House(), scene = house.scene
        #expect(await House.connections(of: house.callers[0], house.service).isEmpty)
        try await scene.connectBoth()
        let connected = await House.connections(of: house.callers[0], house.service)
        #expect(connected.map(\.mayAsk) == [true] && connected.map(\.mayBeAsked) == [false])
        #expect(connected.map(\.id) == scene.savedWires.map { AgentTag(of: $0.id) })

        try scene.openWire()
        #expect(scene.conversation?.messages.isEmpty == true)
        let asking = house.ask("Qual filtro?")
        // The other one has not ended any turn yet.
        try #require(await waitUntil {
            scene.notes == [
                "Esperando. Envie algo no terminal do outro Claude Code. Com o auxiliar do Nexo, ele recebe a pergunta ao terminar de responder.",
            ]
        })
        #expect(scene.conversation?.messages.first?.canCancel == true)
        let question = try await house.receive()
        try #require(await waitUntil { scene.notes?.first??.hasSuffix("Esperando a resposta.") == true })
        try await house.core.answer(house.callers[1], question, "O de status.")
        try #require(await waitUntil { scene.conversation?.messages.count == 2 })
        #expect(scene.conversation?.messages.map(\.sender) == ["Claude Code", "O outro Claude Code"])
        #expect(scene.conversation?.messages.map(\.text) == ["Qual filtro?", "O de status."] && scene.notes == [nil, nil])
        guard case .answered("O de status.", _, false) = try await asking.value.state else {
            Issue.record("the one that asked did not get the answer")
            return
        }
    }

    @Test func `a cancelled question does not go, and a wire that is cut lets nothing else through`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        try scene.openWire()
        let first = house.ask("Qual filtro?")
        try #require(await waitUntil { scene.conversation?.messages.first?.canCancel == true })
        try scene.act(.cancel(try #require(scene.conversation?.messages.first).id.question))
        #expect(try await first.value.state == .notDelivered(.canceled))
        #expect(await waitUntil { scene.notes == ["Não entregue. Você cancelou."] })

        let second = house.ask("E agora?")
        try #require(await waitUntil { scene.conversation?.messages.count == 2 })
        try scene.act(.disconnect)
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.secondary.text
            == "A pergunta que está esperando é cancelada, e a conversa entre os dois Claude Code é apagada.")
        scene.click(dialog.buttons[1])
        #expect(await waitUntil { scene.looks.isEmpty && scene.savedWires.isEmpty })
        await #expect(throws: AgentFailure.self) { try await second.value }
        #expect(await House.connections(of: house.callers[0], house.service).isEmpty)
        #expect(scene.canvas.frameViews.count == 2 && scene.controller.connection.wires == WireLedger())
    }

    @Test func `after opening again the wire goes on, with what was said in it`() async throws {
        let house = try await House()
        try await house.scene.connectBoth()
        let wire = try #require(house.scene.savedWires.first)
        let asking = house.ask("Qual filtro?")
        let question = try await house.receive()
        try await house.closeWindow()
        try await house.core.answer(house.callers[1], question, "O de status.")
        let scene = await house.scene.reopen()
        House.useWires(in: scene)
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 && scene.looks == [.active] })
        guard case .answered("O de status.", _, false) = try await asking.value.state else {
            Issue.record("the one that asked did not get the answer")
            return
        }
        try scene.openWire()
        #expect(await waitUntil { scene.conversation?.messages.map(\.text) == ["Qual filtro?", "O de status."] })
        #expect(await House.connections(of: house.callers[0], house.service).map(\.id) == [AgentTag(of: wire.id)])
        #expect(scene.savedWires.map(\.id) == [wire.id])
    }

    @Test func `with another agent in a terminal while it was closed, the wire waits for the person to confirm`() async throws {
        let house = try await House()
        try await house.scene.connectBoth()
        let wire = try #require(house.scene.savedWires.first)
        try await house.closeWindow()
        let next = try FakeAgent()
        house.service.shells[1].putInFront(SeenAgent(agent: .claudeCode, run: next.run))
        let scene = await house.scene.reopen()
        House.useWires(in: scene)
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 && scene.controller.connection.terminals.count == 2 })
        // What comes with the list is here by now.
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.looks == [.idle] && scene.savedWires.map(\.id) == [wire.id])
        #expect(await House.connections(of: house.callers[0], house.service).isEmpty)
        try scene.openWire()
        #expect(scene.form?.reason == "A conexão foi interrompida. Confirme de novo.")
        try #require(await waitUntil { scene.form?.canConnect == true })
        try scene.act(.connect)
        #expect(await waitUntil { scene.looks == [.active] })
        #expect(await House.connections(of: house.callers[0], house.service).map(\.id) == [AgentTag(of: wire.id)])
        #expect(scene.savedWires.map(\.id) == [wire.id])
    }

    /// Nothing may go by where the person does not see it.
    @Test func `a wire that the service has and the project lost comes back to the canvas`() async throws {
        let house = try await House()
        try await house.scene.connectBoth()
        let wire = try #require(house.scene.savedWires.first)
        try await house.closeWindow()
        guard case .current(var document) = house.scene.layoutFile.read() else {
            Issue.record("no layout")
            return
        }
        document.wires = []
        let scene = try await house.scene.reopen(with: document)
        House.useWires(in: scene)
        #expect(await waitUntil { scene.looks == [.active] })
        #expect(await waitUntil { scene.savedWires.map(\.id) == [wire.id] })
        #expect(scene.savedWires.map(\.source) == [wire.source] && scene.savedWires.map(\.target) == [wire.target])
    }

    @Test func `when the connection falls and comes back the wire goes on`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        let before = scene.controller.connection.client
        house.service.crash()
        // The window finds the service again by itself.
        try #require(await waitUntil {
            let client = scene.controller.connection.client
            return client != nil && client !== before && scene.canvas.frameViews.count == 2
        })
        #expect(await waitUntil { scene.looks == [.active] })
        #expect(await House.connections(of: house.callers[0], house.service).count == 1)
        #expect(scene.savedWires.count == 1)
    }

    @Test func `a wire that the person cuts while the connection is down does not come back`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        try await house.goAway()
        try scene.openWire()
        try scene.act(.disconnect)
        try #require(await waitUntil { scene.savedWires.isEmpty && scene.looks.isEmpty })
        // The service has not heard of it.
        #expect(await House.connections(of: house.callers[0], house.service).count == 1)
        try await house.comeBack()
        #expect(await waitUntil { await House.connections(of: house.callers[0], house.service).isEmpty })
        #expect(scene.looks.isEmpty && scene.savedWires.isEmpty && scene.controller.connection.wires == WireLedger())
        // It is over, and takes away nothing of what comes next.
        try await scene.connectBoth()
        #expect(await House.connections(of: house.callers[0], house.service).count == 1)
    }

    @Test func `an answer that waited for the window does not go by a wire that was cut meanwhile`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        let asking = house.ask("Alguém mexeu?"), question = try await house.receive()
        try await house.goAway()
        try await house.core.answer(house.callers[1], question, "Ninguém.")
        try scene.openWire()
        try scene.act(.disconnect)
        try #require(await waitUntil { scene.savedWires.isEmpty })
        try await house.comeBack()
        await #expect(throws: AgentFailure.self) { try await asking.value }
        #expect(await House.connections(of: house.callers[0], house.service).isEmpty)
    }

    @Test func `a question that waited for the window does not go by a wire that was cut meanwhile`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        let asking = house.ask("Alguém mexeu?")
        try #require(await waitUntil { scene.controller.connection.wires.states.values.first?.questions.count == 1 })
        try await house.goAway()
        let listening = try await house.listen()
        try scene.openWire()
        try scene.act(.disconnect)
        try #require(await waitUntil { scene.savedWires.isEmpty })
        try await house.comeBack()
        await #expect(throws: AgentFailure.self) { try await asking.value }
        // It was there all the time, and got nothing.
        #expect(await house.core.listenerCount == 1)
        listening.cancel()
        #expect(try await listening.value == nil)
    }

    @Test func `the same two connected again before the service is back have only the new wire`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        let connection = scene.controller.connection, old = try #require(connection.wires.states.values.first).wire
        let next = Wire(id: UUID(), first: old.first, second: old.second, firstAsks: true, secondAsks: true)
        // The canvas has no ports for this while there is no service.
        let wires = ConnectedWires(connection, limit: .seconds(60))
        wires.onChange = { scene.controller.wires.refresh() }
        try await house.goAway()
        #expect(await wires.disconnect(old.id))
        async let answer = wires.allow(next)
        try await house.comeBack()
        #expect(await answer == .allowed)
        #expect(await House.connections(of: house.callers[0], house.service).map(\.id) == [AgentTag(of: next.id)])
        #expect(await waitUntil { scene.looks == [.active] && scene.savedWires.map(\.id) == [next.id] })
    }

    @Test func `a service that never had what was cut changes nothing`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        try await house.goAway()
        try scene.openWire()
        try scene.act(.disconnect)
        try #require(await waitUntil { scene.savedWires.isEmpty })
        try await house.comeBack(to: TestService())
        #expect(scene.looks.isEmpty && scene.savedWires.isEmpty && scene.controller.connection.wires == WireLedger())
        #expect(scene.controller.connection.client != nil)
    }

    @Test func `when an agent leaves, what was said stays, and who comes next gets no permission`() async throws {
        let house = try await House(), scene = house.scene
        try await scene.connectBoth()
        try scene.openWire()
        let asking = house.ask("Qual filtro?")
        try #require(await waitUntil { scene.conversation?.messages.count == 1 })
        house.agents[1].end()
        try #require(await waitUntil { !house.agents[1].run.isAlive })
        house.service.shells[1].putInFront(nil)
        #expect(await waitUntil { scene.notes == ["Não entregue. O outro Claude Code foi fechado antes da entrega."] })
        #expect(scene.looks == [.idle] && scene.conversation?.access == .over(canConnect: false))
        await #expect(throws: AgentFailure.self) { try await asking.value }

        let next = try FakeAgent()
        house.service.shells[1].putInFront(SeenAgent(agent: .claudeCode, run: next.run))
        #expect(await waitUntil { scene.conversation?.access == .over(canConnect: true) })
        #expect(scene.notes == ["Não entregue. O outro Claude Code foi fechado antes da entrega."])
        #expect(await House.connections(of: house.callers[0], house.service).isEmpty)
        // The service has nothing of it anymore, and the window forgets it too.
        try scene.act(.disconnect)
        scene.click(try #require(scene.canvas.dialog).buttons[1])
        #expect(await waitUntil { scene.savedWires.isEmpty && scene.controller.connection.wires == WireLedger() })
    }

    @Test func `after too many messages the wire waits for the person`() async throws {
        let house = try await House(row: 2), scene = house.scene
        try await scene.connectBoth()
        let asking = house.ask("Qual filtro?")
        let question = try await house.receive()
        try await house.core.answer(house.callers[1], question, "O de status.")
        _ = try await asking.value
        try #require(await waitUntil { scene.looks == [.paused] })
        try #require(await waitUntil { scene.notice?.hasSuffix("O cabo entre os dois Claude Code está em pausa.") == true })
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(await waitUntil { scene.looks == [.active] })
    }
}

@MainActor
private extension Scene {
    var groupLooks: [GroupDisplay.Look] { canvas.groupNodes.map(\.group.look) }
    var members: GroupMembers? { if case .members(let members) = canvas.groupPanel?.model.page { members } else { nil } }
    var talk: GroupConversation? { if case .conversation(let talk) = canvas.groupPanel?.model.page { talk } else { nil } }
    var savedGroups: [CanvasGroup] { if case .current(let document) = layoutFile.read() { document.groups } else { [] } }

    func actInGroup(_ action: GroupAction) throws { try #require(canvas.groupPanel).model.onAction(action) }

    /// All that are on the canvas.
    func groupBoth() async throws -> UUID {
        controller.groups.propose(canvas.frameViews.map(\.elementID))
        try actInGroup(.create)
        try #require(await waitUntil { groupLooks == [.active] && canvas.groupPanel == nil })
        return try #require(canvas.groupNodes.first).group.id
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct GroupsWithServiceTests {
    @Test func `a question to the group goes to the other one, and nothing is left of a group that the person ends`() async throws {
        let house = try await House(), scene = house.scene, group = try await scene.groupBoth()
        let known = await House.groups(of: house.callers[0], house.service)
        #expect(known.map(\.id) == [AgentTag(of: group)] && known.first?.name == "Grupo 1" && known.first?.agents.count == 1)
        scene.controller.groups.open(group)
        try scene.actInGroup(.showConversation)
        let asking = house.askAll(group, "Alguém mexeu?")
        try #require(await waitUntil { scene.talk?.messages.first?.notes.first?.canCancel == true })
        let question = try await house.receive()
        try #require(await waitUntil { scene.talk?.messages.first?.notes.first?.text.hasSuffix("Esperando a resposta.") == true })
        try await house.core.answer(house.callers[1], question, "Não.")
        #expect(await waitUntil { scene.talk?.messages.map(\.text) == ["Alguém mexeu?", "Não."] })
        #expect(try await asking.value?.count == 1)

        try scene.actInGroup(.showTerminals)
        try scene.actInGroup(.dissolve)
        scene.click(try #require(scene.canvas.dialog).buttons[1])
        #expect(await waitUntil { scene.canvas.groupNodes.isEmpty && scene.savedGroups.isEmpty })
        #expect(await House.groups(of: house.callers[0], house.service).isEmpty)
        #expect(scene.controller.connection.groups == GroupLedger() && scene.controller.groups.keptConversations.isEmpty)
        #expect(scene.canvas.frameViews.count == 2)
    }

    @Test func `a cancelled question does not go`() async throws {
        let house = try await House(), scene = house.scene, group = try await scene.groupBoth()
        scene.controller.groups.open(group)
        try scene.actInGroup(.showConversation)
        let asking = house.askAll(group, "Alguém mexeu?")
        try #require(await waitUntil { scene.talk?.messages.first?.notes.first?.canCancel == true })
        try scene.actInGroup(.cancel(try #require(scene.talk?.messages.first).id.question))
        #expect(try await asking.value?.map(\.state) == [.notDelivered(.canceled)])
        #expect(await waitUntil { scene.talk?.messages.first?.notes.map(\.text) == ["Não entregue. Você cancelou."] })
    }

    @Test func `with the service still running, the group is as it was when the window comes back`() async throws {
        let house = try await House(), group = try await house.scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?")
        try #require(await waitUntil { house.scene.controller.connection.groups.active[group]?.questions.count == 1 })
        let frame = try #require(house.scene.canvas.groupNodes.first).frame
        house.scene.controller.shutDown()
        let scene = await house.scene.reopen()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        House.useWires(in: scene)
        #expect(await waitUntil { scene.groupLooks == [.active] })
        #expect(scene.canvas.groupNodes.map(\.frame) == [frame] && scene.savedGroups.map(\.id) == [group])
        scene.controller.groups.open(group)
        try scene.actInGroup(.showConversation)
        #expect(await waitUntil { scene.talk?.messages.map(\.text) == ["Alguém mexeu?"] })
        try scene.actInGroup(.cancel(try #require(scene.talk?.messages.first).id.question))
        #expect(try await asking.value?.count == 1)
    }

    @Test func `a connection that is lost leaves the group and its question in the service`() async throws {
        let house = try await House(), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?")
        try #require(await waitUntil { scene.controller.connection.groups.active[group]?.questions.count == 1 })
        let before = scene.controller.connection.client
        house.service.crash()
        try #require(await waitUntil {
            let client = scene.controller.connection.client
            return client != nil && client !== before && scene.canvas.frameViews.count == 2
        })
        #expect(await waitUntil {
            scene.groupLooks == [.active] && scene.controller.connection.groups.active[group]?.questions.count == 1
        })
        #expect(scene.savedGroups.map(\.id) == [group])
        asking.cancel()
        _ = try? await asking.value
    }

    @Test func `a group that ends while the connection is down does not come back, and one made right after it does`() async throws {
        let house = try await House(), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?")
        try #require(await waitUntil { scene.controller.connection.groups.active[group]?.questions.count == 1 })
        try await house.goAway()
        scene.controller.groups.open(group)
        try scene.actInGroup(.dissolve)
        scene.click(try #require(scene.canvas.dialog).buttons[1])
        try #require(await waitUntil { scene.savedGroups.isEmpty && scene.canvas.groupNodes.isEmpty })
        #expect(await House.groups(of: house.callers[0], house.service).map(\.id) == [AgentTag(of: group)])
        // Before the service is back.
        scene.controller.groups.propose(scene.canvas.frameViews.map(\.elementID))
        try scene.actInGroup(.create)
        #expect(scene.canvas.groupNodes.isEmpty)
        try await house.comeBack()
        try #require(await waitUntil { scene.groupLooks == [.active] && scene.canvas.groupPanel == nil })
        let next = try #require(scene.canvas.groupNodes.first).group.id
        #expect(next != group && scene.savedGroups.map(\.id) == [next] && scene.controller.groups.keptConversations.isEmpty)
        #expect(await House.groups(of: house.callers[0], house.service).map(\.id) == [AgentTag(of: next)])
        _ = try? await asking.value
    }

    @Test func `who is taken out while the connection is down stays out until the person lets it in`() async throws {
        let house = try await House(terminals: 3), scene = house.scene, group = try await scene.groupBoth()
        let last = try #require(scene.canvas.frameViews.last).elementID
        #expect(await House.groups(of: house.callers[0], house.service).first?.agents.count == 2)
        try await house.goAway()
        scene.controller.groups.open(group)
        try scene.actInGroup(.remove(last))
        try #require(await waitUntil { scene.savedGroups.first?.members.count == 2 })
        #expect(await House.groups(of: house.callers[0], house.service).first?.agents.count == 2)
        // They want it back, and the service still does not know that it left.
        scene.click(try #require(scene.canvas.notice?.button))
        try await house.comeBack()
        try #require(await waitUntil { scene.canvas.groupPanel?.model.page.title == "Ligar a Grupo 1" })
        #expect(scene.groupLooks == [.active] && scene.savedGroups.first?.members.count == 2)
        #expect(await House.groups(of: house.callers[0], house.service).first?.agents.count == 1)
        try scene.actInGroup(.join(isOutside: false))
        #expect(await waitUntil { scene.savedGroups.first?.members.count == 3 && scene.canvas.groupPanel == nil })
        #expect(await House.groups(of: house.callers[0], house.service).first?.agents.count == 2)
    }

    @Test func `a question that waited for the window goes to the group without who was taken out meanwhile`() async throws {
        let house = try await House(terminals: 3), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?")
        try #require(await waitUntil { scene.controller.connection.groups.active[group]?.questions.count == 1 })
        try await house.goAway()
        let out = try await house.listen(as: 2), stays = try await house.listen()
        scene.controller.groups.open(group)
        try scene.actInGroup(.remove(house.callers[2].terminal.value))
        try #require(await waitUntil { scene.savedGroups.first?.members.count == 2 })
        try await house.comeBack()
        #expect(try await stays.value != nil)
        #expect(await house.core.listenerCount == 1)
        out.cancel()
        #expect(try await out.value == nil)
        asking.cancel()
        _ = try? await asking.value
    }

    @Test func `the answer of who was taken out meanwhile does not go, and the ones of the others do`() async throws {
        let house = try await House(terminals: 3), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?")
        let questions = [try await house.receive(as: 1), try await house.receive(as: 2)]
        try await house.goAway()
        for (caller, answer) in zip(house.callers[1...], zip(questions, ["Sai.", "Fica."])) {
            try await house.core.answer(caller, answer.0, answer.1)
        }
        scene.controller.groups.open(group)
        try scene.actInGroup(.remove(house.callers[1].terminal.value))
        try #require(await waitUntil { scene.savedGroups.first?.members.count == 2 })
        try await house.comeBack()
        #expect(await House.heard(asking) == ["Fica."])
        // The person reads both.
        scene.controller.groups.open(group)
        try scene.actInGroup(.showConversation)
        #expect(await waitUntil { scene.talk?.messages.dropFirst().map(\.text).sorted() == ["Fica.", "Sai."] })
        let notes = scene.talk?.messages.first { $0.text == "Sai." }?.notes.map(\.text) ?? []
        #expect(notes.count == 1 && notes.first?.hasPrefix("Não foi entregue ao Claude Code") == true)
        #expect(scene.talk?.messages.first { $0.text == "Fica." }?.notes.isEmpty == true)
    }

    @Test(arguments: [false, true])
    func `an answer that the person already read stays when they take out who gave it, and goes nowhere`(undo: Bool) async throws {
        let house = try await House(terminals: 3), scene = house.scene, group = try await scene.groupBoth()
        let out = house.callers[1].terminal.value
        scene.controller.groups.open(group)
        try scene.actInGroup(.showConversation)
        let asking = house.askAll(group, "Alguém mexeu?")
        let question = try await house.receive(as: 1), last = try await house.receive(as: 2)
        try await house.core.answer(house.callers[1], question, "Sai.")
        try #require(await waitUntil { scene.talk?.messages.map(\.text) == ["Alguém mexeu?", "Sai."] })
        #expect(scene.talk?.messages.last?.notes.isEmpty == true)

        try scene.actInGroup(.showTerminals)
        try scene.actInGroup(.remove(out))
        // The service sends the new membership before it answers the removal and the panel closes.
        try #require(await waitUntil { scene.canvas.groupPanel == nil && scene.notice?.hasSuffix(" saiu de Grupo 1.") == true })
        #expect(scene.savedGroups.first?.members.count == 2)
        let button = try #require(scene.canvas.notice?.button)
        #expect(button.label.text == "Desfazer")
        if undo {
            // Opening the panel dismisses the notice. The same agent can come back at once.
            scene.click(button)
            try #require(await waitUntil { scene.savedGroups.first?.inside.contains(out) == true })
        }
        scene.controller.groups.open(group)
        try scene.actInGroup(.showConversation)
        try #require(await waitUntil { scene.talk?.messages.last?.notes.count == 1 })
        #expect(scene.talk?.messages.map(\.text) == ["Alguém mexeu?", "Sai."])
        #expect(scene.talk?.messages.last?.notes.first?.text.hasPrefix("Não foi entregue ao Claude Code") == true)

        if !undo {
            // After reading, the person can still pull a new line to the group.
            scene.esc()
            let drop = try #require(scene.canvas.wiring.onDropOnGroup)
            drop(out, group)
            try #require(scene.canvas.groupPanel?.model.page.title == "Ligar a Grupo 1")
            try scene.actInGroup(.join(isOutside: false))
            try #require(await waitUntil { scene.savedGroups.first?.inside.contains(out) == true && scene.canvas.groupPanel == nil })
        }
        #expect(scene.savedGroups.first?.members.count == 3)
        try await house.core.answer(house.callers[2], last, "Fica.")
        #expect(await House.heard(asking) == ["Fica."])
    }

    @Test func `who asked and was taken out meanwhile does not get the answers that waited for the window`() async throws {
        let house = try await House(terminals: 3), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?", by: 2)
        let questions = [try await house.receive(as: 0), try await house.receive()]
        try await house.goAway()
        for (caller, question) in zip(house.callers, questions) { try await house.core.answer(caller, question, "Não.") }
        scene.controller.groups.open(group)
        try scene.actInGroup(.remove(house.callers[2].terminal.value))
        try #require(await waitUntil { scene.savedGroups.first?.members.count == 2 })
        try await house.comeBack()
        #expect(await House.heard(asking).isEmpty)
        #expect(await waitUntil { scene.groupLooks == [.active] })
    }

    @Test func `nobody gets an answer of a group that the person ended meanwhile`() async throws {
        let house = try await House(), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?"), question = try await house.receive()
        try await house.goAway()
        try await house.core.answer(house.callers[1], question, "Não.")
        scene.controller.groups.open(group)
        try scene.actInGroup(.dissolve)
        scene.click(try #require(scene.canvas.dialog).buttons[1])
        try #require(await waitUntil { scene.savedGroups.isEmpty })
        try await house.comeBack()
        #expect(await House.heard(asking).isEmpty)
        #expect(scene.controller.groups.keptConversations.isEmpty)
    }

    @Test(arguments: [true, false])
    func `the person hears that a group is over when another terminal closed meanwhile`(withTalk: Bool) async throws {
        let house = try await House(terminals: 3), scene = house.scene, group = try await scene.groupBoth()
        let asking = withTalk ? house.askAll(group, "Alguém mexeu?") : nil
        if withTalk {
            try #require(await waitUntil { scene.controller.connection.groups.active[group]?.questions.count == 1 })
        }
        try await house.goAway()
        scene.controller.groups.open(group)
        try scene.actInGroup(.remove(house.callers[2].terminal.value))
        try #require(await waitUntil { scene.savedGroups.first?.members.count == 2 })
        house.service.shells[1].exit()
        try #require(await waitUntil { await House.groups(of: house.callers[0], house.service).first?.agents.count == 1 })
        try await house.comeBack()
        let text = withTalk ? "O grupo Grupo 1 foi desfeito e a conversa, apagada." : "O grupo Grupo 1 foi desfeito."
        #expect(await waitUntil { scene.notice == text })
        #expect(await waitUntil { scene.savedGroups.isEmpty && scene.canvas.groupNodes.isEmpty })
        #expect(await House.groups(of: house.callers[0], house.service).isEmpty)
        #expect(scene.controller.groups.keptConversations.isEmpty)
        _ = try? await asking?.value
    }

    @Test func `a group that the service does not know waits until the person confirms it`() async throws {
        let house = try await House(), group = try await house.scene.groupBoth()
        guard case .current(let document) = house.scene.layoutFile.read() else {
            Issue.record("the layout is not in its file")
            return
        }
        house.scene.controller.groups.open(group)
        try house.scene.actInGroup(.dissolve)
        house.scene.click(try #require(house.scene.canvas.dialog).buttons[1])
        try #require(await waitUntil { house.scene.savedGroups.isEmpty })
        #expect(await House.groups(of: house.callers[0], house.service).isEmpty)

        let scene = try await house.scene.reopen(with: document)
        try #require(await waitUntil { scene.canvas.frameViews.compactMap(\.state.agent).count == 2 })
        House.useWires(in: scene)
        #expect(scene.groupLooks == [.inactive])
        #expect(await House.groups(of: house.callers[0], house.service).isEmpty)
        scene.controller.groups.open(group)
        #expect(scene.members?.access == .inactive(canConfirm: true))
        try scene.actInGroup(.confirmAll)
        #expect(await waitUntil { scene.groupLooks == [.active] })
        #expect(await House.groups(of: house.callers[0], house.service).map(\.id) == [AgentTag(of: group)])
        #expect(scene.savedGroups.map(\.id) == [group])
    }

    @Test func `another agent in the terminal takes part only after the person confirms it`() async throws {
        let house = try await House(), scene = house.scene, group = try await scene.groupBoth()
        scene.controller.groups.open(group)
        house.agents[1].end()
        try #require(await waitUntil { !house.agents[1].run.isAlive })
        house.service.shells[1].putInFront(nil)
        #expect(await waitUntil { scene.members?.inside.last?.note == "Sem agente. Quando um abrir, confirme aqui." })
        let next = try FakeAgent()
        house.service.shells[1].putInFront(SeenAgent(agent: .claudeCode, run: next.run))
        try #require(await waitUntil { scene.members?.inside.last?.needsConfirmation == true })
        let known = await House.groups(of: house.callers[0], house.service)
        #expect(known.count == 1 && known.first?.agents.isEmpty == true)
        try scene.actInGroup(.confirm(try #require(scene.members?.inside.last).id))
        #expect(await waitUntil { scene.members?.isSending == false && scene.members?.inside.last?.needsConfirmation == false })
        #expect(await House.groups(of: house.callers[0], house.service).first?.agents.count == 1)
    }

    @Test func `closing the last but one ends the group, and its conversation stays until the person erases it`() async throws {
        let house = try await House(), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?")
        try #require(await waitUntil { scene.controller.connection.groups.active[group]?.questions.count == 1 })
        scene.canvas.frameViews[1].takeKeyboard()
        try #require(scene.canvas.frameViews[1].isFocused)
        scene.controller.closeFocused()
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.dialog?.note?.text == "O grupo Grupo 1 será desfeito.")
        scene.click(try #require(scene.canvas.dialog).confirmButton)
        #expect(await waitUntil { scene.notice == "Grupo 1 foi desfeito. A conversa ainda está guardada." })
        #expect(scene.canvas.groupNodes.isEmpty && scene.savedGroups.isEmpty)
        // The service tells the end of the group before it answers for the terminal.
        #expect(await waitUntil { scene.canvas.frameViews.count == 1 })
        _ = try? await asking.value
        #expect(scene.controller.groups.keptConversations.map(\.title) == ["Conversa de Grupo 1"])
        scene.controller.groups.openEnded(group)
        #expect(scene.talk?.messages.map(\.text) == ["Alguém mexeu?"])
        try scene.actInGroup(.erase)
        scene.click(try #require(scene.canvas.dialog).confirmButton)
        #expect(await waitUntil { scene.controller.groups.keptConversations.isEmpty && scene.canvas.groupPanel == nil })
    }

    @Test func `after too many messages the group waits for the person`() async throws {
        let house = try await House(row: 2), scene = house.scene, group = try await scene.groupBoth()
        let asking = house.askAll(group, "Alguém mexeu?")
        let question = try await house.receive()
        try await house.core.answer(house.callers[1], question, "Não.")
        _ = try await asking.value
        try #require(await waitUntil { scene.groupLooks == [.paused] })
        try #require(await waitUntil { scene.notice?.hasSuffix("Grupo 1 está em pausa.") == true })
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(await waitUntil { scene.groupLooks == [.active] })
    }
}

/// What the window keeps of what the service tells.
struct WireLedgerTests {
    private let claude = TerminalID(UUID()), codex = TerminalID(UUID())
    private var wire: Wire {
        Wire(
            id: Self.id, first: WireEnd(terminal: claude, agent: .claudeCode), second: WireEnd(terminal: codex, agent: .codex),
            firstAsks: true, secondAsks: false
        )
    }
    private static let id = UUID()

    private func terminals(_ first: Agent?, _ second: Agent?) -> [TerminalState] {
        [(claude, first), (codex, second)].map { id, agent in
            TerminalState(
                id: id, project: UUID(), pid: 1, folder: "/tmp/sample-user/app", branch: nil, shell: "zsh", agent: agent,
                program: agent?.displayName, grid: Grid(columns: 80, rows: 24)
            )
        }
    }

    private func question(_ number: Int, _ state: AgentQuestion.State, id: UUID = UUID()) -> AgentQuestion {
        AgentQuestion(id: id, wire: Self.id, number: number, from: claude, text: "\(number)", askedAt: .now, state: state)
    }

    @Test func `it keeps the order, takes what is told again, and drops the oldest that is over`() {
        var ledger = WireLedger()
        ledger.apply(question(1, .delivered))
        #expect(ledger.states.isEmpty)
        ledger.apply(LiveWire(wire: wire))
        let second = question(2, .waiting(.busy)), first = question(1, .waiting(.busy))
        [second, first, second].forEach { ledger.apply($0) }
        ledger.apply(LiveWire(wire: wire, isPaused: true))
        #expect(ledger.states[Self.id]?.questions == [first, second] && ledger.states[Self.id]?.access == .paused)
        for number in 3...(WireLedger.kept + 1) { ledger.apply(question(number, .notDelivered(.canceled))) }
        #expect(ledger.states[Self.id]?.questions.map(\.number) == [1, 2] + Array(4...(WireLedger.kept + 1)))
    }

    @Test func `it knows who left, whoever comes after`() {
        var ledger = WireLedger()
        ledger.apply(LiveWire(wire: wire))
        ledger.apply(question(1, .waiting(.busy)))
        // The terminals may still say what they said before.
        ledger.end(Self.id, .agentChanged, among: terminals(.claudeCode, .codex))
        #expect(ledger.states[Self.id]?.access == .over(left: nil))
        ledger.look(at: terminals(.claudeCode, nil))
        #expect(ledger.states[Self.id]?.access == .over(left: codex))
        ledger.look(at: terminals(nil, .codex))
        #expect(ledger.states[Self.id]?.access == .over(left: codex) && ledger.states[Self.id]?.questions.count == 1)
        // Nothing of before goes to the next ones.
        ledger.apply(LiveWire(wire: wire))
        #expect(ledger.states[Self.id] == WireState(wire: wire))
    }

    @Test(arguments: WireEnding.allCases)
    func `only an agent that left leaves its conversation`(reason: WireEnding) {
        var ledger = WireLedger()
        ledger.apply(LiveWire(wire: wire))
        ledger.end(Self.id, reason, among: terminals(.claudeCode, nil))
        #expect(ledger.states.isEmpty == (reason != .agentChanged))
        // Until its terminal goes too.
        ledger.look(at: Array(terminals(.claudeCode, nil).prefix(1)))
        #expect(ledger.states.isEmpty)
    }
}
