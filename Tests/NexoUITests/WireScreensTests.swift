import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import NexoTestSupport
import Testing

private let pair = [CGRect(x: 52, y: 102, width: 482, height: 405), CGRect(x: 637, y: 147, width: 428, height: 299)]
private let question = "Revise o botão Voltar com o filtro ativo."

/// The canvas of the design, with Claude Code in the first terminal and Codex in the second.
@MainActor
private struct Pair {
    let scene: Scene
    let claude, codex: TerminalFrameView
    let wires = FakeWires()

    init(_ agents: [Agent?] = [.claudeCode, .codex]) async throws {
        let (scene, frames) = try await openScene(pair, Camera())
        self.scene = scene
        (claude, codex) = (frames[0], frames[1])
        for (shell, agent) in zip(scene.service.shells, agents) {
            if let agent { shell.inForeground = .program(name: agent.displayName, agent: agent) }
        }
        try #require(await waitUntil { frames.map(\.state.agent) == agents })
        scene.controller.environment.wires = { [wires] _ in wires }
        scene.controller.wires.start()
    }

    var canvas: CanvasView { scene.canvas }
    var model: WirePanelModel? { canvas.wirePanel?.model }
    var title: String? { model?.page.title }
    var saved: [CanvasWire] { if case .current(let document) = scene.layoutFile.read() { document.wires } else { [] } }
    var form: WireForm? { if case .form(let form) = model?.page { form } else { nil } }
    var conversation: WireConversation? { if case .conversation(let conversation) = model?.page { conversation } else { nil } }
    var notes: [String?]? { conversation?.messages.map(\.note) }
    var looks: [WireDisplay.Look] { canvas.wireViews.map(\.display.look) }

    /// Pulls the wire from the port of the first one.
    func pull(to end: CGPoint) {
        let port = scene.shown(534, 244)
        scene.press(port)
        scene.mouse(.leftMouseDragged, port.x + 40, port.y)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        scene.release(end)
    }

