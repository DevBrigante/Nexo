import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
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
        wires.roles = [claude.id: .asksAndAnswers, codex.id: .asksAndAnswers]
        scene.controller.environment.wires = wires
        scene.controller.wires.start()
    }

    var canvas: CanvasView { scene.canvas }
    var model: WirePanelModel? { canvas.wirePanel?.model }
    var title: String? { model?.page.title }
    var saved: [CanvasWire] { if case .current(let document) = scene.layoutFile.read() { document.wires } else { [] } }
    var form: WireForm? { if case .form(let form) = model?.page { form } else { nil } }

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
        try #require(await waitUntil { canvas.wireViews.first?.display.isActive == true && canvas.wirePanel == nil })
        return try #require(saved.first).id
    }

    /// Clicks the sign in the middle.
    func open() throws {
        let middle = try #require(canvas.wireViews.first?.path).middle
        scene.click(at: scene.shown(middle.x, middle.y))
    }

    func answer(_ button: Int) throws { scene.click(try #require(canvas.dialog).buttons[button]) }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WireScreensTests {
    /// What the app does until something carries the questions.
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
        #expect(again.canvas.wiring.overlay.port == nil)
        #expect(NexoApp.menu().item(withTitle: "Terminal")?.submenu?.item(withTitle: "Conectar a outro terminal…") == nil)
        let frame = try #require(again.canvas.frameViews.first)
        again.dragAndDrop(again.header(frame), by: 0, 40, .command)
        #expect(await waitUntil {
            guard case .current(let saved) = again.layoutFile.read() else { return false }
            return saved.nodes.first?.frame.minY == 142 && saved.wires.map(\.id) == [wire.id]
        })
    }

    @Test func `nothing passes nor stays before the person confirms`() async throws {
        let pair = try await Pair(), scene = pair.scene
        pair.pull(to: scene.shown(850, 300))
        #expect(pair.title == "Conectar terminais" && pair.form?.mayAsk == true && pair.form?.goesBothWays == false)
        #expect(pair.model?.route.source == "Claude Code" && pair.model?.route.target == "Codex")
        // The wire shows while they decide, without permission.
        #expect(pair.canvas.wireViews.map(\.display.isActive) == [false] && pair.saved.isEmpty)
        // A Return that was for the terminal confirms nothing.
        scene.key("\r", code: 36)
        #expect(pair.wires.permissions.isEmpty)
        scene.esc()
        #expect(pair.model == nil && pair.canvas.wireViews.isEmpty && pair.saved.isEmpty)
        pair.pull(to: scene.shown(850, 300))
        scene.click(at: scene.shown(300, 600))
        #expect(pair.model == nil && pair.canvas.wireViews.isEmpty)
        // To the empty canvas.
        pair.pull(to: scene.shown(580, 600))
        #expect(pair.model == nil && scene.notice == nil)
        #expect(pair.wires.permissions.isEmpty)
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
        #expect(await waitUntil { pair.canvas.wireViews.first?.display.isActive == true })
        let permission = try #require(pair.wires.permissions.first)
        #expect(pair.wires.permissions.count == 1 && permission.goesBothWays)
        #expect(permission.source == pair.claude.id && permission.target == pair.codex.id)
        #expect(permission.sourceAgent == .claudeCode && permission.targetAgent == .codex)
        #expect(pair.model == nil && pair.saved.map(\.id) == [permission.wire] && pair.saved.first?.goesBothWays == true)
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
        #expect(await waitUntil { pair.wires.disconnected == pair.wires.permissions.map(\.wire) })
        #expect(pair.saved.isEmpty && pair.canvas.wireViews.isEmpty)
    }

    @Test func `a refusal and a service that does not answer leave no wire`() async throws {
        let pair = try await Pair()
        pair.wires.answer = .refused
        pair.pull(to: pair.scene.shown(850, 300))
        try pair.act(.connect)
        try #require(await waitUntil { pair.title == "Permissão negada" })
        try pair.act(.review)
        #expect(pair.title == "Conectar terminais")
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
        #expect(pair.model == nil && pair.wires.permissions.isEmpty)

        let other = try await Pair([.claudeCode, .antigravity])
        other.wires.roles[other.codex.id] = .onlyAsks
        other.wires.onChange?()
        other.pull(to: other.scene.shown(850, 300))
        #expect(other.scene.notice == "O Antigravity não recebe perguntas pelo cabo." && other.canvas.notice?.button == nil)
    }

    @Test func `a second wire for the same two shows the one there is`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        pair.pull(to: pair.scene.shown(850, 300))
        #expect(pair.scene.notice == "Claude Code e Codex já estão conectados.")
        let notice = try #require(pair.canvas.notice)
        #expect(abs(notice.frame.width - 490) <= 2)
        pair.scene.click(try #require(notice.button))
        #expect(pair.title == "Conversa" && pair.saved.count == 1 && pair.wires.permissions.count == 1)
    }

    @Test func `the panel goes along with the question, and the conversation has all of it`() async throws {
        let pair = try await Pair(), wire = try await pair.connect(), id = UUID(), asker = pair.claude.id
        func change(_ progress: WireQuestion.Progress) { pair.wires.change(wire, [.sample(asker, progress, id: id)]) }
        // Nothing comes over what the person does.
        change(.waiting)
        #expect(pair.model == nil && pair.canvas.dialog == nil)
        try pair.open()
        #expect(pair.title == "Pedido na fila")
        change(.delivered(at: WireQuestion.at(14, 36)))
        #expect(pair.title == "Entrega confirmada")
        change(.answering("O botão", deliveredAt: WireQuestion.at(14, 36)))
        #expect(pair.title == "Resposta em andamento")
        change(.unconfirmed)
        #expect(pair.title == "Entrega incerta")
        let missing = WireFile(name: "src/Router.tsx", line: 71, path: nil), there = WireFile(name: "a.ts", path: "/x/a.ts")
        change(.answered(WireReply(text: "Preserva.", at: WireQuestion.at(14, 38), files: [missing, there])))
        #expect(pair.title == "Conversa")
        #expect(pair.model?.focusOrder == [.open(missing), .open(there), .disconnect, .close])
        try pair.act(.open(there))
        #expect(pair.scene.revealedFolders == ["/x/a.ts"])
        try pair.act(.open(missing))
        #expect(pair.title == "Referência indisponível")
        pair.wires.onChange?()
        #expect(pair.title == "Referência indisponível")
        try pair.act(.showConversation)
        #expect(pair.title == "Conversa")
    }

    @Test func `what went wrong is told once, when the person opens the wire`() async throws {
        let pair = try await Pair(), wire = try await pair.connect(), id = UUID()
        func change(_ progress: WireQuestion.Progress) { pair.wires.change(wire, [.sample(pair.claude.id, progress, id: id)]) }
        change(.unanswered(deliveredAt: WireQuestion.at(14, 36)))
        #expect(pair.canvas.dialog == nil)
        try pair.open()
        #expect(pair.canvas.dialog?.title.text == "Sem resposta do Codex")
        #expect(pair.canvas.dialog?.card.frame == CGRect(x: 341, y: 253, width: 438, height: 260))
        try pair.answer(0)
        #expect(pair.title == "Conversa")
        pair.scene.esc()
        try pair.open()
        #expect(pair.title == "Conversa")
        pair.scene.esc()
        // The answer may still come.
        change(.answered(WireReply(text: "Preserva.", at: WireQuestion.at(15, 20), isLate: true)))
        try pair.open()
        #expect(pair.title == "Resposta após o prazo")
        pair.scene.esc()
        change(.notDelivered(.targetClosed))
        try pair.open()
        #expect(pair.canvas.dialog?.title.text == "Codex está encerrado")
        try pair.answer(1)
        #expect(pair.codex.isFocused && pair.model == nil)
        change(.notDelivered(.sourceClosed))
        try pair.open()
        #expect(pair.title == "Origem indisponível")
    }

    @Test func `a question that waits can be cancelled, unless it has just gone`() async throws {
        let pair = try await Pair(), wire = try await pair.connect(), first = UUID(), second = UUID(), asker = pair.claude.id
        pair.wires.change(wire, [.sample(asker, .waiting, id: first)])
        try pair.open()
        try pair.act(.cancel(first))
        #expect(await waitUntil { pair.canvas.dialog?.title.text == "Pedido cancelado" })
        try pair.answer(1)
        #expect(pair.claude.isFocused && pair.wires.cancelled == [first])
        pair.wires.cancellation = .tooLate
        pair.wires.change(wire, [.sample(asker, .waiting, id: second)])
        try pair.open()
        try pair.act(.cancel(second))
        #expect(await waitUntil { pair.title == "Cancelamento após entrega" })
    }

    @Test func `disconnecting asks first, and the wire may come back without its permission`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        try pair.open()
        try pair.act(.disconnect)
        #expect(pair.canvas.dialog?.title.text == "Desconectar os agentes?" && pair.wires.disconnected.isEmpty)
        try pair.answer(0)
        #expect(pair.title == "Conversa")
        try pair.act(.disconnect)
        try pair.answer(1)
        #expect(await waitUntil { pair.canvas.wireViews.isEmpty })
        #expect(pair.wires.disconnected == [wire] && pair.saved.isEmpty && pair.canvas.frameViews.count == 2)
        let button = try #require(pair.canvas.reconnectButton)
        #expect(button.frame == CGRect(x: 470, y: 724, width: 180, height: 32))
        pair.scene.click(button)
        #expect(pair.canvas.reconnectButton == nil && pair.form?.mayAsk == false && pair.form?.canConnect == false)
        pair.scene.esc()
        #expect(pair.scene.notice == "Os terminais continuam independentes." && pair.canvas.reconnectButton != nil)
        #expect(pair.canvas.wireViews.isEmpty)
        pair.scene.click(at: pair.scene.shown(580, 600))
        #expect(pair.canvas.reconnectButton == nil)
    }

    @Test func `with a question in the queue it says what is lost, and how it ended`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        pair.wires.change(wire, [.sample(pair.claude.id, .waiting)])
        try pair.open()
        try pair.act(.showConversation)
        try pair.act(.disconnect)
        #expect(pair.title == "Revogar com pedido ativo" && pair.wires.disconnected.isEmpty)
        try pair.act(.disconnectAnyway)
        #expect(await waitUntil { pair.title == "Acesso revogado" })
        #expect(pair.saved.isEmpty && pair.canvas.reconnectButton == nil)
        try pair.act(.showCanvas)
        #expect(pair.model == nil && pair.canvas.reconnectButton != nil)
    }

    @Test func `a wire that could not be disconnected stays`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        pair.wires.canDisconnect = false
        try pair.open()
        try pair.act(.disconnect)
        try pair.answer(1)
        #expect(await waitUntil { pair.scene.notice == "Não foi possível desconectar os terminais. Tente de novo." })
        #expect(pair.saved.count == 1 && pair.canvas.wireViews.count == 1 && pair.canvas.reconnectButton == nil)
    }

    @Test func `another agent does not get the permission of the one before it`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        pair.scene.service.shells[1].inForeground = .program(name: "Claude Code", agent: .claudeCode)
        try #require(await waitUntil { pair.codex.state.agent == .claudeCode })
        pair.wires.change(wire, [], access: .agentChanged)
        #expect(pair.canvas.wireViews.map(\.display.isActive) == [false])
        try pair.open()
        #expect(pair.title == "O destino mudou")
        try pair.act(.review)
        #expect(pair.form?.canConnect == false)
        try pair.act(.toggleAsking)
        try pair.act(.connect)
        #expect(await waitUntil { pair.canvas.wireViews.map(\.display.isActive) == [true] })
        #expect(pair.wires.permissions.last?.targetAgent == .claudeCode && pair.saved.map(\.id) == [wire])
    }

    /// What the person was about to allow was for the other one.
    @Test func `the form leaves when the agent does`() async throws {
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
        #expect(pair.canvas.frameViews.count == 1 && pair.canvas.reconnectButton == nil)
    }

    @Test func `after opening again it is there without permission, and can be taken away`() async throws {
        let pair = try await Pair()
        _ = try await pair.connect()
        // The service forgot what the person had allowed.
        pair.wires.states = [:]
        pair.wires.onChange?()
        #expect(pair.canvas.wireViews.map(\.display.isActive) == [false])
        try pair.open()
        #expect(pair.form == WireForm(isAgain: true, isOnCanvas: true, canGoBothWays: true, mayAsk: false))
        #expect(pair.model?.focusOrder == [.toggleAsking, .toggleAnsweringBack, .disconnect, .close])
        try pair.act(.disconnect)
        #expect(await waitUntil { pair.saved.isEmpty && pair.model == nil })
        #expect(pair.canvas.dialog == nil)
    }

    // MARK: As in the design

    @Test func `the panel is in the place of the design, in both themes and in the smallest window`() async throws {
        let pair = try await Pair(), wire = try await pair.connect()
        for (theme, size, frame, primary) in [
            (NSAppearance.Name.aqua, Metrics.window, CGRect(x: 670, y: 70, width: 430, height: 636), CGPoint(x: 870, y: 659)),
            (.darkAqua, Metrics.window, CGRect(x: 670, y: 70, width: 430, height: 636), CGPoint(x: 870, y: 659)),
            (.aqua, Metrics.minWindow, CGRect(x: 190, y: 62, width: 430, height: 352), CGPoint(x: 390, y: 367)),
        ] {
            pair.scene.window.appearance = NSAppearance(named: theme)
            pair.canvas.viewDidChangeEffectiveAppearance()
            pair.scene.window.setContentSize(size)
            pair.wires.change(wire, [.sample(pair.claude.id, .delivered(at: WireQuestion.at(14, 36)))])
            pair.scene.controller.wires.open(wire)
            pair.scene.window.layoutIfNeeded()
            let panel = try #require(pair.canvas.wirePanel), tokens = Tokens.of(theme == .aqua ? .light : .dark)
            #expect(panel.frame == frame, "\(theme.rawValue) \(size)")
            let shot = try pair.scene.screenshot()
            #expect(shot.color(Int(primary.x), Int(primary.y)).isClose(tokens.primaryButtonBackground))
            // The other button, at the left, and the space between them.
            #expect(shot.color(Int(frame.minX) + 34, Int(primary.y)).isClose(tokens.buttonBackground))
            #expect(shot.color(Int(frame.minX) + 175, Int(primary.y)).isClose(tokens.dialogBackground))
            pair.scene.esc()
        }
    }

    @Test func `the button that connects is where the design has it, and gray while nothing is checked`() async throws {
        let pair = try await Pair()
        pair.pull(to: pair.scene.shown(850, 300))
        pair.scene.window.layoutIfNeeded()
        let tokens = Tokens.of(.light)
        #expect(try pair.scene.screenshot().color(920, 658).isClose(tokens.primaryButtonBackground))
        #expect(try pair.scene.screenshot().color(800, 658).isClose(tokens.buttonBackground))
        try pair.act(.toggleAnsweringBack)
        // The box of the other way.
        #expect(await waitUntil {
            let shot = try? pair.scene.screenshot()
            return shot?.has(tokens.primaryButtonBackground, in: CGRect(x: 694, y: 280, width: 20, height: 80)) == true
        })
        pair.scene.esc()
        _ = try await pair.connect()
        pair.wires.states = [:]
        pair.wires.onChange?()
        try pair.open()
        pair.scene.window.layoutIfNeeded()
        #expect(try pair.scene.screenshot().color(920, 658).isClose(tokens.frameHeader))
    }

    // MARK: Texts

    @Test func `the conversation says who, when and what came of it`() {
        let claude = TerminalID(UUID()), codex = TerminalID(UUID()), delivered = WireQuestion.at(14, 53)
        func messages(_ progress: WireQuestion.Progress) -> [WireMessage] {
            WireMessage.all(
                in: [.sample(claude, progress)], name: { $0 == claude ? "Claude Code" : "Codex" },
                other: { $0 == claude ? codex : claude }
            )
        }
        let waiting = messages(.waiting)
        #expect(waiting.map(\.sender) == ["Claude Code"] && waiting[0].time == "14:35" && waiting[0].text == question)
        #expect(waiting[0].note == "Esperando. O Codex está ocupado." && waiting[0].canCancel)
        #expect(messages(.unanswered(deliveredAt: delivered)).map(\.note) == ["Entregue às 14:53. Sem resposta."])
        let answered = messages(.answered(WireReply(text: "Sim.", at: delivered, isLate: true)))
        #expect(answered.map(\.sender) == ["Claude Code", "Codex"] && answered[1].time == "14:53")
        #expect(answered.map(\.note) == [nil, "Chegou depois do prazo."])
        #expect(messages(.answering("Si", deliveredAt: delivered)).map(\.note) == [nil, "Ainda respondendo."])
        for (reason, note, tone) in [
            (.cancelled, "Você cancelou.", .neutral), (.targetClosed, "O Codex está encerrado.", .failure),
            (.sourceClosed, "O Claude Code deixou de responder.", .failure),
            (.otherConversation, "O Codex mudou de conversa.", .failure),
            (.tooMany, "Foram muitas mensagens seguidas sem você.", .failure),
        ] as [(WireQuestion.Reason, String, WireMessage.Tone)] {
            let message = messages(.notDelivered(reason))[0]
            #expect(message.note == "Não entregue. \(note)" && message.tone == tone && !message.canCancel)
        }
    }

    @Test func `what an agent wrote keeps its lines and nothing that hides or turns the text`() {
        #expect(WireText.clean("um\r\n\u{1B}[31mdois\u{202E}\n\n\ttrês\u{7}\n") == "um\n[31mdois\n\n    três")
        let file = WireFile(name: "src/Router.tsx\u{202E}", line: 71, path: nil)
        #expect(WireText.reference(to: file) == "src/Router.tsx   ·   linha 71")
        #expect(WireText.number(of: .sample(TerminalID(UUID()), .waiting)) == "Pedido  014  ·  14:35")
        #expect(WireText.number(of: .sample(TerminalID(UUID()), .waiting, number: 1200)) == "Pedido  1200  ·  14:35")
        let start = Date(timeIntervalSince1970: 0)
        #expect([42, 59, 60, 185].map { WireText.waited(since: start, now: start.addingTimeInterval($0)) }
            == ["42 s", "59 s", "1 min", "3 min"].map { "Aguardando há \($0)" })
        // The clock of the Mac went back.
        #expect(WireText.waited(since: start, now: start.addingTimeInterval(-5)) == "Aguardando há 0 s")
    }

    @Test func `the place has the project, and both branches when they are not the same`() {
        func state(_ branch: String?) -> TerminalState {
            TerminalState(
                id: TerminalID(UUID()), project: UUID(), pid: 1, folder: "/tmp/sample-user/app/filtros", branch: branch, shell: "zsh",
                agent: .codex, program: "Codex", grid: Grid(columns: 80, rows: 24)
            )
        }
        func place(_ a: String?, _ b: String?) -> String {
            WireText.place(project: "app-pedidos", of: state(a), and: state(b), home: "/tmp/sample-user")
        }
        #expect(place("feat/filtros", "feat/filtros") == "app-pedidos / feat/filtros")
        #expect(place("feat/filtros", "fix/timeout") == "app-pedidos / feat/filtros → fix/timeout")
        #expect(place(nil, nil) == "app-pedidos / filtros")
    }
}
