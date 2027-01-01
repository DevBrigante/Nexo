import AppKit
import NexoProtocol
@testable import NexoUI
import Testing

/// A chat alone in a window, with whatever it asks for.
@MainActor
private final class ChatStage {
    let window: NSWindow
    let view: ChatView
    let clipboard = FakeClipboard()
    private(set) var actions: [ChatScreenAction] = []
    private(set) var spoken: [String] = []

    init(_ state: ChatViewState, size: CGSize = CGSize(width: 900, height: 700), theme: Theme = .light) {
        Fonts.register()
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true
        )
        window.isReleasedWhenClosed = false
        view = ChatView(state, clipboard: clipboard, theme: theme)
        view.frame = CGRect(origin: .zero, size: size)
        window.contentView = view
        view.onAction = { [weak self] in self?.actions.append($0) }
        view.announce = { [weak self] in self?.spoken.append($0) }
        view.layoutSubtreeIfNeeded()
        view.takeKeyboard()
    }

    var field: ChatFieldTextView { view.composer.text }

    func show(_ change: (inout ChatViewState) -> Void) {
        var state = view.state
        change(&state)
        view.show(state)
        view.layoutSubtreeIfNeeded()
    }

    /// As the keyboard writes it.
    func write(_ text: String) {
        field.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        view.layoutSubtreeIfNeeded()
    }

    /// Straight to whoever has the keyboard: a window that is not in front keeps some of the keys.
    func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = [], code: UInt16 = 0, isRepeat: Bool = false) throws {
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: isRepeat, keyCode: code
        ))
        window.firstResponder?.keyDown(with: event)
        view.layoutSubtreeIfNeeded()
    }

    func enter(_ modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws {
        try press("\r", modifiers, code: 36, isRepeat: isRepeat)
    }
    func escape() throws { try press("\u{1B}", code: 53) }
    func tab() throws { try press("\t", code: 48) }
    func backTab() throws { try press("\u{19}", .shift, code: 48) }
    func arrow(_ key: Int, code: UInt16) throws {
        let letter = try #require(UnicodeScalar(key))
        try press(String(letter), [.function, .numericPad], code: code)
    }

    var sent: [ChatComposerState] {
        actions.compactMap { if case .send(let message, _) = $0 { message } else { nil } }
    }

    func requestRow(_ item: String = "pedido") throws -> ChatQuestionRow {
        try #require(view.list.views.first { $0.key.item == item }?.value as? ChatQuestionRow)
    }

    func button(_ title: String, in view: NSView) throws -> ActionButton {
        try #require(view.subviews.compactMap { $0 as? ActionButton }.first { $0.label.text == title && !$0.isHidden })
    }
}

private func state(_ items: [ChatItem] = [], work: ChatWork = .idle) -> ChatViewState {
    ChatViewState(agent: .claudeCode, place: "app-pedidos · main", items: items, work: work)
}

private let started = Date(timeIntervalSince1970: 1_000)

private func conversation(_ count: Int) -> [ChatItem] {
    (0..<count).map { index in
        let text = "Mensagem \(index) sobre os pedidos do mês."
        return ChatItem(id: "\(index)", body: index.isMultiple(of: 2) ? .person(ChatPersonMessage(text: text)) : .agent(text))
    }
}