    func act(_ action: WireAction) throws { try #require(model).onAction(action) }

    func connect() async throws -> UUID {
        pull(to: scene.shown(850, 300))
        try act(.connect)
        try #require(await waitUntil { looks == [.active] && canvas.wirePanel == nil })
        return try #require(saved.first).id
    }

    /// Clicks the sign in the middle.
    func open() throws {
        let middle = try #require(canvas.wireViews.first?.path).middle
        scene.click(at: scene.shown(middle.x, middle.y))
    }

    /// What the notice offers.
    var wayBack: String? { canvas.notice?.button?.label.text }

    func reconnect() throws { scene.click(try #require(canvas.notice?.button)) }

    func answer(_ button: Int) throws { scene.click(try #require(canvas.dialog).buttons[button]) }
}

@MainActor
extension Scene {
    /// Once the messages are in place, check the fixed rows in the same frame, at two pixels per point for the letters.
    func expectPause(in panel: SidePanelHostView, reason: Int, divider: Int) throws {
        let shot = try screenshot(pixelsPerPoint: 2), tokens = Tokens.of(.light)
        let x = Int(panel.frame.minX) * 2, y = Int(panel.frame.minY) * 2
        let line = [30, 200, 400].map { shot.color(x + $0 * 2, y + divider * 2) }
        #expect(line.allSatisfy { $0.isClose(tokens.dialogBorder) }, "\(panel.frame), row \(divider): \(line)")
        let title = CGRect(x: x + 26 * 2, y: y + reason * 2, width: (404 - 26) * 2, height: 18 * 2)
        #expect(shot.has(tokens.warning, in: title), "\(panel.frame), row \(reason)")
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WireScreensTests {
    @Test func `without a service a saved wire stays in the file, and nothing of it shows`() async throws {
        let (scene, frames) = try await openScene(pair, Camera())
        guard case .current(var document) = scene.layoutFile.read() else {
            Issue.record("the layout did not come back")
            return
        }
        let wire = CanvasWire(source: frames[0].id.value, target: frames[1].id.value, curve: WireCurve(from: pair[0], to: pair[1]))
        document.wires = [wire]
        let again = try await scene.reopen(with: document)
        #expect(again.canvas.wireViews.isEmpty && again.canvas.wiring.parties.isEmpty)
        again.canvas.pointerMoved(again.pointer(.mouseMoved, again.shown(534, 244)))
        #expect(again.canvas.wiring.overlay.ports.isEmpty)
        #expect(NexoApp.menu().item(withTitle: "Terminal")?.submenu?.item(withTitle: "Conectar a outro terminal…") == nil)
        // It also goes to the front, which is the end of the file.
        let frame = try #require(again.canvas.frameView(frames[0].id))
        again.dragAndDrop(again.header(frame), by: 0, 40, .command)
        #expect(frame.frame == pair[0].offsetBy(dx: 0, dy: 40))
        func saved() -> CanvasDocument? { if case .current(let document) = again.layoutFile.read() { document } else { nil } }
        #expect(await waitUntil { saved()?.nodes.first { $0.id == wire.source }?.frame.minY == 142 })
        #expect(saved()?.wires.map(\.id) == [wire.id])
    }

    @Test func `nothing passes nor stays before the person confirms`() async throws {
        let pair = try await Pair(), scene = pair.scene
        pair.pull(to: scene.shown(850, 300))
        #expect(pair.title == "Conectar terminais" && pair.form == WireForm(isOnCanvas: false, canGoBothWays: true))
        #expect(pair.model?.route.sourceAsks == "Claude Code pode perguntar, e o Codex responde.")
        #expect(pair.model?.buttons.map(\.title) == ["Cancelar", "Conectar"])
        // The wire shows while they decide, without permission.
        #expect(pair.looks == [.draft] && pair.saved.isEmpty)
        // A Return that was for the terminal confirms nothing.
        scene.key("\r", code: 36)
        #expect(pair.wires.allowed.isEmpty)
        scene.esc()
        #expect(pair.model == nil && pair.canvas.wireViews.isEmpty && pair.saved.isEmpty)
        pair.pull(to: scene.shown(850, 300))
        scene.click(at: scene.shown(300, 600))
        #expect(pair.model == nil && pair.canvas.wireViews.isEmpty)
        // To the empty canvas.
        pair.pull(to: scene.shown(580, 600))
        #expect(pair.model == nil && scene.notice == nil)
        #expect(pair.wires.allowed.isEmpty)
    }

    @Test func `to connect says what to do next, and the wire turns blue`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        #expect(pair.scene.notice == "Conectados. Peça ao Claude Code para falar com o Codex." && pair.canvas.notice?.button == nil)
        try pair.open()
        #expect(pair.conversation == WireConversation(messages: [], access: .open))
        #expect(pair.model?.route.firstQuestion == "Peça ao Claude Code, no terminal dele, para falar com o Codex.")
        #expect(pair.model?.buttons.map(\.title) == ["Desconectar"])
    }

    @Test func `the keyboard goes through the form, and connects both ways`() async throws {
        let pair = try await Pair(), scene = pair.scene
        pair.pull(to: scene.shown(850, 300))
        scene.key("\t", code: 48)
        #expect(pair.model?.focus == .toggleAnsweringBack)
        #expect(scene.announcements.last == "Codex também pode perguntar, desmarcado")
        scene.key(" ", code: 49)
        #expect(pair.form?.goesBothWays == true && scene.announcements.last == "Codex também pode perguntar, marcado")
        scene.key("\t", code: 48)
        #expect(pair.model?.focus == .connect)
        scene.key("\r", code: 36)
        #expect(await waitUntil { pair.looks == [.active] })
        let wire = try #require(pair.wires.allowed.first)
        #expect(pair.wires.allowed.count == 1 && wire.firstAsks && wire.secondAsks)
        #expect(wire.first == WireEnd(terminal: pair.claude.id, agent: .claudeCode))
        #expect(wire.second == WireEnd(terminal: pair.codex.id, agent: .codex))
        #expect(pair.model == nil && pair.saved.map(\.id) == [wire.id] && pair.saved.first?.goesBothWays == true)
        #expect(scene.notice == "Conectados. Peça a um dos agentes para falar com o outro.")
    }

    @Test func `an agent that only asks is not offered the other way`() async throws {
        let pair = try await Pair([.antigravity, .codex])
        pair.pull(to: pair.scene.shown(850, 300))
        #expect(pair.form?.canGoBothWays == false && pair.model?.focusOrder == [.connect, .close])
        try pair.act(.toggleAnsweringBack)
        try pair.act(.connect)
        #expect(await waitUntil { pair.looks == [.active] })
        #expect(pair.wires.allowed.map(\.secondAsks) == [false])
    }

    @Test func `who leaves the form before the answer of the service ends without the wire`() async throws {
        let pair = try await Pair()
        pair.wires.holdsAnswers = true
        pair.pull(to: pair.scene.shown(850, 300))
        try pair.act(.connect)
        try #require(await waitUntil { pair.wires.isHolding })
        #expect(pair.form?.isSending == true)
        pair.scene.esc()
        #expect(pair.canvas.wireViews.isEmpty)
        pair.wires.release()
        #expect(await waitUntil { pair.wires.disconnected == pair.wires.allowed.map(\.id) })
        #expect(pair.saved.isEmpty && pair.canvas.wireViews.isEmpty)
    }

    @Test func `a refusal stays in the form, to try again, and leaves no wire`() async throws {
        let pair = try await Pair()
        pair.pull(to: pair.scene.shown(850, 300))
        for (answer, error) in [
            (.refused(pair.codex.id), "O Codex não aceitou a conexão. Nada foi enviado."),
            (.refused(pair.claude.id), "O Claude Code não aceitou a conexão. Nada foi enviado."),
            (.tooMany, "O limite é de 32 cabos ligados, somando todos os projetos. Desconecte um para ligar outro."),
        ] as [(WireAnswer, String)] {
            pair.wires.answer = answer
            try pair.act(.connect)
            #expect(await waitUntil { pair.form?.error == error && pair.scene.announcements.last == error })
        }
        pair.wires.answer = .agentChanged
        try pair.act(.connect)
        #expect(await waitUntil { pair.form?.reason == "Um dos agentes mudou. Confirme de novo." && pair.form?.error == nil })
        pair.wires.answer = .failed
        try pair.act(.connect)
        #expect(await waitUntil { pair.scene.notice == "Não foi possível conectar os terminais. Tente de novo." })
        #expect(pair.form?.canConnect == true && pair.saved.isEmpty)
        pair.scene.esc()
        #expect(pair.canvas.wireViews.isEmpty)
    }

    @Test func `each terminal that cannot be joined says why`() async throws {
        let pair = try await Pair(), scene = pair.scene, middle = scene.shown(850, 300)
        scene.click(at: scene.shown(534, 244))
        #expect(scene.notice == "Escolha outro terminal para conectar.")
        pair.wires.roles[pair.codex.id] = .notLinked
        pair.wires.onChange?()
        pair.pull(to: middle)
        #expect(scene.notice == "Este Codex não está ligado ao Nexo. O cabo não foi criado.")
        scene.click(try #require(pair.canvas.notice?.button))
        #expect(pair.canvas.dialog?.title.text == "Este Codex não está ligado ao Nexo")
        try pair.answer(0)
        pair.wires.roles[pair.codex.id] = .plainShell
        pair.wires.onChange?()
        pair.pull(to: middle)
        #expect(scene.notice == "O cabo só liga terminais com um agente aberto.")
        #expect(pair.model == nil && pair.wires.allowed.isEmpty)

        let other = try await Pair([.claudeCode, .antigravity])
        other.pull(to: other.scene.shown(850, 300))
        #expect(other.scene.notice == "O Antigravity não recebe perguntas pelo cabo." && other.canvas.notice?.button == nil)

        let known = try await Pair([.claudeCode, .openCode])
        known.wires.roles[known.codex.id] = .plainShell
        known.wires.onChange?()
        known.pull(to: known.scene.shown(850, 300))
        #expect(known.scene.notice == "O OpenCode ainda não pode ser ligado por cabo." && known.canvas.notice?.button == nil)
    }

    @Test func `a second wire for the same two shows the one there is`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        pair.pull(to: pair.scene.shown(850, 300))
        #expect(pair.scene.notice == "Claude Code e Codex já estão conectados.")
        let notice = try #require(pair.canvas.notice)
        #expect(notice.text.text == notice.notice.text && notice.text.frame.width >= notice.text.naturalWidth)
        pair.scene.click(try #require(notice.button))
        #expect(pair.title == "Conversa" && pair.saved.count == 1 && pair.wires.allowed.count == 1)
    }

    /// Nothing goes through that one, and its panel is where the person finds out why.
    @Test func `pulling again over a wire without permission opens its panel, with or without the agents`() async throws {
        let pair = try await Pair(), scene = pair.scene, wire = try await pair.connect(), middle = scene.shown(850, 300)
        func saysItIsConnected() -> Bool { scene.announcements.contains { $0.contains("já estão conectados") } }
        let answered = AgentQuestion.sample(pair.claude.id, .answered("Sim.", at: AgentQuestion.at(14, 38), isLate: false))
        pair.wires.change(wire, [answered], access: .over(left: nil))
        pair.pull(to: middle)
        #expect(pair.title == "Conversa" && pair.model?.buttons.map(\.title) == ["Remover cabo", "Conectar de novo"])
        scene.esc()

        // The service forgot what the person had allowed.
        pair.wires.states = [:]
        pair.wires.onChange?()
        try #require(pair.looks == [.idle] && pair.model == nil)
        pair.pull(to: middle)
        #expect(pair.form == WireForm(reason: WireText.reopened, isOnCanvas: true, canGoBothWays: true))
        scene.esc()

        scene.service.shells[1].inForeground = .shell
        try #require(await waitUntil { pair.codex.state.agent == nil })
        pair.pull(to: middle)
        #expect(pair.form?.obstacle?.title == "Abra um agente em cada terminal" && pair.form?.canConnect == false)
        #expect(pair.model?.focusOrder == [.disconnect, .close])
        scene.esc()
        #expect(!saysItIsConnected() && pair.saved.map(\.id) == [wire] && pair.wires.allowed.count == 1)

        // From the one without an agent, which has no port.
        pair.codex.takeKeyboard()
        let menu = try #require(NexoApp.menu(connectsTerminals: true).item(withTitle: "Terminal")?.submenu)
        let item = try #require(menu.item(withTitle: "Conectar a outro terminal…"))
        try #require(pair.codex.isFocused && scene.window.validateMenuItem(item))
        _ = scene.window.tryToPerform(item.action!, with: item)
        #expect(scene.announcements.last == "\(pair.claude.spokenName), cabo sem permissão")
        scene.key("\r", code: 36)
        #expect(pair.form?.obstacle?.title == "Abra um agente em cada terminal" && !saysItIsConnected())
        #expect(pair.model?.buttons.first == WireButton(title: "Remover cabo", action: .disconnect))
        scene.key("\t", code: 48)
        #expect(pair.model?.focus == .disconnect)
        scene.key("\r", code: 36)
        #expect(await waitUntil { pair.saved.isEmpty && pair.model == nil && pair.canvas.wireViews.isEmpty })
    }

    /// A notice takes the room of the panel in a short window.
    @Test func `what was said of a wire leaves when a panel opens, and what happens in the panel is still told`() async throws {
        let pair = try await Pair(), scene = pair.scene
        scene.window.setContentSize(Metrics.minWindow)
        scene.click(at: scene.shown(534, 244))
        #expect(scene.notice == "Escolha outro terminal para conectar.")
        // There the second terminal is out of the window, and the keyboard gets to it.
        let join = try #require(pair.canvas.wiring.onDrop)
        join(pair.claude.elementID, pair.codex.elementID)
        #expect(pair.form != nil && scene.notice == nil)
        try pair.act(.connect)
        #expect(await waitUntil { scene.notice?.hasPrefix("Conectados.") == true })
        let wire = try #require(pair.saved.first).id
        scene.controller.wires.open(wire)
        #expect(pair.title == "Conversa" && scene.notice == nil)
        #expect(pair.canvas.wirePanel?.frame.height == 352)
        pair.wires.change(wire, access: .paused)
        #expect(scene.notice == nil && pair.canvas.wirePanel?.frame.height == 352)
        pair.wires.canGoOn = false
        try pair.act(.goOn)
        #expect(await waitUntil { scene.notice == "Não foi possível tirar o cabo da pausa. Tente de novo." })
        #expect(pair.model != nil)
    }

    // MARK: Conversation

    @Test func `the conversation goes along with the question, and nothing comes over what the person does`() async throws {
        let pair = try await Pair(), wire = try await pair.connect(), id = UUID()
        func change(_ state: AgentQuestion.State) { pair.wires.change(wire, [.sample(pair.claude.id, state, id: id)]) }
        change(.waiting(.busy))
        #expect(pair.model == nil && pair.canvas.dialog == nil)
        try pair.open()
        #expect(pair.title == "Conversa" && pair.notes == ["Esperando. O Codex está ocupado."])
        #expect(pair.model?.focusOrder == [.cancel(id), .disconnect, .close])
        change(.delivered)
        #expect(pair.notes == ["Entregue às 14:36. Esperando a resposta."] && pair.model?.focusOrder == [.disconnect, .close])
        let spoken = pair.scene.announcements.count
        change(.answered("Preserva.", at: AgentQuestion.at(14, 38), isLate: false))
        #expect(pair.conversation?.messages.map(\.text) == ["Revise o botão Voltar com o filtro ativo.", "Preserva."])
        #expect(pair.notes == [nil, nil] && pair.scene.announcements.count == spoken)
        change(.unanswered(.timedOut))
        #expect(pair.title == "Conversa" && pair.canvas.dialog == nil)
    }

    @Test func `a question that waits can be cancelled, unless it has just gone`() async throws {
        let pair = try await Pair(), wire = try await pair.connect(), first = UUID(), second = UUID(), asker = pair.claude.id
        pair.wires.change(wire, [.sample(asker, .waiting(.busy), id: first)])
        try pair.open()
        try pair.act(.cancel(first))
        #expect(await waitUntil { pair.notes == ["Não entregue. Você cancelou."] })
        #expect(pair.wires.cancelled == [first] && pair.canvas.dialog == nil)
        pair.wires.cancellation = .tooLate
        pair.wires.change(wire, [.sample(asker, .waiting(.busy), id: second)])
        try pair.act(.cancel(second))
        #expect(await waitUntil { pair.notes == ["Entregue às 14:36, antes do cancelamento."] })
        #expect(pair.conversation?.messages.first?.tone == .warning)
        pair.wires.cancellation = .failed
        pair.wires.change(wire, [.sample(asker, .waiting(.busy))])
        try pair.act(.cancel(try #require(pair.wires.states[wire]?.questions.first).id))
        #expect(await waitUntil { pair.scene.notice == "Não foi possível cancelar a pergunta. Tente de novo." })
    }

    // MARK: Pause

    @Test func `a pause tells the person once, and goes on from the notice`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        pair.wires.change(wire, access: .paused)
        let paused = "10 mensagens sem você. O cabo entre Claude Code e Codex está em pausa."
        #expect(pair.scene.notice == paused && pair.looks == [.paused])
        #expect(pair.canvas.wireViews.first?.accessibilityLabel() == "Cabo de Claude Code para Codex, em pausa")
        // What is told again is not another pause.
        pair.wires.onChange?()
        #expect(pair.scene.announcements.count { $0 == paused } == 1)
        pair.wires.canGoOn = false
        pair.scene.click(try #require(pair.canvas.notice?.button))
        #expect(await waitUntil { pair.scene.notice == "Não foi possível tirar o cabo da pausa. Tente de novo." })
        #expect(pair.looks == [.paused])
        pair.wires.canGoOn = true
        try pair.open()
        #expect(pair.conversation?.access == .paused && pair.model?.buttons.map(\.title) == ["Desconectar", "Continuar"])
        try pair.act(.goOn)
        #expect(await waitUntil { pair.looks == [.active] && pair.conversation?.access == .open })
        #expect(pair.wires.resumed == [wire, wire])
    }

    @Test func `when it could not go on, the notice of the pause comes back`() async throws {
        let pair = try await Pair(), scene = pair.scene, wire = try await pair.connect(), clock = ManualClock()
        scene.controller.environment.noticeClock = clock
        let paused = "10 mensagens sem você. O cabo entre Claude Code e Codex está em pausa."
        pair.wires.change(wire, access: .paused)
        pair.wires.canGoOn = false
        scene.click(try #require(pair.canvas.notice?.button))
        try #require(await waitUntil { scene.notice == "Não foi possível tirar o cabo da pausa. Tente de novo." })
        try #require(await waitUntil { clock.waits == [.seconds(5)] })
        clock.advance(by: .seconds(5))
        #expect(await waitUntil { scene.notice == paused })
        // VoiceOver had already read it.
        #expect(scene.announcements.count { $0 == paused } == 1)
        pair.wires.canGoOn = true
        scene.click(try #require(pair.canvas.notice?.button))
        #expect(await waitUntil { pair.looks == [.active] && scene.notice != paused })
        #expect(pair.wires.resumed == [wire, wire])
    }

    @Test func `the notice of a pause comes back when the panel of its wire closes, while the pause goes on`() async throws {
        let pair = try await Pair(), scene = pair.scene, wire = try await pair.connect()
        var tellsPause: Bool { scene.notice?.contains("em pausa") == true }
        try pair.open()
        pair.wires.change(wire, [.sample(pair.claude.id, .waiting(.paused))], access: .paused)
        #expect(pair.conversation?.access == .paused && !tellsPause)
        scene.esc()
        #expect(pair.model == nil && tellsPause)
        try pair.open()
        #expect(pair.model != nil && !tellsPause)
        // Nor while they are asked whether to disconnect.
        try pair.act(.disconnect)
        #expect(pair.canvas.dialog != nil && !tellsPause)
        try pair.answer(0)
        #expect(pair.title == "Conversa" && !tellsPause)
        pair.wires.canGoOn = false
        try pair.act(.goOn)
        try #require(await waitUntil { scene.notice == "Não foi possível tirar o cabo da pausa. Tente de novo." })
        scene.esc()
        #expect(tellsPause)
        try pair.open()
        pair.wires.canGoOn = true
        try pair.act(.goOn)
        try #require(await waitUntil { pair.conversation?.access == .open })
        scene.esc()
        #expect(pair.model == nil && !tellsPause)
    }

    /// It takes the room of the panel in the smallest window, and what the person reads there is cut.
    @Test func `with the panel of a wire open no pause is told, and what is still in pause comes back after it`() async throws {
        let places = pair + [CGRect(x: 637, y: 520, width: 428, height: 240)]
        let agents: [Agent] = [.claudeCode, .codex, .claudeCode], wires = FakeWires()
        let (scene, frames) = try await openScene(places, Camera())
        for (shell, agent) in zip(scene.service.shells, agents) {
            shell.inForeground = .program(name: agent.displayName, agent: agent)
        }
        try #require(await waitUntil { frames.compactMap(\.state.agent) == agents })
        scene.controller.environment.wires = { _ in wires }
        scene.controller.wires.start()
        scene.window.setContentSize(Metrics.minWindow)
        let canvas = scene.canvas, paused = "10 mensagens sem você. O cabo entre Claude Code e Codex está em pausa."
        var height: CGFloat? { canvas.wirePanel?.frame.height }
        // There the other two are out of the window.
        let join = try #require(canvas.wiring.onDrop)
        func pull(_ target: Int) { join(frames[0].elementID, frames[target].elementID) }
        func act(_ action: WireAction) throws { try #require(canvas.wirePanel).model.onAction(action) }
        pull(1)
        try act(.connect)
        try #require(await waitUntil { canvas.wirePanel == nil && wires.allowed.count == 1 })
        let first = wires.allowed[0].id
        wires.change(first, access: .paused)
        #expect(scene.notice == paused)

        // The form of another wire, and what comes of it goes before the pause.
        pull(2)
        #expect(scene.notice == nil && height == 352)
        try act(.connect)
        try #require(await waitUntil { canvas.wirePanel == nil && wires.allowed.count == 2 })
        let second = wires.allowed[1].id
        #expect(scene.notice?.hasPrefix("Conectados.") == true)
        scene.controller.notices.dismissTemporary()
        #expect(scene.notice == paused)

        // Its conversation, with a pause that comes, goes and comes again meanwhile.
        scene.controller.wires.open(second)
        #expect(scene.notice == nil && height == 352)
        for access in [WireState.Access.open, .paused] {
            wires.change(first, access: access)
            #expect(scene.notice == nil && height == 352)
        }
        scene.esc()
        #expect(canvas.wirePanel == nil && scene.notice == paused)

        // Nor over what the person is asked about the other one.
        wires.change(second, [.sample(frames[0].id, .waiting(.busy))])
        scene.controller.wires.open(second)
        try act(.disconnect)
        #expect(canvas.dialog != nil && scene.notice == nil)
        scene.click(try #require(canvas.dialog).buttons[0])
        #expect(canvas.wirePanel != nil && scene.notice == nil && height == 352)

        // One that is over by then does not come back.
        wires.change(first, access: .open)
        scene.esc()
        #expect(canvas.wirePanel == nil && scene.notice == nil)
    }

    @Test func `the notice of a pause leaves with the pause, and with its permission`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        pair.wires.change(wire, access: .paused)
        #expect(pair.canvas.notice?.button != nil)
        // The person wrote in one of the terminals.
        pair.wires.change(wire, access: .open)
        #expect(pair.scene.notice?.contains("em pausa") != true)
        pair.wires.change(wire, access: .paused)
        #expect(pair.scene.notice?.contains("em pausa") == true)
        pair.wires.change(wire, access: .over(left: pair.codex.id))
        #expect(pair.scene.notice?.contains("em pausa") != true && pair.looks == [.idle])
    }

    // MARK: Taking it away

    @Test func `with a conversation it asks first, and the wire may come back without its permission`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        pair.wires.change(wire, [.sample(pair.claude.id, .answered("Sim.", at: AgentQuestion.at(14, 38), isLate: false))])
        try pair.open()
        try pair.act(.disconnect)
        let dialog = try #require(pair.canvas.dialog)
        #expect(dialog.title.text == "Desconectar os terminais?" && pair.wires.disconnected.isEmpty)
        #expect(dialog.text.text == "Os dois terminais continuam abertos, com o que estiver rodando.")
        #expect(dialog.secondary.text == "A conversa entre Claude Code e Codex é apagada." && dialog.note == nil)
        #expect(dialog.card.frame.size == CGSize(width: 539, height: 203))
        try pair.answer(0)
        #expect(pair.title == "Conversa")
        try pair.act(.disconnect)
        try pair.answer(1)
        #expect(await waitUntil { pair.canvas.wireViews.isEmpty })
        #expect(pair.wires.disconnected == [wire] && pair.saved.isEmpty && pair.canvas.frameViews.count == 2)
        #expect(pair.scene.notice == "Claude Code e Codex foram desconectados.")
        #expect(pair.scene.announcements.last == "Claude Code e Codex foram desconectados.")
        try pair.reconnect()
        #expect(pair.scene.notice == nil && pair.form == WireForm(isOnCanvas: false, canGoBothWays: true))
        pair.scene.esc()
        #expect(pair.scene.notice == "Os terminais continuam independentes." && pair.canvas.wireViews.isEmpty)
        #expect(pair.wires.allowed.count == 1)
    }

    @Test func `without a conversation it goes at once`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        try pair.open()
        try pair.act(.disconnect)
        #expect(pair.canvas.dialog == nil)
        #expect(await waitUntil { pair.saved.isEmpty && pair.model == nil && pair.wayBack == "Conectar novamente" })
    }

    @Test func `the way back is there only while the two can be connected`() async throws {
        let pair = try await Pair([.claudeCode, .claudeCode]), shell = pair.scene.service.shells[1]
        _ = try await pair.connect()
        try pair.open()
        try pair.act(.disconnect)
        let text = "Os dois Claude Code foram desconectados."
        try #require(await waitUntil { pair.scene.notice == text && pair.wayBack == "Conectar novamente" })
        let heard = pair.scene.announcements.count
        shell.inForeground = .shell
        #expect(await waitUntil { pair.scene.notice == text && pair.wayBack == nil })
        shell.inForeground = .program(name: "Claude Code", agent: .claudeCode)
        #expect(await waitUntil { pair.wayBack == "Conectar novamente" })
        // It is the same notice, told once.
        #expect(!pair.scene.announcements.dropFirst(heard).contains(text))
        try pair.reconnect()
        try pair.act(.connect)
        #expect(await waitUntil { pair.looks == [.active] && pair.saved.count == 1 })
    }

    // MARK: Closing a terminal

    @Test func `closing a terminal says what is lost with its wire`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        func note(closing frame: TerminalFrameView) async throws -> String? {
            frame.takeKeyboard()
            try #require(frame.isFocused)
            pair.scene.controller.closeFocused()
            try #require(await waitUntil { pair.canvas.dialog != nil })
            let note = pair.canvas.dialog?.note?.text
            pair.scene.esc()
            try #require(pair.canvas.dialog == nil)
            return note
        }
        #expect(try await note(closing: pair.claude) == nil)
        pair.wires.change(wire, [.sample(pair.claude.id, .answered("Sim.", at: AgentQuestion.at(14, 38), isLate: false))])
        #expect(try await note(closing: pair.claude) == "O cabo com o Codex sai, e a conversa entre eles é apagada.")
        #expect(try await note(closing: pair.codex) == "O cabo com o Claude Code sai, e a conversa entre eles é apagada.")
        pair.wires.change(wire, [.sample(pair.claude.id, .waiting(.busy))])
        #expect(try await note(closing: pair.claude)
            == "O cabo com o Codex sai. A pergunta que está esperando é cancelada, e a conversa é apagada.")
        #expect(pair.saved.count == 1)
    }

    @Test func `the line about the wires says how many leave, and nothing when nothing was said`() {
        let claude = TerminalID(UUID()), codex = TerminalID(UUID()), wire = Self.wire(claude, codex)
        let quiet = WireState(wire: wire), asked = WireState(wire: wire, questions: [.sample(claude, .waiting(.busy))])
        let other = WireName("Codex"), twin = Self.route("Claude Code", "Claude Code").targetName
        #expect(WireText.closing([]) == nil && WireText.closing([(other, nil), (twin, quiet)]) == nil)
        #expect(WireText.closing([(other, asked), (twin, asked)])
            == "Os 2 cabos deste terminal saem, e as conversas são apagadas.")
        #expect(WireText.closing([(other, quiet), (twin, asked)]) == "Os 2 cabos deste terminal saem, e a conversa é apagada.")
        let two = WireState(wire: wire, questions: [.sample(claude, .waiting(.busy)), .sample(codex, .waiting(.busy))])
        #expect(WireText.closing([(other, two)])
            == "O cabo com o Codex sai. As 2 perguntas que estão esperando são canceladas, e a conversa é apagada.")
        // Without permission nothing waits anymore.
        let over = WireState(wire: wire, access: .over(left: codex), questions: [.sample(claude, .waiting(.busy))])
        #expect(WireText.closing([(twin, over)])?.hasSuffix(" sai, e a conversa entre eles é apagada.") == true)
    }

    @Test func `it says which questions and answers are lost`() {
        let claude = TerminalID(UUID()), codex = TerminalID(UUID()), route = Self.route()
        func content(_ questions: [AgentQuestion], _ access: WireState.Access = .open) -> DialogContent {
            .disconnecting(route, WireState(wire: Self.wire(claude, codex), access: access, questions: questions))
        }
        let end = "a conversa entre Claude Code e Codex é apagada."
        let one = content([.sample(claude, .waiting(.busy))])
        #expect(one.secondary == "A pergunta que está esperando é cancelada, e \(end)" && one.note == nil)
        let two = content([.sample(claude, .waiting(.busy)), .sample(claude, .waiting(.notListening)), .sample(codex, .delivered)])
        #expect(two.secondary == "As 2 perguntas que estão esperando são canceladas, e \(end)")
        #expect(two.note == "O Codex não vai receber a resposta que está esperando.")
        #expect(content([.sample(claude, .delivered), .sample(codex, .delivered)]).note
            == "Os dois ficam sem as respostas que estão esperando.")
        let over = content([.sample(claude, .waiting(.busy)), .sample(codex, .delivered)], .over(left: codex))
        #expect(over.secondary == "A conversa entre Claude Code e Codex é apagada." && over.note == nil)
    }

    @Test func `a wire that could not be disconnected stays`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        pair.wires.canDisconnect = false
        try pair.open()
        try pair.act(.disconnect)
        #expect(await waitUntil { pair.scene.notice == "Não foi possível desconectar os terminais. Tente de novo." })
        #expect(pair.saved.count == 1 && pair.canvas.wireViews.count == 1 && pair.wayBack == nil)
    }

    // MARK: Without permission

    @Test func `after an agent leaves, what was said stays with the names of who said it`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        pair.wires.change(wire, [
            .sample(pair.claude.id, .answered("Sim.", at: AgentQuestion.at(14, 38), isLate: false)),
            .sample(pair.claude.id, .waiting(.busy), number: 2),
        ])
        try pair.open()
        pair.scene.service.shells[1].inForeground = .shell
        try #require(await waitUntil { pair.codex.state.agent == nil })
        pair.wires.change(wire, access: .over(left: pair.codex.id))
        #expect(pair.looks == [.idle] && pair.title == "Conversa")
        #expect(pair.conversation?.messages.map(\.sender) == ["Claude Code", "Codex", "Claude Code"])
        #expect(pair.notes == [nil, nil, "Não entregue. O Codex foi fechado antes da entrega."])
        #expect(pair.model?.buttons.map(\.title) == ["Remover cabo"])
        // With an agent in each one again.
        pair.scene.service.shells[1].inForeground = .program(name: "Claude Code", agent: .claudeCode)
        try #require(await waitUntil { pair.model?.buttons.map(\.title) == ["Remover cabo", "Conectar de novo"] })
        #expect(pair.model?.route.target == "Codex")
        try pair.act(.connectAgain)
        #expect(pair.form?.reason == "Um dos agentes mudou. Confirme de novo." && pair.form?.canConnect == true)
        #expect(pair.model?.route.sourceAsks == "Claude Code pode perguntar, e o outro responde.")
        try pair.act(.connect)
        #expect(await waitUntil { pair.looks == [.active] })
        #expect(pair.wires.allowed.last?.second.agent == .claudeCode && pair.saved.map(\.id) == [wire])
    }

    /// What the person was about to allow was for the other one.
    @Test func `the form of a new wire leaves when the agent does`() async throws {
        let pair = try await Pair()
        pair.pull(to: pair.scene.shown(850, 300))
        try #require(pair.form != nil)
        pair.scene.service.shells[1].inForeground = .shell
        #expect(await waitUntil { pair.model == nil && pair.canvas.wireViews.isEmpty })
    }

    @Test func `a wire goes with its terminal, and its panel too`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        try pair.open()
        pair.scene.service.shells[1].exit()
        #expect(await waitUntil { pair.canvas.wireViews.isEmpty && pair.model == nil && pair.saved.isEmpty })
        #expect(pair.canvas.frameViews.count == 1 && pair.scene.notice?.contains("desconectados") != true)
    }

    @Test func `after opening again it is there without permission, and can be taken away`() async throws {
        let pair = try await Pair()
        pair.pull(to: pair.scene.shown(850, 300))
        try pair.act(.toggleAnsweringBack)
        try pair.act(.connect)
        try #require(await waitUntil { pair.looks == [.active] })
        // The service forgot what the person had allowed.
        pair.wires.states = [:]
        pair.wires.onChange?()
        #expect(pair.looks == [.idle])
        try pair.open()
        // The other way was on, and does not come checked.
        #expect(pair.form == WireForm(
            reason: "A conexão foi interrompida. Confirme de novo.", isOnCanvas: true, canGoBothWays: true, goesBothWays: false
        ))
        #expect(pair.model?.focusOrder == [.toggleAnsweringBack, .disconnect, .connect, .close])
        // The terminals come back with a shell.
        pair.scene.service.shells[1].inForeground = .shell
        #expect(await waitUntil { pair.form?.obstacle?.title == "Abra um agente em cada terminal" })
        #expect(pair.form?.canConnect == false && pair.model?.focusOrder == [.disconnect, .close])
        try pair.act(.connect)
        #expect(pair.wires.allowed.count == 1)
        try pair.act(.disconnect)
        #expect(await waitUntil { pair.saved.isEmpty && pair.model == nil })
        // There is nobody to connect to.
        #expect(pair.canvas.dialog == nil && pair.wayBack == nil)
        #expect(pair.scene.notice?.hasSuffix(" foram desconectados.") == true)
    }

