import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

/// Between a window and the service of the tests, which has no chats: what is about them goes to a stub.
@MainActor
private final class ChatRelay {
    let shelf = ChatShelfStub()
    private let service: TestService

    init(_ service: TestService) { self.service = service }

    func connect() throws -> Channel {
        let (windowSide, near) = try TestService.pair(), far = try service.connect()
        Task { [shelf] in
            while let frame = try? await near.next() {
                guard frame.kind == .control, let call = try? Message.readCall(frame.body), case .chat(let request) = call.request else {
                    far.send(frame)
                    continue
                }
                Task {
                    guard let reply = try? await shelf.ask(request),
                          let frame = try? Message.encode(Result<ChatReply, NexoError>.success(reply), n: call.n) else { return }
                    near.send(frame)
                }
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }
}

@MainActor
private final class ChatScene {
    let scene: Scene
    let relay: ChatRelay
    var canvas: CanvasView { scene.canvas }
    var chats: ChatFlow { scene.controller.chats! }

    init(channel: AppChannel = .staging, projects: [Workspace]? = nil) async throws {
        let service = TestService(), relay = ChatRelay(service)
        self.relay = relay
        scene = Scene(
            service: service, projects: projects ?? [Workspace(id: Scene.project, folder: Scene.home)], channel: channel,
            connect: { try await relay.connect() }
        )
        await scene.controller.start()
    }

    /// As the menu does, and until the service answered.
    @discardableResult
    func newChat() async throws -> ChatPageView {
        scene.window.newChat(nil)
        try #require(await waitUntil { self.canvas.chatPage != nil && self.chats.book.open?.state.unavailable == nil })
        scene.window.layoutIfNeeded()
        return try #require(canvas.chatPage)
    }
}

@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct ChatPageTests {
    private func titles(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { item in [item.title] + (item.submenu.map(titles) ?? []) }
    }

    private func keys(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { item in (item.keyEquivalent.isEmpty ? [] : [item.keyEquivalent]) + (item.submenu.map(keys) ?? []) }
    }

    // MARK: The app that people use

    @Test func `in the app that people use there is no chat in the menus or in the keys`() {
        let menu = NexoApp.menu(channel: .production, connectsTerminals: true, hasNotes: true)
        #expect(menu.items.map(\.title) == ["Nexo", "Projeto", "Terminal", "Nota", "Editar", "Visualizar"])
        #expect(!titles(menu).contains { $0.localizedCaseInsensitiveContains("chat") })
        #expect(!keys(menu).contains("t"))
        let other = NexoApp.menu(channel: .staging, connectsTerminals: true, hasNotes: true)
        #expect(other.items.map(\.title).filter { $0 != "Chat" }.dropFirst() == menu.items.map(\.title).dropFirst())
        #expect(other.item(withTitle: "Chat")?.submenu?.item(withTitle: "Novo chat")?.keyEquivalent == "t")
    }

    @Test func `in the app that people use the window has no chats and asks the service nothing about them`() async throws {
        let chat = try await ChatScene(channel: .production), scene = chat.scene
        #expect(scene.controller.chats == nil)
        let item = NSMenuItem(title: "Novo chat", action: #selector(CanvasWindow.newChat), keyEquivalent: "")
        #expect(!scene.window.validateMenuItem(item))
        scene.window.newChat(nil)
        // ⌘T goes on to whatever had it before there were chats.
        let event = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: scene.window.windowNumber,
            context: nil, characters: "t", charactersIgnoringModifiers: "t", isARepeat: false, keyCode: 17
        ))
        #expect(!scene.window.keeps(event))
        _ = try await scene.open()
        await scene.controller.enter(Scene.project)
        #expect(scene.canvas.chatPage == nil && chat.relay.shelf.requests.isEmpty)
    }

    // MARK: In the place of the canvas

    @Test func `a window with chats asks the service nothing until the person uses them`() async throws {
        let chat = try await ChatScene()
        _ = try await chat.scene.open()
        #expect(chat.relay.shelf.requests.isEmpty)
    }

    @Test func `⌘T opens an empty chat of the project on the screen, ready to write`() async throws {
        let chat = try await ChatScene(), page = try await chat.newChat()
        #expect(chat.chats.book.open?.chat.project == Scene.project)
        #expect(page.title.text == "Chat novo")
        #expect(chat.scene.window.firstResponder === page.chat.composer.text)
        #expect(page.frame == chat.canvas.bounds && page.chat.frame.maxX <= chat.canvas.bounds.maxX)
        #expect(chat.canvas.emptyCanvasView.isHidden)
    }

    @Test func `the canvas comes back as it was, with the keyboard where it was`() async throws {
        let chat = try await ChatScene(), frameView = try await chat.scene.open()
        try #require(frameView.isFocused)
        let camera = chat.canvas.camera, page = try await chat.newChat()
        #expect(!frameView.isFocused && page.hasKeyboard && !chat.canvas.takesCommands)
        chat.scene.click(page.canvasButton)
        #expect(chat.canvas.chatPage == nil && chat.chats.book.open == nil)
        #expect(frameView.isFocused && chat.canvas.camera == camera && chat.canvas.takesCommands)
    }

    @Test func `what is typed in a chat never reaches a terminal`() async throws {
        let chat = try await ChatScene()
        _ = try await chat.scene.open()
        let shell = try #require(chat.scene.service.shells.last), page = try await chat.newChat()
        chat.scene.window.makeFirstResponder(chat.canvas)
        chat.scene.key("a")
        #expect(page.chat.composer.text.string == "a" && shell.typed.isEmpty)
    }

    @Test func `going to a project, or to something on the canvas, leaves the chat`() async throws {
        let other = Workspace(id: UUID(), folder: "/private/var")
        let chat = try await ChatScene(projects: [Workspace(id: Scene.project, folder: Scene.home), other])
        try await chat.newChat()
        await chat.scene.controller.enter(Scene.project)
        #expect(chat.canvas.chatPage == nil)
        try await chat.newChat()
        await chat.scene.controller.enter(other.id)
        #expect(chat.canvas.chatPage == nil && chat.scene.controller.projectOnScreen == other.id)
    }

    @Test func `the undo of the menu is the one of the text while the person writes`() async throws {
        let chat = try await ChatScene(), page = try await chat.newChat()
        let undo = NSMenuItem(title: "Desfazer", action: #selector(CanvasWindow.undoLayout), keyEquivalent: "")
        #expect(!chat.scene.window.validateMenuItem(undo))
        page.chat.composer.text.insertText("Olá", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(chat.scene.window.validateMenuItem(undo))
        chat.scene.window.undoLayout(nil)
        #expect(page.chat.composer.text.string.isEmpty)
    }

    @Test func `what was written is in the service before the app quits`() async throws {
        let chat = try await ChatScene(), page = try await chat.newChat()
        page.chat.composer.text.insertText("Confira os pedidos", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(await chat.scene.controller.quit())
        #expect(chat.relay.shelf.drafts.values.compactMap(\.draft?.text) == ["Confira os pedidos"])
    }

    @Test(arguments: [640, 1280]) func `everything at the top is inside the window, and nothing is over anything`(width: Int) async throws {
        let chat = try await ChatScene()
        chat.scene.window.setContentSize(CGSize(width: width, height: 700))
        let page = try await chat.newChat()
        page.show(ChatPageView.Header(title: String(repeating: "Relatório de vendas ", count: 20), agent: .claudeCode, branch: "main"))
        page.layoutSubtreeIfNeeded()
        let shown = [page.backButton, page.canvasButton, page.moreButton, page.title, page.branch].filter { !$0.isHidden }
        for (index, view) in shown.enumerated() {
            #expect(page.bounds.contains(view.frame))
            for other in shown.dropFirst(index + 1) { #expect(!view.frame.intersects(other.frame)) }
        }
        #expect(page.backButton.isHidden == !chat.canvas.isNarrow && page.canvasButton.isHidden == chat.canvas.isNarrow)
    }
}
