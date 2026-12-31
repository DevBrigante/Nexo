import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let enlargedFrame = CGRect(x: 32, y: 84, width: 1056, height: 664)
private let documentFrame = CGRect(x: 100, y: 200, width: 540, height: 342)

/// Stands between the window and the service, and decides what happens to the requests for another size.
actor ResizeRelay {
    enum Answer { case pass, hold, refuse }
    private var answer = Answer.pass
    private var held: [Frame] = []
    private var far: Channel?
    private(set) var requests = 0

    func set(_ answer: Answer) {
        self.answer = answer
        guard answer == .pass else { return }
        held.forEach { far?.send($0) }
        held = []
    }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        self.far = far
        Task {
            while let frame = try? await near.next() { handle(frame, near, far) }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }

    private func handle(_ frame: Frame, _ near: Channel, _ far: Channel) {
        guard frame.kind == .control, let call = try? Message.readCall(frame.body), case .resize = call.request else {
            return far.send(frame)
        }
        requests += 1
        switch answer {
        case .pass: far.send(frame)
        case .hold: held.append(frame)
        case .refuse:
            let refusal = Result<TerminalState, NexoError>.failure(.invalidGrid)
            if let frame = try? Message.encode(refusal, n: call.n) { near.send(frame) }
        }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct EnlargedTests {
    private static let saved = SavedCamera(camera: Camera(origin: CGPoint(x: -150, y: -30), scale: 0.42), viewport: Metrics.window)

    /// Two terminals, with the camera of the scenarios already in the file. A is in front, with 200 lines.
    private func scene(
        _ service: TestService = TestService(), connect: (@Sendable () async throws -> Channel)? = nil
    ) async throws -> (Scene, TerminalFrameView, TerminalFrameView) {
        let first = Scene(service: service)
        await first.controller.start()
        for _ in 0..<2 {
            let count = first.canvas.frameViews.count
            first.drawArea()
            try #require(await waitUntil { first.canvas.frameViews.count == count + 1 })
        }
        let ids = first.canvas.frameViews.map(\.id)
        first.controller.shutDown()
        try first.layoutFile.write(CanvasDocument(id: Scene.project, nodes: [
            CanvasNode(terminal: ids[1].value, frame: documentFrame.offsetBy(dx: 700, dy: 0)),
            CanvasNode(terminal: ids[0].value, frame: documentFrame),
        ], camera: Self.saved))
        let scene = await first.reopen(connect: connect)
        let a = try #require(scene.canvas.frameView(ids[0])), b = try #require(scene.canvas.frameView(ids[1]))
        if let shell = service.shells.first { try await scene.print(1...200, in: shell, a) }
        try #require(scene.canvas.camera == Self.saved.camera && a.isFocused)
        return (scene, a, b)
    }

    private func enlarge(_ scene: Scene, _ frameView: TerminalFrameView) async throws {
        scene.click(frameView.enlargeButton)
        try #require(scene.canvas.enlarged === frameView)
        try #require(await waitUntil { frameView.columns == Scene.enlargedGrid.columns && frameView.rows == Scene.enlargedGrid.rows })
    }

    private func isBack(_ scene: Scene) -> Bool {
        let canvas = scene.canvas
        return canvas.enlarged == nil && canvas.camera == Self.saved.camera && canvas.exitButton.isHidden
            && !canvas.toolbar.isHidden && !canvas.createButton.isHidden && canvas.frameViews.allSatisfy { !$0.isHidden }
    }

    /// The button moves away from a still pointer, and comes back to a place the pointer may have left.
    @Test(arguments: [true, false])
    func `the enlarge button is only lit with the pointer over it`(isBackThere: Bool) async throws {
        let (scene, a, _) = try await scene()
        let button = a.enlargeButton, point = scene.center(button)
        let inside = scene.canvas.convert(point, to: nil)
        scene.window.pointer = inside
        button.mouseEntered(with: scene.pointer(.mouseEntered, point))
        try #require(button.isHovered)
        try await enlarge(scene, a)
        #expect(!button.isHovered)
        scene.window.pointer = isBackThere ? inside : CGPoint(x: inside.x + 200, y: inside.y - 200)
        scene.esc()
        try #require(isBack(scene))
        #expect(button.isHovered == isBackThere)
        #expect(!a.closeButton.isHovered && scene.canvas.tip == nil)
        guard !isBackThere else { return }

        // The pointer goes on, and later a button passes by where it was: nothing lights up there.
        let left = scene.canvas.convert(try #require(scene.window.pointer), from: nil)
        scene.window.pointer = .zero
        for passing in [button, a.closeButton] {
            let center = scene.center(passing), scale = scene.canvas.camera.scale
            scene.canvas.place([a.id: a.frame.offsetBy(dx: (left.x - center.x) / scale, dy: (left.y - center.y) / scale)])
            try #require(abs(scene.center(passing).x - left.x) < 1 && abs(scene.center(passing).y - left.y) < 1)
            #expect(!passing.isHovered && scene.canvas.tip == nil)
        }
    }

    /// The other terminals leave the canvas and come back without macOS telling that the pointer left them.
    @Test func `the buttons of the other terminals let go of the pointer while one is enlarged`() async throws {
        let (scene, a, b) = try await scene()
        for button in [b.enlargeButton, b.closeButton] {
            let point = scene.center(button)
            scene.window.pointer = scene.canvas.convert(point, to: nil)
            button.mouseEntered(with: scene.pointer(.mouseEntered, point))
            try #require(button.isHovered)
            scene.click(a.enlargeButton)
            try #require(scene.canvas.enlarged === a)
            #expect(!button.isHovered && scene.canvas.tip == nil)
            scene.window.pointer = .zero
            scene.esc()
            try #require(isBack(scene))
            #expect(!button.isHovered && scene.canvas.tip == nil)
        }
    }

    enum Way: CaseIterable { case header, footer, icon, button, esc }

    private func go(_ way: Way, _ scene: Scene, _ frameView: TerminalFrameView) {
        switch way {
        case .header: scene.doubleClick(scene.center(frameView.name))
        case .footer: scene.doubleClick(scene.center(frameView.folder))
        case .icon: scene.click(frameView.enlargeButton)
        case .button: scene.click(scene.canvas.exitButton)
        case .esc: scene.esc()
        }
    }

    @Test(arguments: [(Way.header, Way.esc), (.footer, .button), (.icon, .icon), (.icon, .header), (.icon, .footer)])
    func `the terminal takes the window and comes back, and so does the camera`(there: Way, back: Way) async throws {
        let (scene, a, b) = try await scene()
        let shell = scene.service.shells[0], before = scene.shownFrame(a)
        go(there, scene, a)
        #expect(scene.canvas.enlarged === a)
        #expect(scene.shownFrame(a) == enlargedFrame)
        #expect(a.isFocused && !a.isOutlined && b.isHidden)
        #expect(scene.canvas.toolbar.isHidden && scene.canvas.createButton.isHidden && scene.canvas.showItems == nil)
        #expect(scene.canvas.workspaceStrip.isHidden)
        #expect(!scene.canvas.exitButton.isHidden)
        let button = scene.canvas.exitButton
        scene.window.layoutIfNeeded()
        #expect(button.frame.origin == CGPoint(x: 112, y: 17) && button.frame.height == 34)
        // 14 before the arrow, 16 of it, 9 to the text and 14 after.
        #expect(button.label.frame.minX == 39 && button.label.frame.width == button.label.naturalWidth)
        #expect(button.frame.width == 53 + button.label.naturalWidth)
        try #require(await waitUntil { a.columns == Scene.enlargedGrid.columns && a.rows == Scene.enlargedGrid.rows })
        #expect(a.state.grid == Scene.enlargedGrid)
        #expect(shell.resizes == 1 && a.lastLine == 200)

        scene.scroll(0, 190, at: scene.center(a.surface))
        #expect(a.lastLine == 190)
        go(back, scene, a)
        #expect(isBack(scene))
        #expect(scene.shownFrame(a) == before && a.frame == documentFrame)
        #expect(a.isFocused && a.isOutlined)
        try #require(await waitUntil { a.columns == Scene.grid.columns && a.rows == Scene.grid.rows })
        #expect(a.lastLine == 200 && a.surface.historyBar.isHidden)
        #expect(shell.resizes == 2 && shell.typed.isEmpty)
        #expect(scene.service.shells[1].resizes == 0)
    }

    @Test func `the smallest terminal enlarges with a double click, and comes back with its grid`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.drawArea(CGRect(x: 600, y: 400, width: 10, height: 10))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0], small = CGRect(x: 600, y: 400, width: 140, height: 130)
        scene.window.layoutIfNeeded()
        #expect(frameView.frame == small && frameView.enlargeButton.isHidden)
        scene.doubleClick(scene.center(frameView.name))
        #expect(await waitUntil { frameView.columns == Scene.enlargedGrid.columns && frameView.rows == Scene.enlargedGrid.rows })
        #expect(scene.shownFrame(frameView) == enlargedFrame)
        scene.window.layoutIfNeeded()
        #expect(!frameView.enlargeButton.isHidden)
        scene.click(frameView.enlargeButton)
        #expect(await waitUntil { frameView.columns == 12 && frameView.rows == 2 })
        #expect(frameView.frame == small)
    }

    @Test func `the button and the icon look and sound right`() async throws {
        let (scene, a, _) = try await scene()
        #expect(a.enlargeButton.accessibilityLabel() == "Ampliar terminal")
        // At the left of the X, as in the design.
        #expect(a.enlargeButton.frame.midX == 540 - 58.5 && a.enlargeButton.frame.midY == 28)
        #expect(a.closeButton.frame.minX - a.enlargeButton.frame.maxX >= 0)
        try await enlarge(scene, a)
        let button = scene.canvas.exitButton
        #expect(button.accessibilityLabel() == "Voltar ao canvas" && button.accessibilityRole() == .button)
        #expect(!button.acceptsFirstResponder)
        for (view, cursor) in [(button, .pointingHand), (a.enlargeButton, .pointingHand), (a.surface, .iBeam)] as [(NSView, NSCursor)] {
            scene.window.sendEvent(scene.pointer(.mouseMoved, scene.center(view)))
            #expect(NSCursor.current == cursor)
        }
        for theme in Theme.allCases {
            scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
            let image = try scene.screenshot(), tokens = Tokens.of(theme)
            #expect(Surface.of(.subtle, theme).paints(image.color(120, 34), over: image.color(100, 34)))
            #expect(image.has(tokens.buttonText, in: button.convert(button.label.frame, to: scene.canvas)))
            // The arrow, before the text.
            #expect(image.has(tokens.buttonText, in: CGRect(x: 126, y: 26, width: 16, height: 16)))
        }
        #expect(button.accessibilityPerformPress())
        #expect(isBack(scene))
    }

    @Test func `neither the pinch nor the commands change an enlarged terminal`() async throws {
        let (scene, a, _) = try await scene()
        try await enlarge(scene, a)
        let resizes = scene.service.shells[0].resizes
        scene.pinch(to: 2, at: scene.center(a.surface))
        for item in NexoApp.menu().item(withTitle: "Visualizar")!.submenu!.items {
            #expect(!scene.window.validateMenuItem(item))
            _ = scene.window.tryToPerform(item.action!, with: item)
        }
        for key in ["+", "=", "-", "0", "9"] { scene.key(key, .command) }
        _ = scene.canvas.createButton.accessibilityPerformPress()
        #expect(!scene.canvas.isToolActive)
        // Where the hidden buttons were there is only the window.
        for point in [CGPoint(x: 560, y: 31), Scene.icon, scene.center(scene.canvas.toolbar.mapButton)] {
            scene.click(at: point)
            #expect(!scene.canvas.isToolActive && scene.canvas.createMenu == nil && scene.canvas.mapPanel == nil)
        }
        #expect(scene.canvas.enlarged === a && scene.shownFrame(a) == enlargedFrame)
        #expect(scene.canvas.camera == Self.saved.camera)
        #expect(scene.service.shells[0].resizes == resizes && scene.service.shells[0].typed.isEmpty)
    }

    // MARK: Esc

    enum Use: CaseIterable {
        case nothing, scrolling, copying, withoutKeyboard, typingWithoutKeyboard
        case typing, pasting, clicking, arrow

        var keepsEsc: Bool { [.typing, .pasting, .clicking, .arrow].contains(self) }
    }

    @Test(arguments: Use.allCases)
    func `Esc belongs to the program only after the person uses the terminal`(use: Use) async throws {
        let (scene, a, _) = try await scene()
        let shell = scene.service.shells[0]
        // The use from before does not count.
        scene.key("b")
        scene.click(a.surface)
        try await enlarge(scene, a)
        var typed = "b"
        switch use {
        case .nothing: break
        case .scrolling: scene.scroll(0, 190, at: scene.center(a.surface))
        case .copying: scene.key("c", .command)
        case .withoutKeyboard, .typingWithoutKeyboard:
            if use == .typingWithoutKeyboard {
                scene.key("a")
                typed += "a"
            }
            scene.click(at: CGPoint(x: 600, y: 760))
            #expect(!a.isFocused)
        case .typing:
            scene.key("a")
            typed += "a"
        case .pasting:
            scene.clipboard.text = "c"
            a.surface.screen.paste(self)
            typed += "c"
        case .clicking: scene.click(a.surface)
        case .arrow:
            scene.key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126)
            typed += "\u{1B}[A"
        }
        scene.esc()
        #expect((scene.canvas.enlarged === a) == use.keepsEsc)
        if use.keepsEsc { typed += "\u{1B}" } else { #expect(isBack(scene) && a.isFocused) }
        // Held down, the key does not go to the program after it brought the canvas back.
        scene.key("\u{1B}", code: 53, isRepeat: true)
        if use.keepsEsc { typed += "\u{1B}" }
        scene.key("z")
        #expect(await waitUntil { shell.typed == typed + "z" })
    }

    @Test func `the wheel a program gets does not count as use`() async throws {
        let (scene, a, _) = try await scene()
        let shell = scene.service.shells[0]
        shell.emit("\u{1B}[?1000h\u{1B}[?1006hready")
        try #require(await waitUntil { a.text.contains("ready") })
        try await enlarge(scene, a)
        scene.scroll(0, 19, at: scene.center(a.surface))
        try #require(await waitUntil { shell.typed.hasPrefix("\u{1B}[<64;") })
        scene.esc()
        #expect(isBack(scene))
    }

    // MARK: Clicks

    /// The library hands each movement to every terminal of the window, and each one only looks at its own area.
    @Test(arguments: [true, false], ["", "\u{1B}[?1006h", "\u{1B}[?1015h"])
    func `a program hears of the pointer only where its text is in view`(isEnlarged: Bool, form: String) async throws {
        let (scene, a, b) = try await scene()
        let shell = scene.service.shells[1]
        shell.emit("\u{1B}[?1003h\(form)ready")
        try #require(await waitUntil { b.text.contains("ready") })
        func move(to point: CGPoint) async {
            let event = scene.pointer(.mouseMoved, point)
            scene.canvas.frameViews.forEach { $0.surface.screen.mouseMoved(with: event) }
            scene.window.sendEvent(event)
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        }
        if isEnlarged {
            try await enlarge(scene, a)
        } else {
            // A is in front, and covers half of B.
            a.frame = b.frame.offsetBy(dx: -b.frame.width / 2, dy: 0)
        }
        let shared = scene.shownFrame(a).intersection(scene.shownFrame(b))
        try #require(!shared.isEmpty)
        for x in [0.3, 0.5, 0.7] { await move(to: CGPoint(x: shared.minX + shared.width * x, y: shared.midY)) }
        if isEnlarged {
            scene.esc()
        } else {
            a.frame = documentFrame
        }
        await move(to: scene.center(b.surface))
        try #require(await waitUntil { !shell.typed.isEmpty })
        #expect(shell.typed.components(separatedBy: "\u{1B}[").count == 2)
    }

    @Test func `a program that stops in the middle of a long line loses none of it`() async throws {
        let (scene, a, _) = try await scene()
        let line = (0..<30).map { String($0 + 100) }.joined()
        func shows(_ frameView: TerminalFrameView, columns: Int) async -> Bool {
            await waitUntil { frameView.columns == columns && frameView.text.replacing("\n", with: "").contains(line) }
        }
        try await enlarge(scene, a)
        scene.service.shells[0].emit("\r\n" + line)
        #expect(await shows(a, columns: Scene.enlargedGrid.columns))
        scene.esc()
        #expect(await shows(a, columns: Scene.grid.columns))
        // What the service has.
        let reopened = await scene.reopen(), copy = try #require(reopened.canvas.frameView(a.id))
        #expect(await shows(copy, columns: Scene.grid.columns))
        reopened.click(copy.enlargeButton)
        #expect(await shows(copy, columns: Scene.enlargedGrid.columns))
        #expect(copy.text.contains(line))
    }

    @Test func `a double click on the text selects the word, on the canvas and enlarged`() async throws {
        let (scene, a, _) = try await scene()
        scene.service.shells[0].emit("\u{1B}[H\u{1B}[2Jum exemplo aqui")
        try #require(await waitUntil { a.text.contains("exemplo") })
        for isEnlarged in [false, true] {
            if isEnlarged { try await enlarge(scene, a) }
            scene.clipboard.text = nil
            // The sixth column of the first line.
            scene.doubleClick(a.surface.convert(CGPoint(x: 19 + 5 * 8 + 4, y: 2 + 9), to: scene.canvas))
            a.surface.screen.copy(self)
            #expect(scene.clipboard.text == "exemplo")
            #expect((scene.canvas.enlarged != nil) == isEnlarged)
        }
    }

    @Test func `the second click of a double one on the icon does nothing more`() async throws {
        let (scene, a, b) = try await scene()
        scene.doubleClick(scene.center(a.enlargeButton))
        #expect(scene.canvas.enlarged === a && !a.surface.screen.wasUsed)
        // On the way back, the header of the other terminal comes under the pointer.
        let icon = scene.center(a.enlargeButton)
        scene.canvas.show(Camera(origin: CGPoint(x: b.frame.midX - icon.x, y: b.frame.minY + 10 - icon.y)))
        scene.doubleClick(icon)
        #expect(scene.canvas.enlarged == nil && a.isFocused)
    }

    // MARK: Window

    @Test func `with the window the frame changes at once, and the grid, only at the end`() async throws {
        let (scene, a, _) = try await scene()
        try await enlarge(scene, a)
        let shell = scene.service.shells[0]
        // While the person drags the edge, the canvas tells no one.
        let onResize = scene.canvas.onResize
        scene.canvas.onResize = nil
        for size in [CGSize(width: 1000, height: 740), CGSize(width: 900, height: 730), CGSize(width: 920, height: 700)] {
            scene.window.setContentSize(size)
            #expect(scene.shownFrame(a) == CGRect(x: 32, y: 84, width: size.width - 64, height: size.height - 116))
        }
        scene.canvas.onResize = onResize
        #expect(shell.resizes == 1 && a.columns == Scene.enlargedGrid.columns)
        scene.canvas.viewDidEndLiveResize()
        #expect(await waitUntil { a.columns == 102 && a.rows == 25 })
        #expect(shell.resizes == 2)
        scene.esc()
        #expect(isBack(scene) && a.frame == documentFrame)
        #expect(await waitUntil { a.columns == Scene.grid.columns && a.rows == Scene.grid.rows })
    }

    // MARK: Other events

    enum Close: CaseIterable { case button, shortcut, shortcutWithoutKeyboard, exit }

    @Test(arguments: Close.allCases)
    func `closing the enlarged terminal brings the canvas back`(close: Close) async throws {
        let (scene, a, b) = try await scene()
        try await enlarge(scene, a)
        switch close {
        case .button: scene.click(a.closeButton)
        case .shortcut: scene.window.closeTerminal(nil)
        case .shortcutWithoutKeyboard:
            scene.click(at: CGPoint(x: 600, y: 760))
            scene.window.closeTerminal(nil)
        case .exit: scene.service.shells[0].exit()
        }
        #expect(await waitUntil { scene.canvas.frameViews == [b] })
        #expect(isBack(scene))
        #expect(scene.shownFrame(b).width < 300)
    }

    @Test(arguments: [true, false])
    func `the question of a busy terminal comes over it, and Cancelar keeps it enlarged`(byButton: Bool) async throws {
        let (scene, a, _) = try await scene()
        try await enlarge(scene, a)
        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        if byButton { scene.click(a.closeButton) } else { scene.window.closeTerminal(nil) }
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(!a.isOutlined)
        scene.click(try #require(scene.canvas.dialog).cancelButton)
        #expect(scene.canvas.dialog == nil && scene.canvas.enlarged === a && a.isFocused)
        #expect(scene.shownFrame(a) == enlargedFrame && !scene.service.shells[0].terminated)
    }

    @Test func `another terminal that ends or opens changes only the canvas behind`() async throws {
        let (scene, a, b) = try await scene()
        // The service takes its time to open the third.
        scene.service.holdsOpening = true
        scene.drawArea(CGRect(x: 600, y: 400, width: 300, height: 200))
        await Task.yield()
        scene.click(a.enlargeButton)
        #expect(scene.canvas.enlarged === a)
        scene.service.gate.signal()
        try #require(await waitUntil { scene.canvas.frameViews.count == 3 })
        let third = try #require(scene.canvas.frameViews.first { $0 !== a && $0 !== b })
        #expect(third.isHidden && a.isFocused && scene.canvas.enlarged === a)
        scene.service.shells[1].exit()
        #expect(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(a.isFocused && scene.canvas.enlarged === a && scene.shownFrame(a) == enlargedFrame)
        scene.esc()
        #expect(isBack(scene) && scene.canvas.frameViews.count == 2)
    }

    @Test func `a slow service leaves the old grid in the new frame until it answers`() async throws {
        let relay = ResizeRelay(), service = TestService()
        let (scene, a, _) = try await scene(service) { try await relay.connect(to: service) }
        for answer in [ResizeRelay.Answer.hold, .refuse] {
            await relay.set(answer)
            let before = await relay.requests
            scene.click(a.enlargeButton)
            #expect(scene.shownFrame(a) == enlargedFrame)
            try #require(await waitUntil { await relay.requests == before + 1 })
            // Goes through the same relay, so what came before it has arrived.
            service.shells[0].emit("after\r\n")
            try #require(await waitUntil { a.text.contains("after") })
            #expect(a.columns == Scene.grid.columns && a.rows == Scene.grid.rows && a.state.grid == Scene.grid)
            await relay.set(.pass)
            if answer == .hold { #expect(await waitUntil { a.columns == Scene.enlargedGrid.columns && a.rows == Scene.enlargedGrid.rows }) }
            scene.esc()
            #expect(await waitUntil { a.columns == Scene.grid.columns && a.rows == Scene.grid.rows })
            service.shells[0].emit("\u{1B}[H\u{1B}[2J")
            try #require(await waitUntil { !a.text.contains("after") })
        }
    }

    @Test func `when the service goes down the canvas comes back, and then the terminals with their grid`() async throws {
        let service = RestartingService()
        let (scene, a, b) = try await scene(service.current, connect: service.connect)
        try await enlarge(scene, a)
        let before = try Data(contentsOf: scene.json)
        service.isDown = true
        service.current.crash()
        _ = try await scene.notice("Reconectando…")
        #expect(isBack(scene) && scene.canvas.frameViews == [b, a] && a.frame == documentFrame)

        // Nothing holds the frame that waits, and the one that takes its place is on the canvas.
        scene.click(a.enlargeButton)
        #expect(scene.canvas.enlarged === a)
        service.isDown = false
        try #require(await waitUntil { scene.canvas.notice == nil })
        let returned = try #require(scene.canvas.frameView(a.id))
        #expect(isBack(scene) && returned !== a && returned.frame == documentFrame && returned.state.pid == a.state.pid)
        #expect(await waitUntil { returned.columns == Scene.grid.columns && returned.rows == Scene.grid.rows && returned.lastLine == 200 })
        #expect(try Data(contentsOf: scene.json) == before)
    }

    @Test func `ending everything enlarged brings the terminal back on the canvas, with its grid and its text`() async throws {
        let service = RestartingService()
        let (scene, a, _) = try await scene(service.current, connect: service.connect)
        try await enlarge(scene, a)
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        service.crash()
        let reopened = Scene(base: scene.base, connect: service.connect)
        await reopened.controller.start()
        let frameView = try #require(reopened.canvas.frameView(a.id))
        #expect(isBack(reopened) && frameView.frame == documentFrame && frameView.state.pid != a.state.pid)
        #expect(await waitUntil {
            frameView.columns == Scene.grid.columns && frameView.rows == Scene.grid.rows && frameView.lastLine == 200 && frameView.text.contains("Sessão restaurada")
        })
    }

    /// Killed, the window has no time to ask for the old grid.
    @Test(arguments: [true, false])
    func `leaving the app enlarged gives the program its grid back`(killed: Bool) async throws {
        let (scene, a, _) = try await scene()
        try await enlarge(scene, a)
        let shell = scene.service.shells[0], pid = a.state.pid
        let reopened: Scene
        if killed {
            scene.service.crash()
            reopened = Scene(service: scene.service, base: scene.base)
            await reopened.controller.start()
        } else {
            scene.controller.shutDown()
            #expect(await waitUntil { shell.resizes == 2 })
            reopened = await scene.reopen()
        }
        let frameView = try #require(reopened.canvas.frameView(a.id))
        #expect(isBack(reopened) && frameView.frame == documentFrame && frameView.state.pid == pid)
        #expect(await waitUntil { frameView.columns == Scene.grid.columns && frameView.rows == Scene.grid.rows && frameView.lastLine == 200 })
        #expect(shell.resizes == 2)
        #expect(scene.service.shells[1].resizes == 0)
    }

    @Test(.enabled(if: hasPTY)) func `a real shell goes there and back with the same process`() async throws {
        let (scene, a, _) = try await scene(TestService(realShell: ()))
        let pid = a.state.pid
        // Apart from the macros, which would write what the shell printed in the log.
        func answers(_ size: String, _ mark: String) async -> Bool {
            scene.type("echo \"\(mark)<$(stty size) $$>\"")
            return await waitUntil { a.text.contains("\(mark)<\(size) \(pid)>") }
        }
        let before = await answers("13 62", "a")
        #expect(before)
        scene.click(a.enlargeButton)
        try #require(await waitUntil { a.columns == Scene.enlargedGrid.columns })
        let enlarged = await answers("30 127", "b")
        #expect(enlarged)
        scene.click(scene.canvas.exitButton)
        try #require(await waitUntil { a.columns == Scene.grid.columns })
        let after = await answers("13 62", "c")
        #expect(after)
        #expect(isBack(scene))
    }
}