    // MARK: What the service lets through

    @Test func `a wire that is still alive comes back as it was, with its conversation`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        pair.wires.change(wire, [.sample(pair.claude.id, .answered("Sim.", at: AgentQuestion.at(14, 38), isLate: false))])
        let scene = await pair.scene.reopen()
        try #require(await waitUntil { scene.canvas.frameViews.compactMap(\.state.agent).count == 2 })
        scene.controller.environment.wires = { [wires = pair.wires] _ in wires }
        scene.controller.wires.start()
        #expect(scene.canvas.wireViews.map(\.display.look) == [.active])
        scene.controller.wires.open(wire)
        guard case .conversation(let conversation) = scene.canvas.wirePanel?.model.page else {
            Issue.record("the conversation did not come back")
            return
        }
        #expect(conversation.messages.count == 2 && conversation.access == .open && pair.wires.allowed.count == 1)
    }

    @Test func `the canvas shows every wire that is alive, the way it goes, and keeps the others without permission`() async throws {
        let pair = try await Pair(), old = try await pair.connect()
        pair.wires.states = [:]
        pair.wires.onChange?()
        #expect(pair.looks == [.idle] && pair.saved.map(\.id) == [old])
        // The document does not have this one, and the two of them have another one there.
        var live = Wire(
            id: UUID(), first: WireEnd(terminal: pair.codex.id, agent: .codex),
            second: WireEnd(terminal: pair.claude.id, agent: .claudeCode), firstAsks: true, secondAsks: false
        )
        pair.wires.states = [live.id: WireState(wire: live)]
        pair.wires.onChange?()
        #expect(pair.looks == [.active] && pair.saved.map(\.id) == [live.id])
        #expect(pair.saved.first?.source == pair.codex.elementID && pair.saved.first?.goesBothWays == false)
        live.secondAsks = true
        pair.wires.states = [live.id: WireState(wire: live)]
        pair.wires.onChange?()
        #expect(pair.saved.map(\.goesBothWays) == [true] && pair.canvas.wireViews.count == 1)
        // One of a terminal that is not here has no place.
        live.id = UUID()
        live.first.terminal = TerminalID(UUID())
        pair.wires.states[live.id] = WireState(wire: live)
        pair.wires.onChange?()
        #expect(pair.canvas.wireViews.count == 1 && pair.saved.count == 1)
    }

    @Test func `a wire that the person gave up on does not show, even while the service has it`() async throws {
        let pair = try await Pair()
        pair.pull(to: pair.scene.shown(850, 300))
        pair.wires.holdsAnswers = true
        try pair.act(.connect)
        try #require(await waitUntil { pair.wires.isHolding })
        let wire = try #require(pair.wires.allowed.first)
        // The service tells of it before it answers.
        pair.wires.states[wire.id] = WireState(wire: wire)
        pair.wires.onChange?()
        #expect(pair.looks == [.draft] && pair.saved.isEmpty)
        pair.scene.esc()
        #expect(pair.canvas.wireViews.isEmpty && pair.saved.isEmpty)
        pair.wires.release()
        #expect(await waitUntil { pair.wires.disconnected == [wire.id] && pair.wires.states.isEmpty })
        #expect(pair.canvas.wireViews.isEmpty && pair.saved.isEmpty)
    }

    // MARK: As in the design

    @Test func `the panel is in the place of the design, in both themes and in the smallest window`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        for (theme, size, frame) in [
            (NSAppearance.Name.aqua, Metrics.window, CGRect(x: 626, y: 70, width: 474, height: 636)),
            (.darkAqua, Metrics.window, CGRect(x: 626, y: 70, width: 474, height: 636)),
            (.aqua, Metrics.minWindow, CGRect(x: 190, y: 62, width: 430, height: 352)),
        ] {
            pair.scene.window.appearance = NSAppearance(named: theme)
            pair.canvas.viewDidChangeEffectiveAppearance()
            pair.scene.window.setContentSize(size)
            pair.wires.change(wire, [.sample(pair.claude.id, .waiting(.busy))], access: .paused)
            pair.scene.controller.wires.open(wire)
            pair.scene.window.layoutIfNeeded()
            let panel = try #require(pair.canvas.wirePanel), tokens = Tokens.of(theme == .aqua ? .light : .dark)
            let look = Metrics.WirePanel.of(windowHeight: size.height)
            #expect(pair.scene.notice == nil, "\(theme.rawValue) \(size)")
            #expect(panel.frame == frame, "\(theme.rawValue) \(size)")
            let end = Int(frame.maxY) - Int(look.footerBottom), midY = end - Int(look.modal.buttonHeight / 2)
            let primaryLeft = Int(frame.maxX - look.modal.margin - look.primaryWidth)
            let primaryMidX = primaryLeft + Int(look.primaryWidth / 2)
            let besideLeft = primaryLeft - Int(Metrics.WirePanel.buttonGap + look.besideWidth)
            let besideMidX = besideLeft + Int(look.besideWidth / 2)
            let shot = try pair.scene.screenshot(), card = shot.color(Int(frame.minX) + 34, midY)
            let options = DisplayOptions.current
            let menu = Surface.of(.menu, tokens.theme, options: options)
            let primary = Surface.of(.primary, tokens.theme, options: options)
            let subtle = Surface.of(.subtle, tokens.theme, options: options)
            // "Continuar", and "Desconectar" beside it, sampled inside the capsule away from the centered label.
            #expect(menu.paints(card))
            #expect(primary.paints(shot.color(primaryLeft + 12, midY)))
            #expect(subtle.paints(shot.color(besideLeft + 8, midY), over: card))
            // How far they are from the bottom; the subtle button has no glow below it.
            #expect(primary.paints(shot.color(primaryMidX, end - 3)), "\(theme.rawValue) \(size)")
            #expect(subtle.paints(shot.color(besideMidX, end - 3), over: card), "\(theme.rawValue) \(size)")
            #expect(menu.paints(shot.color(besideMidX, end + 3)), "\(theme.rawValue) \(size)")
            pair.scene.esc()
        }
    }

    @Test func `the wire panel switches visual measures with the window height, apart from shortening tall content`() async throws {
        let pair = try await Pair(), wire = try await pair.connect(), scene = pair.scene
        for (height, look, isShort) in [
            (599, Metrics.WirePanel.compact, true), (600, .regular, true), (627, .regular, true), (628, .regular, false),
        ] as [(CGFloat, Metrics.WirePanel, Bool)] {
            scene.window.setContentSize(CGSize(width: 900, height: height))
            scene.controller.wires.open(wire)
            scene.window.layoutIfNeeded()
            let panel = try #require(pair.canvas.wirePanel)
            #expect(panel.frame.width == look.width && panel.model.look == look && panel.model.isShort == isShort, "\(height)")
            scene.esc()
        }
    }

    @Test func `a conversation opens at its end, and stays there as it grows unless the person went up`() async throws {
        let pair = try await Pair(), wire = try await pair.connect(), scene = pair.scene
        func questions(_ count: Int) -> [AgentQuestion] {
            (1...count).map {
                .sample(
                    pair.claude.id, $0 == count ? .waiting(.busy) : .answered("Sim.", at: AgentQuestion.at(14, 38), isLate: false), number: $0,
                    wire: wire, text: String(repeating: question + " ", count: $0 % 3 + 1)
                )
            }
        }
        func list() -> NSScrollView? { pair.canvas.wirePanel.flatMap { Self.list(in: $0) } }
        var height: CGFloat { list()?.documentView?.frame.height ?? 0 }
        // It may still move after it is there, and so once is not enough.
        func stays(_ isRight: (CGRect) -> Bool) async -> Bool {
            var times = 0
            return await waitUntil {
                scene.window.layoutIfNeeded()
                times = list().map { isRight($0.documentVisibleRect) } == true ? times + 1 : 0
                return times == 5
            }
        }
        func isAtEnd(_ shown: CGRect) -> Bool { shown.maxY >= height - 1 }
        var place: String { "\(list()?.documentVisibleRect ?? .null) of \(height)" }

        for size in [Metrics.window, Metrics.minWindow] {
            scene.window.setContentSize(size)
            for access in [.open, .paused] as [WireState.Access] {
                // From one that fits to some that are much longer, and the ones that are just a little longer in between.
                for count in 1...9 {
                    pair.wires.change(wire, questions(count), access: access)
                    scene.controller.wires.open(wire)
                    #expect(await stays(isAtEnd), "\(count) \(size) \(access) \(place)")
                    scene.esc()
                }
            }
            pair.wires.change(wire, questions(9), access: .open)
            scene.controller.wires.open(wire)
            try #require(await stays(isAtEnd))
            var before = height
            pair.wires.change(wire, questions(10))
            #expect(await stays { isAtEnd($0) && height > before + 1 }, "\(size)")

            let panel = try #require(pair.canvas.wirePanel)
            panel.scrollList(by: -150)
            try #require(await stays { !isAtEnd($0) })
            let top = try #require(list()?.documentVisibleRect.minY)
            before = height
            pair.wires.change(wire, questions(11))
            #expect(await stays { abs($0.minY - top) <= 1 && height > before + 1 }, "\(size)")
            panel.scrollList(by: 10_000)
            try #require(await stays(isAtEnd))
            before = height
            pair.wires.change(wire, questions(12))
            #expect(await stays { isAtEnd($0) && height > before + 1 }, "\(size)")
            scene.esc()
        }
    }

    private static func list(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        for child in view.subviews {
            if let found = list(in: child) { return found }
        }
        return nil
    }

    @Test func `why a wire is paused stays in view with a long conversation`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        let questions: [AgentQuestion] = (1...12).map {
            .sample(
                pair.claude.id, $0 == 12 ? .waiting(.paused) : .answered("Sim.", at: AgentQuestion.at(14, 38), isLate: false), number: $0, wire: wire
            )
        }
        pair.wires.change(wire, questions, access: .paused)
        // From the top of the panel, as in the design: the first line of the reason, and the divider that the messages go by.
        for (size, reason, divider) in [(Metrics.window, 173, 236), (Metrics.minWindow, 73, 128)] as [(CGSize, Int, Int)] {
            pair.scene.window.setContentSize(size)
            pair.scene.controller.wires.open(wire)
            let panel = try #require(pair.canvas.wirePanel)
            try #require(await waitUntil {
                pair.scene.window.layoutIfNeeded()
                guard let list = Self.list(in: panel), let document = list.documentView else { return false }
                let shown = list.documentVisibleRect
                return shown.height > 0 && shown.minY > 0 && shown.maxY >= document.frame.height - 1
            })
            try pair.scene.expectPause(in: panel, reason: reason, divider: divider)
            pair.scene.esc()
        }
    }

    /// In the smallest window the content is short of room, and what goes on below fades out.
    @Test func `the notice about the other company shows whole in the smallest window`() async throws {
        let (scene, _) = try await openScene(pair, Camera()), name = Agent.claudeCode.displayName
        let menu = Surface.of(.menu, .light, options: .current)
        typealias W = Metrics.WirePanel
        let compact = W.compact
        // Between the divider below the names and the first line.
        let top = Int(compact.modal.header + compact.routeTop + compact.nameAdvance + compact.placeAdvance + Metrics.border + compact.pageTop) - 2
        func show(_ route: WireRoute, _ reason: String?, canGoBothWays: Bool) throws -> CGRect {
            let form = WireForm(reason: reason, isOnCanvas: reason != nil, canGoBothWays: canGoBothWays)
            scene.canvas.show(sidePanel: WirePanelHostView(
                model: WirePanelModel(theme: .light, route: route, page: .form(form)) { _ in }
            ))
            let panel = try #require(scene.canvas.wirePanel)
            return panel.frame
        }
        func row(_ y: Int, of panel: CGRect, _ shot: NSBitmapImageRep) -> [ColorValue] {
            (24..<406).map { shot.color(Int(panel.minX) + $0, Int(panel.minY) + y) }
        }
        func hasText(_ row: [ColorValue]) -> Bool { row.contains { !menu.paints($0) } }

        // As long as a branch may be there.
        let long = ("feat/filtros-da-tela-inicial", "fix/tempo-limite-do-servidor")
        try #require(long.0.count == W.branchLetters && long.1.count == W.branchLetters)
        let together = Self.route(name, name), tall = CGSize(width: Metrics.minWindow.width, height: 590)
        for (route, words, reason, lines) in [
            // Two of the notice, and what is above it. With the same agent on both sides, `words` is what the smallest window has room for.
            (Self.route(), Self.route(), WireText.reopened, 4), (Self.route(name, name, ("feat/filtros", "fix/timeout")), together, nil, 3),
            (Self.route(name, name, long), together, WireText.reopened, 4),
        ] as [(WireRoute, WireRoute, String?, Int)] {
            // Still compact, with room for everything and nothing below the notice.
            scene.window.setContentSize(tall)
            var panel = try show(words, reason, canGoBothWays: false)
            var whole: [[ColorValue]] = []
            #expect(await waitUntil {
                guard let shot = try? scene.screenshot() else { return false }
                whole = (top..<top + 200).map { row($0, of: panel, shot) }
                let texts = whole.map { hasText($0) }
                return texts.indices.count { texts[$0] && ($0 == 0 || !texts[$0 - 1]) } == lines && texts.last == false
            })
            let height = try #require(whole.lastIndex { hasText($0) }) + 1

            scene.window.setContentSize(Metrics.minWindow)
            panel = try show(route, reason, canGoBothWays: true)
            #expect(panel.size == CGSize(width: compact.width, height: 352))
            // Above the fade and the buttons.
            let fade = 352 - Int(compact.footerBottom + compact.modal.buttonHeight + compact.footerTop + compact.fade)
            #expect(top + height <= fade)
            #expect(await waitUntil {
                guard let shot = try? scene.screenshot() else { return false }
                return (0..<height).allSatisfy { y in
                    zip(row(top + y, of: panel, shot), whole[y]).allSatisfy { $0.isNear($1) }
                }
            }, "\(route.source) \(route.sourcePlace ?? "")")
            // The other way is offered above the fade, without scrolling.
            let shot = try scene.screenshot()
            #expect((top + height + 6..<fade).contains { hasText(row($0, of: panel, shot)) }, "\(route.source) \(route.sourcePlace ?? "")")
        }
    }

    @Test func `the button that connects is where the design has it, and gray while there is no agent`() async throws {
        let pair = try await Pair()
        pair.pull(to: pair.scene.shown(850, 300))
        pair.scene.window.layoutIfNeeded()
        let tokens = Tokens.of(.light), before = try pair.scene.screenshot(), card = before.color(660, 657)
        // Sampled inside the left margin of each capsule, clear of the centered label.
        #expect(Surface.of(.primary, .light, options: .current).paints(before.color(910, 657)))
        #expect(Surface.of(.subtle, .light, options: .current).paints(before.color(775, 657), over: card))
        try pair.act(.toggleAnsweringBack)
        // The box of the other way.
        #expect(await waitUntil {
            let shot = try? pair.scene.screenshot()
            return shot?.has(tokens.accent, in: CGRect(x: 652, y: 320, width: 24, height: 50)) == true
        })
        pair.scene.esc()
        _ = try await pair.connect()
        pair.wires.states = [:]
        pair.scene.service.shells[1].inForeground = .shell
        try #require(await waitUntil { pair.codex.state.agent == nil })
        try pair.open()
        #expect(pair.form?.canConnect == false && pair.canvas.wirePanel?.frame.height == 636)
        let shot = try pair.scene.screenshot(), cardAfter = shot.color(660, 657)
        let subtle = try #require(Surface.of(.subtle, .light, options: .current).colors(over: cardAfter).first)
        let faded = AlphaColor(color: subtle, alpha: Surface.disabledOpacity).over(cardAfter)
        #expect(shot.color(910, 657).isNear(faded))
        // "Remover cabo", beside it.
        #expect(Surface.of(.subtle, .light, options: .current).paints(shot.color(758, 657), over: cardAfter))
    }

    // MARK: Texts

    private static func route(
        _ source: String = "Claude Code", _ target: String = "Codex", _ places: (String, String) = ("a", "a")
    ) -> WireRoute {
        WireRoute(
            source: source, target: target, project: "app-pedidos", sourcePlace: places.0, targetPlace: places.1,
            goesBothWays: false
        )
    }

    private static func wire(_ first: TerminalID, _ second: TerminalID, _ agent: Agent = .codex) -> Wire {
        Wire(
            id: UUID(), first: WireEnd(terminal: first, agent: .claudeCode), second: WireEnd(terminal: second, agent: agent),
            firstAsks: true, secondAsks: true
        )
    }

    @Test func `the conversation says who, when and what came of it`() {
        let claude = TerminalID(UUID()), codex = TerminalID(UUID())
        func messages(_ state: AgentQuestion.State, _ access: WireState.Access = .open) -> [WireMessage] {
            WireMessage.all(
                in: WireState(wire: Self.wire(claude, codex), access: access, questions: [.sample(claude, state)]),
                route: Self.route()
            )
        }
        let waiting = messages(.waiting(.busy))
        #expect(waiting.map(\.sender) == ["Claude Code"] && waiting[0].time == "14:35" && waiting[0].text == question)
        #expect(waiting[0].canCancel)
        for (state, note, tone) in [
            (.waiting(.busy), "Esperando. O Codex está ocupado.", .neutral),
            (.waiting(.notListening), "Esperando. O Codex ainda não tem uma conversa. Envie algo no terminal dele para começar.", .neutral),
            (.waiting(.paused), "Esperando. O cabo está em pausa.", .neutral),
            (
                .waiting(.openElsewhere),
                "Esperando. A conversa do Codex também está aberta em outro terminal. Feche uma delas para ele receber.", .neutral
            ),
            (.delivered, "Entregue às 14:36. Esperando a resposta.", .neutral),
            (.unanswered(.timedOut), "Entregue às 14:36. Sem resposta em 30 minutos. Ela ainda pode chegar.", .neutral),
            (.unanswered(.turnEnded), "Entregue às 14:36. O Codex parou sem responder. A resposta ainda pode chegar.", .neutral),
            (.unanswered(.conversationChanged), "Entregue às 14:36. O Codex mudou de conversa sem responder.", .neutral),
            (.unanswered(.notConfirmed), "Não deu para confirmar a entrega. Confira no terminal do Codex.", .failure),
            (.notDelivered(.canceled), "Não entregue. Você cancelou.", .neutral),
            (.notDelivered(.askerGaveUp), "Não entregue. O Claude Code desistiu da pergunta.", .neutral),
            (.notDelivered(.timedOut), "Não entregue. A pergunta esperou 30 minutos na fila.", .failure),
            (.notDelivered(.conversationChanged), "Não entregue. Um dos agentes mudou de conversa.", .failure),
            (.notDelivered(.notAllowed), "Não entregue. O Claude Code não tem mais permissão para perguntar.", .failure),
            (.notDelivered(.refused), "Não entregue. O Codex recusou a pergunta. Confira se ele está atualizado.", .failure),
            (.unanswered(.cut), "Entregue às 14:36. Sem resposta.", .neutral),
            (.notDelivered(.receiverGone), "Não entregue. O Codex foi fechado antes da entrega.", .failure),
            (.notDelivered(.askerGone), "Não entregue. O Claude Code foi fechado antes da entrega.", .failure),
            (.notDelivered(.groupOver), "Não entregue. O grupo foi desfeito antes da entrega.", .failure),
            (.notDelivered(.wouldGoAround), "Não entregue. O Codex já espera uma resposta que depende do Claude Code.", .failure),
            (.notDelivered(.queueFull), "Não entregue. O Codex já tem muitas perguntas na fila.", .failure),
        ] as [(AgentQuestion.State, String, WireMessage.Tone)] {
            let message = messages(state)[0]
            #expect(message.note == note && message.tone == tone)
        }
        let late = messages(.answered("Sim.", at: AgentQuestion.at(15, 12), isLate: true))
        #expect(late.map(\.sender) == ["Claude Code", "Codex"] && late[1].time == "15:12")
        #expect(late.map(\.note) == [nil, "Chegou depois de 30 minutos. Peça ao Claude Code para ler a resposta."])
        for (state, left, note) in [
            (.waiting(.busy), codex, "Não entregue. O Codex foi fechado antes da entrega."),
            (.waiting(.busy), claude, "Não entregue. O Claude Code foi fechado antes da entrega."),
            (.waiting(.busy), nil, "Não entregue. Um dos agentes mudou ou foi fechado."),
            (.delivered, nil, "Entregue às 14:36. Um dos agentes mudou ou foi fechado antes da resposta."),
            (.delivered, codex, "Entregue às 14:36. O Codex foi fechado antes da resposta."),
            (.unanswered(.timedOut), nil, "Entregue às 14:36. Um dos agentes mudou ou foi fechado antes da resposta."),
            (.unanswered(.timedOut), codex, "Entregue às 14:36. O Codex foi fechado antes da resposta."),
            (.unanswered(.turnEnded), nil, "Entregue às 14:36. Um dos agentes mudou ou foi fechado antes da resposta."),
            (.unanswered(.turnEnded), claude, "Entregue às 14:36. O Claude Code foi fechado antes da resposta."),
        ] as [(AgentQuestion.State, TerminalID?, String)] {
            let message = messages(state, .over(left: left))[0]
            #expect(message.note == note && message.tone == .failure && !message.canCancel)
        }
        // The answer went with the wire, and nobody can read it anymore.
        for access in [.over(left: nil), .over(left: codex)] as [WireState.Access] {
            #expect(messages(.answered("Sim.", at: AgentQuestion.at(15, 12), isLate: true), access).map(\.note) == [nil, nil])
        }
        #expect(messages(.answered("Sim.", at: AgentQuestion.at(15, 12), isLate: true), .paused).last?.note != nil)
        #expect(messages(.unanswered(.conversationChanged), .over(left: codex))[0].note
            == "Entregue às 14:36. O Codex mudou de conversa sem responder.")
    }

    @Test func `a claude code that ended no turn yet says when it gets the question`() {
        let claude = TerminalID(UUID()), other = TerminalID(UUID())
        let state = WireState(wire: Self.wire(claude, other), questions: [.sample(other, .waiting(.notListening))])
        #expect(WireMessage.all(in: state, route: Self.route()).map(\.note)
            == ["Esperando. Envie algo no terminal do Claude Code. Com o auxiliar do Nexo, ele recebe a pergunta ao terminar de responder."])
    }

    @Test func `with the same agent on both sides, the branch says which one is which`() {
        let name = Agent.claudeCode.displayName
        let apart = Self.route(name, name, ("feat/filtros", "fix/timeout")), together = Self.route(name, name)
        #expect(apart.sourceAsks == "Claude Code de feat/filtros pode perguntar, e o de fix/timeout responde.")
        #expect(apart.targetAsks == "O de fix/timeout também pode perguntar")
        // Only there. The line of the project, and its tip, have the whole name.
        let long = Self.route(name, name, ("feat/filtros-da-tela-inicial-do-app", "fix/tempo-limite-do-servidor"))
        #expect(long.sourceAsks
            == "Claude Code de feat/filtros-d…nicial-do-app pode perguntar, e o de fix/tempo-limite-do-servidor responde.")
        #expect(long.targetAsks == "O de fix/tempo-limite-do-servidor também pode perguntar")
        #expect(long.place == "app-pedidos / feat/filtros-da-tela-inicial-do-app → fix/tempo-limite-do-servidor")
        let back = Self.route(name, name, ("fix/timeout", "feat/filtros-da-tela-inicial-do-app"))
        #expect(back.targetAsks == "O de feat/filtros-d…nicial-do-app também pode perguntar")
        #expect(back.targetName.alone == "Claude Code de feat/filtros-da-tela-inicial-do-app")
        #expect(together.sourceAsks == "Claude Code pode perguntar, e o outro responde.")
        #expect(together.targetAsks == "O outro também pode perguntar")
        // In a short panel, whatever the branches are.
        let model = WirePanelModel(theme: .light, route: long, page: .form(WireForm(isOnCanvas: true, canGoBothWays: true))) { _ in }
        #expect(model.wording == long)
        model.isShort = true
        #expect(model.wording.sourceAsks == together.sourceAsks && model.wording.targetAsks == together.targetAsks)
        #expect(model.route.place == long.place)
        #expect(apart.targetName.alone == "Claude Code de fix/timeout" && together.targetName.alone == "O outro Claude Code")
        #expect(together.ready == "Conectados. Peça ao Claude Code para falar com o outro Claude Code.")
        #expect(together.paused == "10 mensagens sem você. O cabo entre os dois Claude Code está em pausa.")
    }

    @Test func `what an agent wrote keeps its lines and nothing that hides or turns the text`() {
        #expect(WireText.clean("um\r\n\u{1B}[31mdois\u{202E}\n\n\ttrês\u{7}\n") == "um\n[31mdois\n\n    três")
    }

    @Test func `the place has the project, and both branches when they are not the same`() {
        func state(_ branch: String?) -> TerminalState {
            TerminalState(
                id: TerminalID(UUID()), project: UUID(), pid: 1, folder: "/tmp/sample-user/app/filtros", branch: branch,
                shell: "zsh", agent: .codex, program: "Codex", grid: Grid(columns: 80, rows: 24)
            )
        }
        func place(_ a: String?, _ b: String?) -> String {
            let places = [a, b].map { WireText.place(of: state($0), home: "/tmp/sample-user") }
            return Self.route("Claude Code", "Codex", (places[0], places[1])).place
        }
        #expect(place("feat/filtros", "feat/filtros") == "app-pedidos / feat/filtros")
        #expect(place("feat/filtros", "fix/timeout") == "app-pedidos / feat/filtros → fix/timeout")
        #expect(place(nil, nil) == "app-pedidos / filtros")
    }

    @Test func `with long branches the arrow stays, and each one is cut in its own middle`() throws {
        let look = Metrics.WirePanel.regular, font = look.placeFont, width = look.room
        func measure(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
        func parts(_ a: String, _ b: String) throws -> (String, String) {
            let text = Self.route("Claude Code", "Codex", (a, b)).fittedPlace(within: width, font), start = "app-pedidos / "
            #expect(measure(text) <= width && text.hasPrefix(start))
            let parts = text.dropFirst(start.count).components(separatedBy: " → ")
            try #require(parts.count == 2)
            return (parts[0], parts[1])
        }
        let long = ("feat/filtros-da-tela-inicial", "fix/tempo-limite-do-servidor")
        try #require(long.0.count == 28 && long.1.count == 28)
        let both = try parts(long.0, long.1)
        for (cut, whole) in [(both.0, long.0), (both.1, long.1)] {
            let halves = cut.components(separatedBy: "…")
            try #require(halves.count == 2)
            #expect(whole.hasPrefix(halves[0]) && whole.hasSuffix(halves[1]) && halves.allSatisfy { $0.count > 5 })
        }
        // Up to a letter or two.
        #expect(abs(measure(both.0) - measure(both.1)) < 24)
        // A short one is whole, and leaves the rest to the other.
        let longer = long.1 + "-de-pedidos-antigos", first = try parts("main", longer), second = try parts(longer, "main")
        #expect(first.0 == "main" && second.1 == "main" && first.1 == second.0 && first.1.contains("…"))
        #expect(measure(first.1) > measure(both.1))
        let short = try parts("feat/filtros", "fix/timeout")
        #expect(short.0 == "feat/filtros" && short.1 == "fix/timeout")
    }
}