private func request(_ lines: Int = 1, state: ChatQuestion.State = .waiting) -> ChatItem {
    let command = (0..<lines).map { ChatQuestion.Line.text("npm run etapa-\($0)") }
    return ChatItem(id: "pedido", body: .request(ChatQuestion(
        id: "r1", agent: .claudeCode, kind: .command, lines: command, place: "~/app-pedidos",
        options: [.init(id: "nao", kind: .refuse), .init(id: "sim", kind: .allowOnce)], state: state
    )))
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ChatFieldTests {
    @Test func `Return sends once, and Shift with Return starts another line`() throws {
        let stage = ChatStage(state())
        stage.write("Olá")
        try stage.enter(.shift)
        stage.write("tudo bem?")
        #expect(stage.sent.isEmpty && stage.field.string == "Olá\ntudo bem?")
        try stage.enter()
        try stage.enter(isRepeat: true)
        try stage.enter()
        #expect(stage.sent.map(\.text) == ["Olá\ntudo bem?"])
        #expect(!stage.view.composer.sendButton.isEnabled)
        // The chat took it, and the field is free again.
        stage.show {
            $0.composer = ChatComposerState()
            $0.composerVersion += 1
        }
        #expect(stage.field.string.isEmpty)
        stage.write("Mais uma")
        try stage.enter()
        #expect(stage.sent.map(\.text).last == "Mais uma" && stage.sent.count == 2)
    }

    @Test func `nothing is sent while the agent works, and what was written stays`() throws {
        let stage = ChatStage(state(work: .working(since: started)))
        stage.write("Depois disso, rode os testes")
        #expect(!stage.view.composer.sendButton.isEnabled)
        try stage.enter()
        #expect(stage.sent.isEmpty && stage.field.string == "Depois disso, rode os testes")
        stage.show { $0.work = .idle }
        #expect(stage.view.composer.sendButton.isEnabled && stage.field.string == "Depois disso, rode os testes")
    }

    @Test func `an empty field sends nothing and has no warning`() throws {
        let stage = ChatStage(state())
        #expect(!stage.view.composer.sendButton.isEnabled)
        let height = stage.view.composer.frame.height
        stage.write("a")
        #expect(stage.view.composer.frame.height == height)
        stage.write("\n\n\n\n\n")
        #expect(stage.view.composer.frame.height > height)
        #expect(stage.view.composer.frame.maxY <= stage.view.bounds.height)
    }

    @Test func `Esc stops only with nothing in the field`() throws {
        let stage = ChatStage(state(work: .working(since: started)))
        stage.write("rascunho")
        try stage.escape()
        #expect(!stage.actions.contains(.stop) && stage.field.string == "rascunho")
        stage.field.selectAll(nil)
        stage.field.delete(nil)
        try stage.escape()
        #expect(stage.actions.last == .stop)
        // With nothing going on there is nothing to stop.
        let idle = ChatStage(state())
        try idle.escape()
        #expect(!idle.actions.contains(.stop))
    }

    @Test func `Esc with a menu or a list open closes only that`() throws {
        let stage = ChatStage(state(work: .working(since: started)))
        stage.view.composer.modelPill.onClick?()
        #expect(stage.view.modelMenu != nil && stage.view.list.isObscured)
        try stage.escape()
        #expect(stage.view.modelMenu == nil && !stage.actions.contains(.stop))
        #expect(stage.window.firstResponder === stage.view.composer.modelPill)
        // Outside the field it only goes back to it.
        try stage.escape()
        #expect(stage.window.firstResponder === stage.field && !stage.actions.contains(.stop))
        stage.write("@")
        #expect(stage.view.composer.session.isOpen)
        try stage.escape()
        #expect(!stage.view.composer.session.isOpen && stage.field.string == "@" && !stage.actions.contains(.stop))
    }

    @Test func `a state with the same version keeps what is being written`() {
        let stage = ChatStage(state())
        stage.write("Quase pronto")
        stage.show {
            $0.items = conversation(2)
            $0.composer.attachments = [ChatAttachedFile(id: "a", name: "tela.png", kind: .image, bytes: 2_048)]
        }
        #expect(stage.field.string == "Quase pronto")
        #expect(stage.view.composer.written.attachments.map(\.name) == ["tela.png"])
        stage.show {
            $0.composer = ChatComposerState(text: "Outra")
            $0.composerVersion += 1
        }
        #expect(stage.field.string == "Outra")
    }

    @Test func `what is pasted comes in as letters`() {
        let stage = ChatStage(state())
        stage.clipboard.text = "<b>oi</b> [a](https://exemplo.com)"
        stage.field.paste(nil)
        #expect(stage.field.string == "<b>oi</b> [a](https://exemplo.com)")
        #expect(stage.view.composer.written.mentions.isEmpty)
        stage.clipboard.text = String(repeating: "a", count: ChatComposerState.textLimit + 1)
        stage.field.paste(nil)
        #expect(stage.actions.contains(.refused(.textTooLong)))
        #expect(stage.field.string.utf8.count < 100)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ChatFieldMentionTests {
    private func found(_ query: String) -> ChatMentionResults {
        ChatMentionResults(
            query: query,
            chats: [ChatMentionCandidate(target: .chat("c1"), name: "Corrigir pedidos", place: "app-pedidos", agent: .codex)],
            files: [ChatMentionCandidate(target: .file("src/Pedidos.tsx"), name: "Pedidos.tsx", place: "src")]
        )
    }

    @Test func `Return inserts the marked one and sends nothing`() throws {
        let stage = ChatStage(state())
        stage.write("Veja @ped")
        let query = try #require(stage.view.composer.session.query)
        #expect(stage.actions.contains(.findMentions(query)) && query.text == "ped")
        stage.show { $0.mentionResults = found("ped") }
        try stage.arrow(NSDownArrowFunctionKey, code: 125)
        try stage.enter()
        #expect(stage.sent.isEmpty && !stage.view.composer.session.isOpen)
        let written = stage.view.composer.written
        #expect(written.text == "Veja  " && written.mentions.map(\.target) == [.file("src/Pedidos.tsx")])
        #expect(written.mentions.first?.offset == 5)
        #expect(stage.actions.contains(.endMentionSearch))
        try stage.enter()
        #expect(stage.sent.first?.mentions.map(\.name) == ["Pedidos.tsx"])
    }

    @Test func `a mention goes away whole and comes back whole`() async throws {
        let stage = ChatStage(state())
        stage.write("@ped")
        stage.show { $0.mentionResults = found("ped") }
        try stage.enter()
        #expect(stage.view.composer.written.mentions.count == 1)
        // What is done in one turn of the loop is undone together.
        let history = try #require(stage.field.undoManager)
        try #require(await waitUntil { history.groupingLevel == 0 })
        // The space, and then the mention.
        stage.field.deleteBackward(nil)
        stage.field.deleteBackward(nil)
        #expect(stage.view.composer.written.mentions.isEmpty && stage.field.string.isEmpty)
        try #require(await waitUntil { history.groupingLevel == 0 })
        history.undo()
        #expect(stage.view.composer.written.mentions.map(\.target) == [.chat("c1")])
    }

    @Test func `only letters go out of the app`() throws {
        let stage = ChatStage(state())
        stage.write("@ped")
        stage.show { $0.mentionResults = found("ped") }
        try stage.enter()
        stage.field.selectAll(nil)
        stage.field.copy(nil)
        let copied = try #require(stage.clipboard.text)
        #expect(copied.contains("Corrigir pedidos") && !copied.unicodeScalars.contains("\u{FFFC}"))
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { all($0) } }

    @Test func `the list and the chip keep the spaces at the ends of a name`() throws {
        let stage = ChatStage(state())
        stage.write("@md")
        let names = [" AGENTS.md", "AGENTS.md"]
        stage.show {
            $0.mentionResults = ChatMentionResults(
                query: "md", files: names.map { ChatMentionCandidate(target: .file($0), name: $0) }
            )
        }
        let tips = all(stage.view).compactMap(\.toolTip).filter { $0.hasSuffix("AGENTS.md") }
        #expect(tips.sorted() == names)
        try stage.enter()
        let storage = try #require(stage.field.textStorage)
        #expect(storage.attribute(.toolTip, at: 0, effectiveRange: nil) as? String == " AGENTS.md")
    }

    @Test func `a pasted mention stays between the same letters`() throws {
        var start = state()
        start.composer = ChatComposerState(
            text: "a\r\nb fim", mentions: [ChatMentionChip(target: .file("x"), name: "x", offset: 3)]
        )
        let stage = ChatStage(start)
        stage.field.selectAll(nil)
        stage.field.copy(nil)
        stage.field.setSelectedRange(NSRange(location: (stage.field.string as NSString).length, length: 0))
        stage.field.paste(nil)
        let written = stage.view.composer.written
        #expect(written.text == "a\r\nb fima\nb fim")
        #expect(written.mentions.map(\.offset) == [3, 10])
    }

    @Test func `the same letters put there again bring no mention`() {
        var start = state()
        start.composer = ChatComposerState(mentions: [ChatMentionChip(target: .file("x"), name: "x", offset: 0)])
        let stage = ChatStage(start)
        stage.field.selectAll(nil)
        stage.field.copy(nil)
        #expect(ChatCopy.mentions(in: stage.clipboard) != nil)
        stage.clipboard.text = stage.clipboard.text
        #expect(ChatCopy.mentions(in: stage.clipboard) == nil)
    }

    @Test func `a click where there is no letter finds no mention`() {
        let piece = ChatTextPiece(clipboard: FakeClipboard())
        #expect(piece.view.mention(at: .zero) == nil)
        piece.text = NSAttributedString(string: "oi")
        _ = piece.height(forWidth: 200)
        #expect(piece.view.mention(at: CGPoint(x: 500, y: 500)) == nil)
        #expect(piece.view.mention(at: CGPoint(x: -5, y: -5)) == nil)
    }

    @Test func `Esc stops after a draft that was there is erased`() throws {
        var start = state(work: .working(since: started))
        start.composer = ChatComposerState(text: "rascunho")
        let stage = ChatStage(start)
        stage.field.selectAll(nil)
        stage.field.delete(nil)
        // The state still has the draft.
        #expect(stage.view.state.composer.text == "rascunho")
        try stage.escape()
        #expect(stage.actions.last == .stop)
    }

    @Test func `one that no longer exists holds the message back`() {
        var start = state()
        let gone = ChatMentionChip(target: .file("a.txt"), name: "a.txt", offset: 0, problem: .missingFile)
        start.composer = ChatComposerState(text: " leia", mentions: [gone])
        let stage = ChatStage(start)
        #expect(!stage.view.composer.sendButton.isEnabled)
        stage.show { $0.composer.mentions[0].problem = nil }
        #expect(stage.view.composer.sendButton.isEnabled)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ChatConversationTests {
    @Test func `a long conversation has views only for what shows`() {
        let stage = ChatStage(state(conversation(3_000)))
        let list = stage.view.list
        #expect(!list.views.isEmpty && list.views.count < 60)
        // It opens at the end.
        #expect(list.views.keys.contains { $0.item == "2999" })
        for _ in 0..<5 { list.scrollByPage(-1) }
        stage.view.layoutSubtreeIfNeeded()
        #expect(list.views.count < 60 && !list.views.keys.contains { $0.item == "2999" })
    }

    @Test func `what comes in does not move who is reading above`() throws {
        let stage = ChatStage(state(conversation(200)))
        let list = stage.view.list
        for _ in 0..<4 { list.scrollByPage(-1) }
        stage.view.layoutSubtreeIfNeeded()
        let clip = list.scrollView.contentView, area = clip.bounds
        let row = try #require(list.views.first { area.contains($0.value.frame) })
        let before = row.value.frame.minY - clip.bounds.minY
        stage.show { $0.items.append(ChatItem(id: "nova", body: .agent("Pronto."))) }
        #expect(list.views[row.key] === row.value)
        #expect(abs(row.value.frame.minY - clip.bounds.minY - before) < 1)
        list.scrollToEnd()
        #expect(list.views.keys.contains { $0.item == "nova" })
        stage.show { $0.items.append(ChatItem(id: "outra", body: .agent("Mais uma."))) }
        #expect(list.views.keys.contains { $0.item == "outra" })
    }

    @Test func `the text of the agent has no links and no pictures`() throws {
        let text = "Veja [aqui](https://exemplo.com) ![x](https://exemplo.com/a.png) <img src=x>"
        let stage = ChatStage(state([ChatItem(id: "a", body: .agent(text))]))
        let row = try #require(stage.view.list.views.values.first)
        let views = row.subviews.flatMap { [$0] + $0.subviews }
        let shown = try #require(views.compactMap { $0 as? ChatSelectableText }.first)
        #expect(shown.string == text)
        let storage = try #require(shown.textStorage)
        let all = NSRange(location: 0, length: storage.length)
        storage.enumerateAttributes(in: all) { attributes, _, _ in
            #expect(attributes[.link] == nil && attributes[.attachment] == nil)
        }
    }

    @Test func `an empty chat asks where to begin, and says it no more after that`() {
        let stage = ChatStage(state())
        #expect(stage.view.list.isHidden)
        stage.show { $0.items = conversation(1) }
        #expect(!stage.view.list.isHidden)
    }

    @Test(arguments: [Theme.light, .dark], [CGSize(width: 640, height: 480), CGSize(width: 1_400, height: 900)])
    func `everything fits in a narrow window and in a wide one`(theme: Theme, size: CGSize) {
        let items = conversation(6) + [
            ChatItem(id: "at", body: .activity(ChatActivityLine(kind: .command, state: .running, subject: .name("npm test")))),
            ChatItem(id: "mu", body: .change(ChatFileChange(path: "src/Pedidos.tsx", added: 12, removed: 3))),
            ChatItem(id: "av", body: .notice(ChatNotice(
                kind: .offline, title: "Sem conexão com a internet.", buttons: [.init(id: "retry", title: "Tentar de novo")]
            ))),
            request(),
        ]
        let stage = ChatStage(state(items, work: .working(since: started)), size: size, theme: theme)
        let view = stage.view
        for row in view.list.views.values {
            #expect(row.frame.height > 0 && row.frame.minX >= 0 && row.frame.maxX <= size.width)
        }
        #expect(view.list.frame.maxY <= view.work.frame.minY && view.work.frame.maxY <= view.composer.frame.minY)
        #expect(view.composer.frame.maxY <= size.height && view.composer.frame.minX > 0)
        let tools = [view.composer.clipButton, view.composer.modelPill, view.composer.permissionPill, view.composer.sendButton]
        for (left, right) in zip(tools, tools.dropFirst()) { #expect(left.frame.maxX <= right.frame.minX) }
        view.apply(theme == .light ? .dark : .light)
        view.layoutSubtreeIfNeeded()
        #expect(view.list.views.values.allSatisfy { $0.frame.height > 0 })
    }

    @Test func `with less motion the circle stays still`() {
        DisplayOptions.override = DisplayOptions(reducesMotion: true)
        defer { DisplayOptions.override = DisplayOptions() }
        let stage = ChatStage(state(work: .working(since: started)))
        let circles = stage.view.work.subviews.compactMap { $0 as? ChatSpinner }
        #expect(circles.count == 1 && circles.allSatisfy { !$0.isTurning })
    }

    @Test func `the clock of a view that is gone stops`() async throws {
        weak var gone: ChatWorkView?
        var clock: Timer?
        autoreleasepool {
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 400, height: 100), styleMask: .borderless, backing: .buffered, defer: true
            )
            window.isReleasedWhenClosed = false
            let view = ChatWorkView(theme: .light)
            window.contentView?.addSubview(view)
            view.show(.working(since: started), theme: .light)
            clock = view.timer
            gone = view
        }
        let timer = try #require(clock)
        try #require(await waitUntil { gone == nil })
        timer.fire()
        #expect(!timer.isValid)
    }

    @Test func `Parar asks for it and then waits for the agent`() throws {
        let stage = ChatStage(state(work: .working(since: started)))
        let button = try stage.button("Parar", in: stage.view.work)
        button.onClick?()
        #expect(stage.actions == [.stop])
        stage.show { $0.work = .stopping }
        #expect(!button.isEnabled && stage.view.work.stops.isEmpty)
        stage.show { $0.work = .idle }
        #expect(stage.view.work.isHidden)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ChatPermissionRequestTests {
    @Test func `a short one can be allowed as soon as all of it shows`() throws {
        let stage = ChatStage(state([request()], work: .working(since: started)))
        let row = try stage.requestRow()
        let allow = try stage.button("Permitir uma vez", in: row)
        #expect(allow.isEnabled)
        allow.onClick?()
        // The same state again is not another question.
        stage.show { $0.items.insert(contentsOf: conversation(1), at: 0) }
        allow.onClick?()
        #expect(stage.actions == [.answer(request: "r1", option: "sim")] && !allow.isEnabled)
    }

    @Test func `nothing is allowed under a menu`() throws {
        let stage = ChatStage(state([request()], work: .working(since: started)))
        let row = try stage.requestRow()
        let allow = try stage.button("Permitir uma vez", in: row), refuse = try stage.button("Recusar", in: row)
        stage.view.composer.permissionPill.onClick?()
        #expect(!allow.isEnabled && refuse.isEnabled)
        allow.onClick?()
        #expect(stage.actions.isEmpty)
        stage.view.closeMenus()
        #expect(allow.isEnabled)
    }

    @Test func `a long one is unfolded and read to its end first`() throws {
        let stage = ChatStage(state([request(80)], work: .working(since: started)))
        let row = try stage.requestRow()
        #expect(try !stage.button("Permitir uma vez", in: row).isEnabled)
        try stage.button("Mostrar tudo", in: row).onClick?()
        stage.view.layoutSubtreeIfNeeded()
        let allow = try stage.button("Permitir uma vez", in: row)
        #expect(!allow.isEnabled)
        for _ in 0..<12 {
            stage.view.list.scrollByPage(1)
            stage.view.layoutSubtreeIfNeeded()
        }
        #expect(allow.isEnabled)
    }

    @Test func `another command has to be seen again`() throws {
        let stage = ChatStage(state([request()], work: .working(since: started)))
        stage.view.composer.modelPill.onClick?()
        stage.show { $0.items = [request(30)] }
        stage.view.closeMenus()
        let row = try stage.requestRow()
        #expect(try !stage.button("Permitir uma vez", in: row).isEnabled)
    }

    @Test func `Tab goes from the field to refusing, and Return there refuses`() throws {
        let stage = ChatStage(state(conversation(40) + [request()], work: .working(since: started)))
        try stage.tab()
        let refuse = try stage.button("Recusar", in: stage.requestRow())
        #expect(stage.window.firstResponder === refuse)
        try stage.enter(isRepeat: true)
        #expect(stage.actions.isEmpty)
        try stage.enter()
        #expect(stage.actions == [.answer(request: "r1", option: "nao")])
    }

    @Test func `while the answer goes, nothing else can be pressed`() throws {
        let stage = ChatStage(state([request()], work: .working(since: started)))
        let row = try stage.requestRow()
        try stage.button("Permitir uma vez", in: row).onClick?()
        let stop = try stage.button("Parar", in: row)
        #expect(!stop.isEnabled)
        stop.onClick?()
        #expect(stage.actions == [.answer(request: "r1", option: "sim")])
    }

    @Test(arguments: ["Parar resposta", "Parar"])
    func `stopping from a question says that it is stopping`(title: String) throws {
        let only = ChatItem(id: "pedido", body: .request(ChatQuestion(
            id: "r1", agent: .claudeCode, kind: .command, lines: [.text("npm test")],
            options: [.init(id: "parar", kind: .stop)]
        )))
        let stage = ChatStage(state([only], work: .working(since: started)))
        let row = try stage.requestRow()
        try stage.button(title, in: row).onClick?()
        #expect(stage.actions == [.stop])
        let texts = row.subviews.compactMap { ($0 as? TextLabel)?.text }
        #expect(texts.contains("Parando…") && !texts.contains("Enviando resposta…"))
        for button in ["Parar", "Parar resposta"] { #expect(try !stage.button(button, in: row).isEnabled) }
    }

    @Test func `the button to edit the last message is whole, and VoiceOver can use it`() throws {
        let last = ChatItem(id: "ultima", body: .person(ChatPersonMessage(text: "Oi", canGoBack: true)))
        let stage = ChatStage(state(conversation(40) + [last]))
        let row = try #require(stage.view.list.views.first { $0.key.item == "ultima" }?.value as? ChatPersonRow)
        stage.window.makeFirstResponder(row)
        stage.view.layoutSubtreeIfNeeded()
        let content = try #require(stage.view.list.scrollView.documentView)
        let edit = try stage.button("Editar daqui", in: content)
        #expect(edit.frame.maxY <= content.frame.height)
        #expect(row.isAccessibilityElement() && row.accessibilityLabel() == "Sua mensagem")
        #expect(row.accessibilityCustomActions()?.map(\.name) == ["Editar daqui"])
        #expect(row.accessibilityPerformPress())
        #expect(stage.actions == [.editFrom(item: "ultima")])
        stage.window.makeFirstResponder(stage.field)
        #expect(edit.isHidden)
        stage.window.makeFirstResponder(row)
        #expect(!edit.isHidden)
        stage.show { $0.work = .working(since: started) }
        #expect(!row.isAccessibilityElement() && !row.accessibilityPerformPress())
    }

    @Test func `it never takes the keyboard by itself, and VoiceOver hears of it`() {
        let stage = ChatStage(state(conversation(2), work: .working(since: started)))
        stage.show { $0.items.append(request()) }
        #expect(stage.window.firstResponder === stage.field && !stage.spoken.isEmpty)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ChatMenuTests {
    private let models: ChatModelState = {
        let levels = ["Baixo", "Alto"].map { ChatModelState.Level(id: $0, name: $0) }
        return ChatModelState(
            accounts: [
                .init(id: "casa", agent: .claudeCode, name: "Casa", models: [
                    .init(id: "grande", name: "Modelo Grande", levels: levels, defaultLevel: "Alto"),
                    .init(id: "leve", name: "Modelo Leve", isFast: true),
                ]),
                .init(id: "codex", agent: .codex, models: [.init(id: "outro", name: "Modelo Outro")]),
            ],
            choice: ChatModelChoice(key: .init(account: "casa", model: "grande"), reasoning: "Alto")
        )
    }()

    private func stage(size: CGSize = CGSize(width: 900, height: 700)) -> ChatStage {
        var state = state()
        state.models = models
        return ChatStage(state, size: size)
    }

    @Test func `the arrows mark, and only Return chooses`() throws {
        let stage = stage()
        stage.view.composer.modelPill.onClick?()
        let menu = try #require(stage.view.modelMenu)
        _ = menu.control(NSControl(), textView: NSTextView(), doCommandBy: #selector(NSResponder.moveDown(_:)))
        #expect(stage.actions.isEmpty && stage.view.modelMenu != nil)
        _ = menu.control(NSControl(), textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        #expect(stage.actions == [.choose(ChatModelChoice(key: .init(account: "casa", model: "leve")))])
        #expect(stage.view.modelMenu == nil)
    }

    @Test(arguments: [CGSize(width: 640, height: 480), CGSize(width: 500, height: 480), CGSize(width: 1_200, height: 800)])
    func `the menus stay inside the chat and above the field`(size: CGSize) throws {
        let stage = stage(size: size), view = stage.view
        view.composer.modelPill.onClick?()
        let models = try #require(view.modelMenu)
        #expect(view.bounds.contains(models.frame) && models.frame.maxY <= view.composer.frame.minY)
        view.composer.permissionPill.onClick?()
        let permissions = try #require(view.permissionMenu)
        #expect(view.modelMenu == nil)
        #expect(view.bounds.contains(permissions.frame) && permissions.frame.maxY <= view.composer.frame.minY)
    }

    @Test(arguments: ["\r", " "])
    func `the keyboard reaches the button that adds an account`(key: String) throws {
        let stage = stage()
        stage.view.composer.modelPill.onClick?()
        let menu = try #require(stage.view.modelMenu)
        _ = menu.control(NSControl(), textView: NSTextView(), doCommandBy: #selector(NSResponder.insertTab(_:)))
        #expect(stage.window.firstResponder === menu)
        for _ in 0..<2 { try stage.arrow(NSDownArrowFunctionKey, code: 125) }
        try stage.press(key, code: key == " " ? 49 : 36)
        #expect(stage.actions == [.addAccount] && stage.view.modelMenu == nil)
    }

    @Test func `a number without a row does not leave the open menu`() throws {
        let stage = stage()
        stage.view.composer.modelPill.onClick?()
        let menu = try #require(stage.view.modelMenu)
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: stage.window.windowNumber,
            context: nil, characters: "8", charactersIgnoringModifiers: "8", isARepeat: false, keyCode: 28
        ))
        #expect(menu.performKeyEquivalent(with: event))
        #expect(stage.actions.isEmpty && stage.view.modelMenu != nil)
    }

    @Test func `in a low chat the permissions scroll to their settings`() throws {
        let stage = stage(size: CGSize(width: 640, height: 320))
        stage.view.composer.permissionPill.onClick?()
        let menu = try #require(stage.view.permissionMenu)
        let scroll = try #require(menu.subviews.compactMap { $0 as? NSScrollView }.first)
        let content = try #require(scroll.documentView)
        stage.view.layoutSubtreeIfNeeded()
        #expect(content.frame.height > menu.bounds.height)
        let settings = try stage.button("Ajustes ›", in: content)
        try stage.tab()
        #expect(stage.window.firstResponder === settings)
        #expect(menu.bounds.contains(menu.convert(settings.bounds, from: settings)))
    }

    @Test func `what was not proved cannot be chosen`() throws {
        let stage = stage()
        stage.view.composer.permissionPill.onClick?()
        let menu = try #require(stage.view.permissionMenu)
        #expect(stage.window.firstResponder === menu)
        try stage.arrow(NSRightArrowFunctionKey, code: 124)
        #expect(menu.marked == .ask)
        stage.show { $0.permission.obstacles = [:] }
        try stage.arrow(NSRightArrowFunctionKey, code: 124)
        #expect(menu.marked == .edits && stage.actions.isEmpty)
        try stage.enter()
        #expect(stage.actions == [.setPermission(.edits)])
        // The button still says the one that the CLI confirmed.
        #expect(stage.view.state.permission.mode == .ask)
    }

    @Test func `the question about going back starts on the answer that changes nothing`() {
        let one = DialogContent.chatEdit(chats: 1), none = DialogContent.chatEdit(chats: 0)
        #expect(one.buttons.map(\.title) == ["Cancelar", "Editar daqui"])
        #expect(one.paragraphs.count == 2 && none.paragraphs.count == 1)
        #expect(one.paragraphs.last == .support("O chat criado depois continua na lista."))
    }
}
