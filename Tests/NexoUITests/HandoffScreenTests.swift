import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Testing

/// Stands between a window and the service, and says in its name what the agents ask for.
private actor Agents {
    private var near: Channel?
    private(set) var answers: [UUID: Bool] = [:]

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        self.near = near
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .control, let call = try? Message.readCall(frame.body),
                   case .answerHandoff(let id, let allow) = call.request { answers[id] = allow }
                far.send(frame)
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }

    func tell(_ event: Event) throws { near?.send(try Message.encode(event)) }
}

/// What the person sees of an agent that goes on with the work of another one.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct HandoffScreenTests {
    private let agents = Agents()
    private let other = Workspace(id: UUID(), folder: "/private")
    private let title = "Enviar o trabalho ao Codex?"
    private let waiting = "O Codex pediu o trabalho do Claude Code."
    private let toClaude = "O Claude Code pediu o trabalho do Codex."
    private let unknown = "Não deu para saber qual conversa é deste terminal. Nada foi enviado."
    private let wayBack = "Nada foi enviado. Reabra o Antigravity aqui, retome a conversa e peça de novo."

    private func start() async -> Scene {
        let service = TestService(), agents = agents
        let scene = Scene(
            service: service, projects: [Workspace(id: Scene.project, folder: Scene.home), other],
            connect: { try await agents.connect(to: service) }
        )
        await scene.controller.start()
        return scene
    }

    private func question(
        _ terminal: TerminalID = TerminalID(), from: [Agent] = [.claudeCode], to: Agent = .codex, isLong: Bool = false,
        head: HandoffHead? = .branch("feat/filtros"), mayMiss: [Agent] = []
    ) -> HandoffQuestion {
        HandoffQuestion(id: UUID(), terminal: terminal, from: from, to: to, head: head, leftOutBeginning: isLong, mayMiss: mayMiss)
    }

    private func toResume(_ terminal: TerminalID) -> HandoffRefusal {
        HandoffRefusal(terminal: terminal, from: [.antigravity], to: .codex, reason: .toResume)
    }

    /// Comes back when the window knows of it.
    private func ask(_ question: HandoffQuestion, _ scene: Scene) async throws {
        try await agents.tell(.handoffAsked(question))
        try #require(await waitUntil { scene.controller.connection.handoffs.contains(question) })
    }

    // MARK: Texts and measures

    private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 0.5 }

    private struct Design {
        let content: DialogContent
        /// The top of each text below the title in the design, and how many lines it takes there.
        let texts: [(top: CGFloat, lines: Int)]
        let buttonsY: CGFloat
        let buttons: [String]
        let height: CGFloat
    }

    private var designs: [Design] {
        let send = ["Não enviar", "Enviar ao Codex"], copy = ["Fechar", "Copiar comando"]
        return [
            Design(content: .handoff(question()), texts: [(306.5, 2), (349.5, 3), (410, 2), (453, 1)], buttonsY: 494.5, buttons: send, height: 339),
            Design(
                content: .handoff(question(isLong: true)), texts: [(285, 2), (328, 2), (371, 3), (431.5, 2), (474.5, 1)],
                buttonsY: 516, buttons: send, height: 382
            ),
            Design(
                content: .handoff(question(mayMiss: [.codex])), texts: [(276, 2), (319, 3), (379.5, 3), (440, 2), (483, 1)],
                buttonsY: 525, buttons: send, height: 400
            ),
            Design(
                content: .handoff(question(isLong: true, mayMiss: [.codex, .antigravity])),
                texts: [(254.5, 2), (297.5, 2), (340.5, 3), (401, 3), (461.5, 2), (504.5, 1)], buttonsY: 546.5, buttons: send, height: 443
            ),
            Design(content: .codex(.connect), texts: [(304, 2), (347, 1), (377, 2), (420, 3)], buttonsY: 497, buttons: copy, height: 344),
            Design(
                content: .codex(.start(from: .claudeCode)), texts: [(291.5, 2), (334.5, 1), (364.5, 2), (407.5, 1), (433, 3)],
                buttonsY: 509.5, buttons: copy, height: 369
            ),
            Design(
                content: .codex(.recognize(to: .claudeCode)), texts: [(298, 1), (328, 2), (371, 2), (414, 1), (444, 2)],
                buttonsY: 503, buttons: copy, height: 356
            ),
        ]
    }

    @Test(arguments: Theme.allCases)
    func `the questions have the places, the lines and the colors of the design`(theme: Theme) throws {
        let tokens = Tokens.of(theme)
        for design in designs {
            // Changed with the question open.
            let dialog = DialogView(design.content, theme: theme == .light ? .dark : .light) { _ in }
            dialog.apply(theme)
            for size in [Metrics.window, Metrics.minWindow] {
                dialog.frame = CGRect(origin: .zero, size: size)
                dialog.layoutSubtreeIfNeeded()
                let card = dialog.card.frame, name = "\(design.content.title) \(size)"
                #expect(card.size == CGSize(width: 490, height: design.height), "\(name) \(card)")
                #expect(dialog.bounds.contains(card) && isClose(card.midX, size.width / 2) && isClose(card.midY, size.height / 2))
                // The design is of the large window.
                let offset = CGPoint(x: card.minX - 315, y: card.minY - (780 - design.height) / 2)
                #expect(dialog.title.frame.origin == CGPoint(x: 22, y: 18))

                let labels = [dialog.text] + dialog.paragraphs.map { $0.label }
                try #require(labels.count == design.texts.count)
                for (label, expected) in zip(labels, design.texts) {
                    let isCommand = label.font == Fonts.command
                    // The box of the design is taller than the letters of a single line.
                    let top = isCommand ? label.baseline - 13 * (1.25 + 1.02 - 0.3) / 2 : label.frame.minY
                    #expect(isClose(card.minY + top, expected.top + offset.y), "\(name) \(label.text) \(label.frame)")
                    #expect(isClose(card.minX + label.frame.minX, 338 + offset.x))
                    #expect(label.lineCount(forWidth: label.frame.width) == expected.lines, "\(name) \(label.text)")
                    #expect(label.color == (isCommand || label === dialog.text ? tokens.text : tokens.secondary).ns)
                }
                for (label, next) in zip(labels, labels.dropFirst()) { #expect(label.frame.maxY <= next.frame.minY) }

                #expect(dialog.titles == design.buttons)
                #expect(dialog.buttons.map(\.frame.size) == [CGSize(width: 110, height: 32), CGSize(width: 150, height: 32)])
                for (button, x) in zip(dialog.buttons, [508, 630] as [CGFloat]) {
                    #expect(isClose(card.minX + button.frame.minX, x + offset.x))
                    #expect(isClose(card.minY + button.frame.minY, design.buttonsY + offset.y))
                }
            }
        }
    }

    @Test func `the question says who receives, and what goes with it`() {
        let content = DialogContent.handoff(question())
        #expect(content.title == title)
        #expect(content.text == "A conversa com o Claude Code vai para a OpenAI, empresa do Codex.")
        let undone = DialogContent.Paragraph.support(
            "Um trecho desfeito com /rewind também vai, se nenhuma mensagem foi enviada depois."
        )
        func files(_ place: String) -> String {
            "Vão também \(place) e a lista de arquivos alterados, com a indicação dos que estão sem commit. "
                + "Uma senha ou um trecho de arquivo escrito na conversa vai junto."
        }
        let common = [DialogContent.Paragraph.support(files("a branch feat/filtros"))], last = [DialogContent.Paragraph.support("Vale só para este envio.")]
        #expect(content.paragraphs == common + [undone] + last)

        // Codex writes down what was undone.
        let toClaude = DialogContent.handoff(question(from: [.codex], to: .claudeCode))
        #expect(toClaude.text == "A conversa com o Codex vai para a Anthropic, empresa do Claude Code.")
        #expect(toClaude.paragraphs == common + last && toClaude.buttons.last?.title == "Enviar ao Claude Code")

        let long = DialogContent.handoff(question(from: [.codex, .antigravity], to: .antigravity, isLong: true, head: .commit("4c1e9ab")))
        #expect(long.text == "Só a parte mais recente das conversas com o Codex e o Antigravity vai para o Google, empresa do Antigravity.")
        let beginning = DialogContent.Paragraph.support(
            "As conversas são longas, e o começo fica de fora. Se algo de lá importar, conte ao Antigravity depois."
        )
        #expect(long.paragraphs == [beginning, .support(files("o commit 4c1e9ab")), undone] + last)
        let many = DialogContent.handoff(question(from: [.claudeCode, .codex], to: .antigravity, head: nil))
        #expect(many.text == "As conversas com o Claude Code e o Codex vão para o Google, empresa do Antigravity.")
        let secrets = DialogContent.Paragraph.support("Uma senha ou um trecho de arquivo escrito na conversa vai junto.")
        #expect(many.paragraphs == [secrets, undone] + last)
    }

    /// Between the beginning that stays and what else goes.
    @Test func `the question says of which agents there may be another conversation that stays`() {
        let cases: [([Agent], String, Agent, String)] = [
            ([.codex], "do Codex", .claudeCode, "Claude Code"), ([.antigravity], "do Antigravity", .codex, "Codex"),
            ([.codex, .antigravity], "do Codex ou do Antigravity", .claudeCode, "Claude Code"),
        ]
        for (missed, owners, agent, name) in cases {
            let text = "Pode haver outra conversa \(owners) desta pasta, do mesmo período, que fica de fora. "
                + "Se ela for deste terminal, conte ao \(name) o que importar."
            for isLong in [false, true] {
                let without = DialogContent.handoff(question(from: [.codex], to: agent, isLong: isLong))
                let content = DialogContent.handoff(question(from: [.codex], to: agent, isLong: isLong, mayMiss: missed))
                var expected = without.paragraphs
                expected.insert(.support(text), at: isLong ? 1 : 0)
                #expect(content.paragraphs == expected && content.text == without.text)
                let dialog = DialogView(content, theme: .light) { _ in }
                let label = dialog.paragraphs[isLong ? 1 : 0].label
                #expect(label.accessibilityValue() as? String == text)
            }
        }
    }

    @Test func `a long branch loses its middle on the screen, and VoiceOver reads all of it`() {
        let name = "feat/" + String(repeating: "a", count: 40) + "\u{202E}\n-fim", whole = "feat/" + String(repeating: "a", count: 40) + "-fim"
        let dialog = DialogView(.handoff(question(isLong: true, head: .branch(name))), theme: .light) { _ in }
        let label = dialog.paragraphs[1].label, shown = truncateMiddle(whole, to: Metrics.Dialog.branchLetters)
        #expect(shown.contains("…") && label.text.replacing("\u{FEFF}", with: "").hasPrefix("Vão também a branch \(shown) e a lista"))
        #expect((label.accessibilityValue() as? String)?.hasPrefix("Vão também a branch \(whole) e a lista") == true)
    }

    @Test func `every agent fits in the smallest window, and an option is never cut in two`() {
        let all: [Agent] = [.claudeCode, .codex, .antigravity], long = HandoffHead.branch(String(repeating: "m", count: 200))
        for agent in all {
            let questions = [[], [.codex], [.codex, .antigravity]].map { (mayMiss: [Agent]) in
                DialogContent.handoff(question(from: all, to: agent, isLong: true, head: long, mayMiss: mayMiss))
            }
            for content in questions + [.codex(.recognize(to: agent))] {
                let dialog = DialogView(content, theme: .light) { _ in }
                dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
                dialog.layoutSubtreeIfNeeded()
                #expect(dialog.bounds.contains(dialog.card.frame), "\(content.title) \(dialog.card.frame)")
                for button in dialog.buttons { #expect(button.label.naturalWidth < button.frame.width) }
                let labels = [dialog.title, dialog.text] + dialog.paragraphs.map { $0.label }
                for (label, next) in zip(labels, labels.dropFirst()) { #expect(label.frame.maxY <= next.frame.minY) }
                #expect(labels[labels.count - 1].frame.maxY < dialog.buttons[0].frame.minY)
            }
        }
        let guide = DialogView(.codex(.start(from: .claudeCode)), theme: .light) { _ in }
        let options = guide.paragraphs[3].label
        // VoiceOver gets the text as it is.
        #expect(options.text.contains("-\u{FEFF}-\u{FEFF}profile"))
        #expect((options.accessibilityValue() as? String)?.contains("Com --add-dir, --worktree ou --profile, o Codex") == true)
    }

    @Test(arguments: Theme.allCases)
    func `the notices have the text, the width and the color of the design`(theme: Theme) {
        let terminal = TerminalID(), tokens = Tokens.of(theme)
        func refusal(_ reason: HandoffRefusal.Reason, of agent: Agent = .claudeCode) -> CanvasNotice {
            .handoffRefused(HandoffRefusal(terminal: terminal, from: [agent], to: .codex, reason: reason))
        }
        let both = question(from: [.claudeCode, .codex], to: .antigravity)
        let cases: [(CanvasNotice, String, String?, CGFloat?, ColorValue)] = [
            (.handoffWaiting(question(), project: nil), waiting, "Revisar…", 458, tokens.text),
            (.handoffWaiting(both, project: nil), "O Antigravity pediu o trabalho do Claude Code e do Codex.", "Revisar…", nil, tokens.text),
            (.handoffWaiting(question(), project: "app-pedidos"), "O Codex pediu um trabalho em app-pedidos.", "Revisar…", nil, tokens.text),
            (refusal(.unknown), unknown, nil, 465.7, tokens.warning),
            (refusal(.unreadable), "Não deu para ler a conversa do Claude Code. Nada foi enviado.", nil, nil, tokens.warning),
            (refusal(.shared), "A conversa do Claude Code ficou aberta em dois terminais. Nada foi enviado.", nil, nil, tokens.warning),
            (refusal(.shared, of: .codex), "A conversa do Codex ficou aberta em dois terminais. Nada foi enviado.", nil, nil, tokens.warning),
            (
                refusal(.shared, of: .antigravity), "A conversa do Antigravity ficou aberta em dois terminais. Nada foi enviado.", nil, nil,
                tokens.warning
            ),
            (refusal(.notGathered), "Não deu para reunir o trabalho do Claude Code. Nada foi enviado.", nil, nil, tokens.warning),
            (.handoffRefused(toResume(terminal)), wayBack, "Entendi", nil, tokens.warning),
            (.codexCanContinue(terminal, from: .claudeCode), "O Codex pode continuar o trabalho do Claude Code.", "Ver como…", 534.4, tokens.text),
            (.codexUnknown(terminal, to: .claudeCode), "A conversa do Codex não foi reconhecida. Nada foi enviado.", "Ver como…", 602.8, tokens.warning),
            (.codexUnchecked(terminal, to: .claudeCode), "Esta versão do Codex ainda não foi conferida. Nada foi enviado.", nil, nil, tokens.warning),
            (.commandCopied, "Copiado.", nil, nil, tokens.text),
        ]
        for size in [Metrics.window, Metrics.minWindow] {
            for (notice, text, action, width, color) in cases {
                let view = NoticeView(notice, theme: theme) {}
                view.place(in: CGRect(origin: .zero, size: size))
                view.layoutSubtreeIfNeeded()
                #expect(view.text.text == text && view.button?.label.text == action && view.text.color == color.ns)
                if let width { #expect(abs(view.frame.width - width) <= 2, "\(text) \(view.frame)") }
                #expect(view.frame.height == 46 && view.frame.maxY == size.height - 80 && isClose(view.frame.midX, size.width / 2))
                #expect(view.text.naturalWidth <= view.text.frame.width + 1, "\(text) \(size)")
            }
        }
    }

    @Test func `a long name of a project gives way in the notice, and VoiceOver reads it`() {
        let name = String(repeating: "projeto ", count: 9) + "fim"
        let view = NoticeView(.handoffWaiting(question(), project: name), theme: .light) {}
        view.place(in: CGRect(origin: .zero, size: Metrics.minWindow))
        view.layoutSubtreeIfNeeded()
        #expect(view.text.text.hasPrefix("O Codex pediu um trabalho em projeto") && view.text.text.contains("…"))
        #expect(view.text.naturalWidth <= view.text.frame.width + 1)
        #expect(view.text.accessibilityValue() as? String == "O Codex pediu um trabalho em \(name).")
    }

    // MARK: The question

    enum Answer: CaseIterable { case button, esc, close, send }

    @Test(arguments: Answer.allCases)
    func `the question starts at the answer that sends nothing, and gives the keyboard back`(answer: Answer) async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        try #require(frameView.isFocused)
        try await ask(question, scene)
        let dialog = try await scene.dialog(title)
        #expect(scene.window.firstResponder === dialog.cancelButton && dialog.accessibilityLabel() == title)
        #expect(scene.canvas.notice == nil && scene.canvas.highlightedFrame == nil)
        switch answer {
        case .button: scene.key(" ", code: 49)
        case .esc: scene.esc()
        case .close: scene.click(dialog.closeButton)
        case .send:
            scene.key("\t", code: 48)
            #expect(scene.window.firstResponder === dialog.confirmButton)
            scene.key(" ", code: 49)
        }
        #expect(scene.canvas.dialog == nil && frameView.isFocused)
        #expect(await waitUntil { await agents.answers == [question.id: answer == .send] })
        #expect(scene.service.shells[0].typed.isEmpty && scene.canvas.notice == nil)
    }

    /// macOS asks each view whether it takes the click that brings the window to the front.
    @Test func `the click that brings the window to the front answers no question that sends`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        try await ask(question, scene)
        let dialog = try await scene.dialog(title)
        for button in dialog.buttons { #expect(!button.acceptsFirstMouse(for: nil)) }
        #expect(!dialog.closeButton.acceptsFirstMouse(for: nil))
        // The next click is a click as any other.
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { await agents.answers == [question.id: true] })
        // The other questions stay as they were.
        for content in [DialogContent.codex(.connect), .damagedLayout] {
            let other = DialogView(content, theme: .light) { _ in }
            #expect(other.closeButton.acceptsFirstMouse(for: nil))
            for button in other.buttons { #expect(button.acceptsFirstMouse(for: nil)) }
        }
    }

    @Test func `only a whole click on the button sends`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        try await ask(question, scene)
        let dialog = try await scene.dialog(title), send = scene.center(dialog.confirmButton)
        func event(_ kind: NSEvent.EventType, clicks: Int = 1) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: kind, location: scene.canvas.convert(send, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: scene.window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1
            ))
        }
        // The press was on what was there before the question.
        dialog.confirmButton.mouseUp(with: try event(.leftMouseUp))
        #expect(scene.canvas.dialog === dialog)
        // The second click of a double click whose first one was on something else, also when the canvas lets it through.
        scene.click(at: send, clicks: 2)
        dialog.confirmButton.mouseDown(with: try event(.leftMouseDown, clicks: 2))
        dialog.confirmButton.mouseUp(with: try event(.leftMouseUp, clicks: 2))
        #expect(scene.canvas.dialog === dialog)
        // The question changes with the button pressed.
        let next = self.question(frameView.id, to: .antigravity)
        dialog.confirmButton.mouseDown(with: try event(.leftMouseDown))
        try await agents.tell(.handoffSettled(question.id))
        try await agents.tell(.handoffAsked(next))
        let second = try await scene.dialog("Enviar o trabalho ao Antigravity?")
        dialog.confirmButton.mouseUp(with: try event(.leftMouseUp))
        second.confirmButton.mouseUp(with: try event(.leftMouseUp))
        #expect(scene.canvas.dialog === second)
        #expect(await agents.answers.isEmpty)
        scene.click(second.confirmButton)
        #expect(await waitUntil { await agents.answers == [next.id: true] })
    }

    @Test func `a press ends when its button leaves the window, also if it comes back`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let button = ActionButton("Enviar", style: .normal, theme: .light)
        var clicks = 0
        button.onClick = { clicks += 1 }
        button.frame = CGRect(x: 300, y: 300, width: 100, height: 30)
        scene.canvas.addSubview(button)
        func event(_ kind: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: kind, location: button.convert(CGPoint(x: 50, y: 15), to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: scene.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        let down = try event(.leftMouseDown), up = try event(.leftMouseUp)
        button.mouseDown(with: down)
        button.removeFromSuperview()
        scene.canvas.addSubview(button)
        button.mouseUp(with: up)
        #expect(clicks == 0)
        button.mouseDown(with: down)
        button.mouseUp(with: up)
        #expect(clicks == 1)
        button.removeFromSuperview()
    }

    @Test func `a question that already left does not answer the next one`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let questions = scene.controller.questions
        var ofFirst: [Int?] = [], ofSecond: [Int?] = []
        questions.show(.damagedLayout) { ofFirst.append($0) }
        let first = try #require(scene.canvas.dialog)
        questions.show(.codex(.connect)) { ofSecond.append($0) }
        let second = try #require(scene.canvas.dialog)
        try #require(first !== second)
        for button in first.buttons {
            #expect(!button.accessibilityPerformPress())
            button.onClick?()
        }
        first.closeButton.onClick?()
        #expect(scene.canvas.dialog === second && ofFirst == [nil] && ofSecond.isEmpty)
        #expect(second.cancelButton.accessibilityPerformPress())
        #expect(scene.canvas.dialog == nil && ofFirst == [nil] && ofSecond == [0])
    }

    @Test func `no key but Space alone presses the button, and only when it goes down`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        scene.clipboard.text = "ls"
        try await ask(question, scene)
        let dialog = try await scene.dialog(title)
        scene.key("\t", code: 48)
        try #require(scene.window.firstResponder === dialog.confirmButton)
        for modifiers in [.control, .option, .command, [.control, .shift]] as [NSEvent.ModifierFlags] {
            scene.key(" ", modifiers, code: 49)
        }
        scene.key(" ", code: 49, isRepeat: true)
        scene.key("\r", code: 36)
        scene.key("\u{03}", code: 76)
        scene.key("v", .command, code: 9)
        scene.key("a")
        #expect(scene.canvas.dialog === dialog && scene.window.firstResponder === dialog.confirmButton)
        #expect(await agents.answers.isEmpty)
        scene.key(" ", code: 49)
        #expect(await waitUntil { await agents.answers == [question.id: true] })
        #expect(frameView.isFocused && scene.service.shells[0].typed.isEmpty)
    }

    @Test(arguments: [true, false])
    func `leaving the app with the question open sends nothing, and staying brings it back`(stays: Bool) async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        try await ask(question, scene)
        _ = try await scene.dialog(title)
        let quitting = scene.startQuitting(), leaving = try await scene.dialog("Encerrar o Nexo?")
        scene.click(leaving.buttons[stays ? 0 : 1])
        #expect(await quitting.value == !stays)
        #expect(await agents.answers.isEmpty)
        guard stays else {
            #expect(scene.canvas.dialog == nil)
            return
        }
        scene.click(try await scene.dialog(title).cancelButton)
        #expect(await waitUntil { await agents.answers == [question.id: false] })
        #expect(frameView.isFocused)
    }

    @Test func `an agent of another terminal waits in a notice, which goes to it`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let a = try await scene.open(at: 30, 83), b = try await scene.open(at: 430, 383)
        try #require(b.isFocused)
        // Out of sight, and of the reach of the keyboard.
        scene.scroll(-3000, 0)
        try #require(!scene.canvas.bounds.intersects(scene.shownFrame(a)))
        let camera = scene.canvas.camera, first = question(b.id), second = question(a.id, from: [.codex], to: .claudeCode)
        try await ask(first, scene)
        try await ask(second, scene)
        scene.click(try await scene.dialog(title).confirmButton)
        let notice = try await scene.notice(toClaude)
        #expect(scene.canvas.dialog == nil && b.isFocused && scene.canvas.camera == camera)

        let told = scene.announcements.count
        scene.click(try #require(notice.button))
        let dialog = try await scene.dialog("Enviar o trabalho ao Claude Code?")
        // VoiceOver goes to the question, and nothing is said over it.
        #expect(!scene.announcements.dropFirst(told).contains(a.spokenName))
        #expect(scene.canvas.bounds.contains(scene.shownFrame(a)) && scene.canvas.notice == nil)
        scene.click(dialog.cancelButton)
        #expect(await waitUntil { await agents.answers == [first.id: true, second.id: false] })
        #expect(scene.canvas.dialog == nil && a.isFocused)
    }

    @Test func `the terminal in use counts when the canvas is free, and not when the agent asked`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let a = try await scene.open(at: 30, 83), b = try await scene.open(at: 430, 383)
        // Halfway through a drawing, which a question would cancel.
        scene.pickTool()
        try #require(scene.canvas.isToolActive)
        try await ask(question(b.id), scene)
        scene.controller.handoffs.resume()
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        a.takeKeyboard()
        scene.pickTool()
        _ = try await scene.notice(waiting)
        #expect(scene.canvas.dialog == nil && a.isFocused)
    }

    enum Elsewhere: CaseIterable { case canvas, search, projects, connections }

    /// Over a panel, the first click only closes it, as with any other notice. VoiceOver goes straight to the question.
    @Test(arguments: Elsewhere.allCases, [false, true])
    func `without a terminal in use it is a notice, also after one is`(place: Elsewhere, byVoiceOver: Bool) async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        switch place {
        case .canvas: scene.window.returnFocusToCanvas(nil)
        case .search: try #require(scene.controller.openSearchPanel())
        case .projects: try #require(scene.controller.openPanel())
        case .connections:
            scene.controller.environment.agentCLIRunner = AgentConnectionScreensTests.ScriptedRunner()
            try #require(scene.controller.openAgentConnectionPanel())
        }
        try #require(!frameView.isFocused)
        try await ask(question, scene)
        let notice = try await scene.notice(waiting)
        #expect(scene.canvas.dialog == nil && !frameView.isFocused)
        if place == .canvas {
            scene.click(frameView.surface)
            try #require(frameView.isFocused)
            scene.controller.handoffs.resume()
            #expect(scene.canvas.dialog == nil && scene.canvas.notice === notice)
        } else {
            scene.controller.handoffs.resume()
            #expect(scene.canvas.dialog == nil && scene.canvas.hasCard)
        }
        if byVoiceOver {
            let button = try #require(scene.canvas.notice?.button)
            #expect(button.accessibilityPerformPress())
        } else {
            if place != .canvas {
                scene.click(try #require(scene.canvas.notice?.button))
                #expect(!scene.canvas.hasCard && scene.canvas.dialog == nil)
                #expect(scene.canvas.notice?.notice == notice.notice)
            }
            scene.click(try #require(scene.canvas.notice?.button))
        }
        let dialog = try await scene.dialog(title)
        #expect(scene.canvas.searchPanel == nil && scene.canvas.workspacePanel == nil && scene.canvas.agentConnectionPanel == nil)
        scene.click(dialog.cancelButton)
        #expect(await waitUntil { await agents.answers == [question.id: false] })
        #expect(frameView.isFocused)
    }

    @Test(arguments: [true, false])
    func `the question leaves with who asked it, and the next one waits for the person`(isClosed: Bool) async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let a = try await scene.open(at: 30, 83), b = try await scene.open(at: 430, 383)
        let first = question(b.id), second = question(a.id, from: [.codex], to: .claudeCode)
        try await ask(first, scene)
        try await ask(second, scene)
        _ = try await scene.dialog(title)
        try await agents.tell(isClosed ? .ended(b.id) : .handoffSettled(first.id))
        _ = try await scene.notice(toClaude)
        #expect(scene.canvas.dialog == nil && !a.isFocused)
        try await agents.tell(.handoffSettled(second.id))
        #expect(await waitUntil { scene.canvas.notice == nil })
        #expect(await agents.answers.isEmpty)
    }

    @Test func `the question leaves with the service, and the terminals come back without it`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open()
        try await ask(question(frameView.id), scene)
        _ = try await scene.dialog(title)
        scene.service.crash()
        #expect(await waitUntil { scene.canvas.dialog == nil })
        try #require(await waitUntil { scene.canvas.frameViews.first.map { $0 !== frameView } == true })
        #expect(scene.controller.connection.handoffs.isEmpty && scene.canvas.dialog == nil)
        #expect(await agents.answers.isEmpty)
    }

    @Test func `it does not take the place of another question, and comes after it`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open()
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.window.closeTerminal(nil)
        _ = try await scene.dialog("Fechar este terminal?")
        let question = question(frameView.id)
        try await ask(question, scene)
        #expect(scene.canvas.dialog?.title.text == "Fechar este terminal?")
        scene.esc()
        _ = try await scene.dialog(title)
        scene.esc()
        #expect(await waitUntil { await agents.answers == [question.id: false] })
        #expect(frameView.isFocused)
    }

    // MARK: The notice that waits

    @Test func `whoever is writing gets a notice, and answers when they want to`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        var now = ContinuousClock.now
        scene.controller.questions.now = { now }
        scene.key("a")
        now += .milliseconds(2900)
        try await ask(question, scene)
        let notice = try await scene.notice(waiting)
        #expect(scene.canvas.dialog == nil && frameView.isFocused && scene.announcements.contains(waiting))
        // It does not turn into the question by itself.
        now += .seconds(60)
        scene.controller.handoffs.resume()
        #expect(scene.canvas.dialog == nil && scene.canvas.notice === notice)

        scene.key("b")
        scene.click(try #require(notice.button))
        let dialog = try await scene.dialog(title)
        #expect(scene.canvas.notice == nil && scene.window.firstResponder === dialog.cancelButton)
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { await agents.answers == [question.id: true] })
        #expect(await waitUntil { scene.service.shells[0].typed == "ab" })
    }

    @Test func `the question opens as soon as the pause of who wrote is over`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open()
        var now = ContinuousClock.now
        scene.controller.questions.now = { now }
        scene.key("a")
        now += .seconds(3)
        try await ask(question(frameView.id), scene)
        _ = try await scene.dialog(title)
        #expect(scene.canvas.notice == nil)
    }

    enum Meanwhile: CaseIterable { case nothing, key, click, command, project }

    /// The canvas is still loading when the person asks to see the question.
    @Test(arguments: Meanwhile.allCases)
    func `a question that was asked for only comes later if the person did nothing else`(meanwhile: Meanwhile) async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let a = try await scene.open(at: 30, 83), b = try await scene.open(at: 430, 383), question = question(a.id)
        try #require(b.isFocused)
        try await ask(question, scene)
        _ = try await scene.notice(waiting)
        scene.canvas.show(loading: LoadingView(project: "app", progress: 0.5, theme: .light))
        await scene.controller.handoffs.review(question)
        #expect(scene.canvas.dialog == nil)
        switch meanwhile {
        case .nothing: break
        case .key: scene.key("x")
        case .click: scene.click(at: CGPoint(x: 60, y: 700))
        case .command: scene.window.zoomCanvasIn(nil)
        case .project:
            await scene.controller.enter(other.id)
            await scene.controller.enter(Scene.project)
        }
        scene.canvas.show(loading: nil)
        scene.controller.handoffs.resume()
        if meanwhile == .nothing {
            _ = try await scene.dialog(title)
        } else {
            _ = try await scene.notice(waiting)
            #expect(scene.canvas.dialog == nil)
        }
        #expect(await agents.answers.isEmpty)
    }

    /// As when the person goes on without the terminals, after Nexo closed by itself.
    @Test func `without the terminal on the canvas the notice stays, and no question comes later by surprise`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        try #require(scene.controller.openSearchPanel())
        try await ask(question, scene)
        let notice = try await scene.notice(waiting)
        scene.canvas.frameViews = []
        let button = try #require(notice.button)
        #expect(button.accessibilityPerformPress())
        #expect(scene.canvas.dialog == nil && scene.canvas.notice?.notice == notice.notice && scene.canvas.searchPanel != nil)

        scene.canvas.frameViews = [frameView]
        scene.controller.handoffs.resume()
        #expect(scene.canvas.dialog == nil && scene.canvas.searchPanel != nil)
        // The person asks again.
        let again = try #require(scene.canvas.notice?.button)
        #expect(again.accessibilityPerformPress())
        _ = try await scene.dialog(title)
        #expect(scene.canvas.searchPanel == nil && scene.canvas.notice == nil)
    }

    @Test func `what the person asked to see comes before the others`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let a = try await scene.open(at: 30, 83), b = try await scene.open(at: 430, 383)
        try #require(b.isFocused)
        scene.canvas.show(loading: LoadingView(project: "app", progress: 0.5, theme: .light))
        let first = question(b.id, from: [.codex], to: .claudeCode), wanted = question(a.id)
        try await ask(first, scene)
        try await ask(wanted, scene)
        await scene.controller.handoffs.review(wanted)
        #expect(scene.canvas.dialog == nil)
        scene.canvas.show(loading: nil)
        scene.controller.handoffs.resume()
        scene.click(try await scene.dialog(title).cancelButton)
        #expect(await waitUntil { await agents.answers == [wanted.id: false] })
        _ = try await scene.notice(toClaude)
    }

    @Test func `with a question open nobody hears of another project before it ends`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        await scene.controller.enter(other.id)
        scene.controller.handoffs.show(.connect)
        let guide = try await scene.dialog("Este Codex não está ligado ao Nexo")
        let text = "O Codex pediu um trabalho em \(Workspace(id: Scene.project, folder: Scene.home).name)."
        try await ask(question, scene)
        scene.controller.handoffs.resume()
        #expect(scene.canvas.dialog === guide && scene.canvas.notice == nil && !scene.announcements.contains(text))
        scene.esc()
        _ = try await scene.notice(text)
        #expect(scene.canvas.dialog == nil && scene.announcements.contains(text))
    }

    @Test func `the notice leaves with who asked`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        scene.key("a")
        let now = ContinuousClock.now
        scene.controller.questions.now = { now }
        scene.controller.questions.edited()
        try await ask(question, scene)
        _ = try await scene.notice(waiting)
        try await agents.tell(.handoffSettled(question.id))
        #expect(await waitUntil { scene.canvas.notice == nil })
        #expect(scene.canvas.dialog == nil)
    }

    @Test func `an agent of another project waits in a notice, which goes to it`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        await scene.controller.enter(other.id)
        try #require(scene.controller.document.id == other.id)
        try await ask(question, scene)
        let name = Workspace(id: Scene.project, folder: Scene.home).name
        let notice = try await scene.notice("O Codex pediu um trabalho em \(name).")
        #expect(scene.canvas.dialog == nil && scene.controller.document.id == other.id)
        scene.click(try #require(notice.button))
        scene.click(try await scene.dialog(title).cancelButton)
        #expect(scene.controller.document.id == Scene.project && scene.canvas.notice == nil)
        #expect(scene.canvas.frameView(frameView.id)?.isFocused == true)
    }

    @Test func `the notice says which project, and stops when the person is there`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        scene.window.returnFocusToCanvas(nil)
        try await ask(question, scene)
        _ = try await scene.notice(waiting)
        await scene.controller.enter(other.id)
        _ = try await scene.notice("O Codex pediu um trabalho em \(Workspace(id: Scene.project, folder: Scene.home).name).")
        await scene.controller.enter(Scene.project)
        _ = try await scene.notice(waiting)
        #expect(scene.canvas.dialog == nil && scene.announcements.filter { $0 == waiting }.count == 1)
    }

    @Test func `on the welcome screen nobody hears of it, and it waits for a project`() async throws {
        let first = await start(), service = first.service, agents = agents
        let frameView = try await first.open(), question = question(frameView.id)
        first.controller.shutDown()
        let gone = Workspace(id: UUID(), folder: "/private/none-\(UUID().uuidString)")
        try first.listFile.write(WorkspaceList([gone, Workspace(id: Scene.project, folder: Scene.home), other]))
        let scene = await first.reopen(connect: { try await agents.connect(to: service) })
        defer { scene.controller.shutDown() }
        try #require(await waitUntil { scene.canvas.welcomeView != nil && scene.canvas.dialog != nil })
        scene.esc()
        try await ask(question, scene)
        scene.controller.handoffs.resume()
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        await scene.controller.enter(other.id)
        _ = try await scene.notice("O Codex pediu um trabalho em \(Workspace(id: Scene.project, folder: Scene.home).name).")
        #expect(scene.canvas.dialog == nil && scene.controller.document.id == other.id)
    }

    @Test func `a terminal that ends on the way to it leaves no question`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        await scene.controller.enter(other.id)
        try await ask(question, scene)
        try await agents.tell(.ended(frameView.id))
        let review = Task { await scene.controller.handoffs.review(question) }
        #expect(await waitUntil { scene.controller.connection.handoffs.isEmpty })
        await review.value
        scene.controller.handoffs.resume()
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(await agents.answers.isEmpty)
    }

    // MARK: What was refused

    @Test func `a refusal is told once, without the keyboard, and leaves by itself`() async throws {
        let scene = await start(), clock = ManualClock()
        defer { scene.controller.shutDown() }
        scene.controller.environment.noticeClock = clock
        let frameView = try await scene.open()
        let refusal = HandoffRefusal(terminal: frameView.id, from: [.claudeCode], to: .codex, reason: .unknown)
        try await agents.tell(.handoffRefused(refusal))
        #expect(await waitUntil { scene.announcements.contains(unknown) })
        #expect(frameView.isFocused && scene.canvas.dialog == nil)
        try #require(await waitUntil { clock.waits == [.seconds(5)] })
        #expect(scene.canvas.notice?.text.text == unknown)
        clock.advance(by: .seconds(5))
        #expect(await waitUntil { scene.canvas.notice == nil })
        #expect(scene.controller.connection.handoffRefusals[.codex]?.refusal == refusal)
        #expect(scene.announced.filter { $0.text == unknown }.map(\.priority) == [.medium])
    }

    @Test func `refusals behind a question do not make a line of notices`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), question = question(frameView.id)
        try await ask(question, scene)
        _ = try await scene.dialog(title)
        for reason in [HandoffRefusal.Reason.unknown, .unreadable] {
            let refusal = HandoffRefusal(terminal: frameView.id, from: [.claudeCode], to: .antigravity, reason: reason)
            try await agents.tell(.handoffRefused(refusal))
            try #require(await waitUntil { scene.controller.connection.handoffRefusals[.antigravity]?.refusal == refusal })
        }
        #expect(scene.canvas.notice == nil)
        scene.esc()
        _ = try await scene.notice("Não deu para ler a conversa do Claude Code. Nada foi enviado.")
        #expect(!scene.announcements.contains(unknown))
    }

    @Test func `the way back to a conversation stays until the person has read it, and VoiceOver reads all of it`() async throws {
        let scene = await start(), clock = ManualClock()
        defer { scene.controller.shutDown() }
        scene.controller.environment.noticeClock = clock
        let frameView = try await scene.open(), whole = "Não deu para saber qual conversa do Antigravity é deste terminal. " + wayBack
        try await agents.tell(.handoffRefused(toResume(frameView.id)))
        let notice = try await scene.notice(wayBack)
        #expect(notice.toolTip == whole && notice.text.accessibilityValue() as? String == whole)
        #expect(scene.announced.filter { $0.text == whole }.map(\.priority) == [.medium] && !scene.announcements.contains(wayBack))
        #expect(clock.waits.isEmpty && frameView.isFocused)
        scene.click(try #require(notice.button))
        #expect(scene.canvas.notice == nil && scene.canvas.dialog == nil)
        // Only another refusal brings it back.
        scene.controller.handoffs.resume()
        #expect(scene.canvas.notice == nil)
        try await agents.tell(.handoffRefused(toResume(frameView.id)))
        _ = try await scene.notice(wayBack)
    }

    enum Leaving: CaseIterable { case asker, terminal, question }

    @Test(arguments: Leaving.allCases)
    func `the way back leaves with who asked, with the terminal, or once sending works`(how: Leaving) async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open()
        var state = frameView.state
        state.agent = .codex
        try await agents.tell(.changed(state))
        try #require(await waitUntil { scene.controller.connection.terminals.first?.agent == .codex })
        try await agents.tell(.handoffRefused(toResume(frameView.id)))
        _ = try await scene.notice(wayBack)
        switch how {
        case .asker:
            state.agent = nil
            try await agents.tell(.changed(state))
        case .terminal: try await agents.tell(.ended(frameView.id))
        case .question:
            try await ask(question(frameView.id, from: [.antigravity]), scene)
            _ = try await scene.dialog(title)
        }
        #expect(await waitUntil { scene.canvas.notice == nil })
    }

    /// It says "here".
    @Test func `the way back is only seen in the project of its terminal`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open()
        await scene.controller.enter(other.id)
        try await agents.tell(.handoffRefused(toResume(frameView.id)))
        try #require(await waitUntil { scene.controller.connection.handoffRefusals[.codex] != nil })
        #expect(scene.canvas.notice == nil)
        await scene.controller.enter(Scene.project)
        _ = try await scene.notice(wayBack)
        await scene.controller.enter(other.id)
        #expect(scene.canvas.notice == nil)
    }

    // MARK: Codex

    @Test func `the way to open Codex is shown by the notice, and only copied`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), handoffs = scene.controller.handoffs
        handoffs.offerCodex(in: frameView.id, from: .claudeCode)
        let offer = try await scene.notice("O Codex pode continuar o trabalho do Claude Code.")
        scene.click(try #require(offer.button))
        let start = try await scene.dialog("Continuar no Codex")
        #expect(scene.window.firstResponder === start.cancelButton && scene.canvas.notice == nil)
        scene.click(start.confirmButton)
        #expect(scene.clipboard.text == "nexo codex")
        _ = try await scene.notice("Copiado.")

        scene.clipboard.text = nil
        handoffs.codexNotRecognized(in: frameView.id, askedBy: .claudeCode)
        let notice = try await scene.notice("A conversa do Codex não foi reconhecida. Nada foi enviado.")
        scene.click(try #require(notice.button))
        let guide = try await scene.dialog("A conversa do Codex não foi reconhecida")
        #expect(guide.text.text == "Nada foi enviado ao Claude Code.")
        scene.esc()
        #expect(scene.canvas.dialog == nil && scene.clipboard.text == nil)

        handoffs.show(.connect)
        scene.click(try await scene.dialog("Este Codex não está ligado ao Nexo").confirmButton)
        #expect(scene.clipboard.text == "nexo codex resume")
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    /// What it opens says "in the same terminal".
    @Test func `the way to open Codex comes in the project of the terminal it is about`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), handoffs = scene.controller.handoffs
        await scene.controller.enter(other.id)
        handoffs.codexNotRecognized(in: frameView.id, askedBy: .claudeCode, isChecked: false)
        #expect(scene.canvas.notice == nil)
        handoffs.offerCodex(in: frameView.id, from: .claudeCode)
        let offer = try await scene.notice("O Codex pode continuar o trabalho do Claude Code.")
        scene.click(try #require(offer.button))
        _ = try await scene.dialog("Continuar no Codex")
        #expect(scene.controller.document.id == Scene.project && scene.canvas.frameView(frameView.id) != nil)
        scene.esc()
        handoffs.codexNotRecognized(in: frameView.id, askedBy: .claudeCode, isChecked: false)
        _ = try await scene.notice("Esta versão do Codex ainda não foi conferida. Nada foi enviado.")
    }

    @Test func `what the service tells about a Codex becomes its notice`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open()
        try await agents.tell(.codex(.canContinue(frameView.id, from: .claudeCode)))
        _ = try await scene.notice("O Codex pode continuar o trabalho do Claude Code.")
        try await agents.tell(.codex(.notRecognized(frameView.id, askedBy: .claudeCode, isChecked: true)))
        _ = try await scene.notice("A conversa do Codex não foi reconhecida. Nada foi enviado.")
        try await agents.tell(.codex(.notRecognized(frameView.id, askedBy: .antigravity, isChecked: false)))
        #expect(await waitUntil {
            scene.announcements.contains { $0.contains("Esta versão do Codex ainda não foi conferida. Nada foi enviado.") }
        })
    }

    @Test func `the notice about Codex leaves with the terminal, or with who asked`() async throws {
        let scene = await start()
        defer { scene.controller.shutDown() }
        let frameView = try await scene.open(), handoffs = scene.controller.handoffs
        handoffs.offerCodex(in: frameView.id, from: .claudeCode)
        _ = try await scene.notice("O Codex pode continuar o trabalho do Claude Code.")

        // Whoever asked may still not be known there.
        handoffs.codexNotRecognized(in: frameView.id, askedBy: .claudeCode)
        var state = frameView.state
        for agent in [nil, Agent.claudeCode] {
            state.agent = agent
            try await agents.tell(.changed(state))
            try #require(await waitUntil { scene.controller.connection.terminals.first?.agent == agent })
            _ = try await scene.notice("A conversa do Codex não foi reconhecida. Nada foi enviado.")
        }
        state.agent = nil
        try await agents.tell(.changed(state))
        _ = try await scene.notice("O Codex pode continuar o trabalho do Claude Code.")
        try await agents.tell(.ended(frameView.id))
        #expect(await waitUntil { scene.canvas.notice == nil })
    }
}
