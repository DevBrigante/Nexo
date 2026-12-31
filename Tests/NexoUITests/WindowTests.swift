import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

/// Stands between the window and the service, and lets the test choose which request to open a terminal gets there first.
private actor OpenRelay {
    private var isHolding = false
    /// In the order the window sent them. The released ones stay here.
    private(set) var held: [Frame] = []
    private var far: Channel?

    func hold() { isHolding = true }
    func release(_ index: Int) { far?.send(held[index]) }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        self.far = far
        Task {
            while let frame = try? await near.next() {
                if isHolding, frame.kind == .control, case .open? = try? Message.readCall(frame.body).request {
                    held.append(frame)
                } else {
                    far.send(frame)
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
@Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenTests {
    @Test(arguments: [
        // Down and to the right, up and to the left, and the two mixed.
        (100, 120, 700, 520, CGRect(x: 100, y: 120, width: 600, height: 400), CGRect(x: 100, y: 120, width: 600, height: 400), Grid(columns: 70, rows: 16)),
        (700, 520, 100, 120, CGRect(x: 100, y: 120, width: 600, height: 400), CGRect(x: 100, y: 120, width: 600, height: 400), Grid(columns: 70, rows: 16)),
        (100, 520, 700, 120, CGRect(x: 100, y: 120, width: 600, height: 400), CGRect(x: 100, y: 120, width: 600, height: 400), Grid(columns: 70, rows: 16)),
        // Smaller than the minimum: the preview matches the stroke and grows only on release.
        (600, 400, 610, 410, CGRect(x: 600, y: 400, width: 10, height: 10), CGRect(x: 600, y: 400, width: 140, height: 130), Grid(columns: 12, rows: 2)),
        (600, 400, 590, 390, CGRect(x: 590, y: 390, width: 10, height: 10), CGRect(x: 460, y: 270, width: 140, height: 130), Grid(columns: 12, rows: 2)),
        // Past the window and over its header, the area stays on the desk.
        (900, 700, 1300, 900, CGRect(x: 900, y: 700, width: 204, height: 64), CGRect(x: 900, y: 634, width: 204, height: 130), Grid(columns: 20, rows: 2)),
        (800, 400, 400, 20, CGRect(x: 400, y: 72, width: 400, height: 328), CGRect(x: 400, y: 72, width: 400, height: 328), Grid(columns: 45, rows: 12)),
    ] as [(CGFloat, CGFloat, CGFloat, CGFloat, CGRect, CGRect, Grid)])
    func `the terminal takes exactly the area that was drawn`(
        x: CGFloat, y: CGFloat, endX: CGFloat, endY: CGFloat, previewArea: CGRect, area: CGRect, grid: Grid
    ) async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pickTool()
        #expect(scene.canvas.createButton.isOpen)
        scene.mouse(.leftMouseDown, x, y)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseDragged, endX, endY)
        #expect(scene.canvas.preview?.frame == previewArea)
        #expect(scene.canvas.preview?.name.text == "Terminal" && scene.canvas.preview?.showsName == (previewArea.height > 60))
        if previewArea.height >= Metrics.TerminalPreview.minHeightForText && previewArea.width >= 60 {
            #expect(scene.canvas.preview?.folder.text == "~")
        }
        #expect(scene.canvas.frameViews.isEmpty)

        scene.mouse(.leftMouseUp, endX, endY)
        #expect(scene.canvas.preview == nil)
        #expect(!scene.canvas.isToolActive)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.frame) == [area] })
        #expect(scene.service.shells.count == 1)
        #expect(scene.canvas.frameViews.first?.isFocused == true)
        #expect(scene.canvas.frameViews.first?.state.grid == grid)
        scene.key("a")
        #expect(await waitUntil { scene.service.shells[0].typed == "a" })
    }

    enum AbortedGesture: CaseIterable {
        case iconAgain, esc, escWhileDrawing, otherApp, otherAppWhileDrawing
    }

    @Test(arguments: AbortedGesture.allCases)
    func `the tool turns off without creating anything`(scenario: AbortedGesture) async throws {
        let scene = Scene()
        await scene.controller.start()
        let button = scene.canvas.createButton
        scene.pickTool()
        #expect(scene.canvas.isToolActive && button.isOpen)
        if scenario == .escWhileDrawing || scenario == .otherAppWhileDrawing {
            scene.mouse(.leftMouseDown, 300, 300)
            scene.mouse(.leftMouseDragged, 700, 600)
            #expect(scene.canvas.preview != nil)
        }
        switch scenario {
        case .iconAgain: scene.pickTool()
        case .esc, .escWhileDrawing: scene.esc()
        case .otherApp, .otherAppWhileDrawing:
            scene.leaveFront()
        }
        #expect(!scene.canvas.isToolActive && !button.isOpen)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseDragged, 720, 620)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 720, 620)
        // A drawing afterwards shows that no earlier one was left pending.
        try await scene.open()
        #expect(scene.service.shells.count == 1)
        #expect(scene.controller.document.nodes.count == 1)
    }

    @Test func `a click on the canvas creates nothing and keeps the tool`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pickTool()
        for distance in [0, 4] as [CGFloat] {
            scene.mouse(.leftMouseDown, 300, 300)
            scene.mouse(.leftMouseDragged, 300 + distance, 300)
            #expect(scene.canvas.preview == nil)
            scene.mouse(.leftMouseUp, 300 + distance, 300)
            #expect(scene.canvas.isToolActive)
        }
        scene.mouse(.leftMouseDown, 300, 300)
        scene.mouse(.leftMouseDragged, 305, 300)
        #expect(scene.canvas.preview != nil)
        scene.mouse(.leftMouseUp, 305, 300)
        #expect(await waitUntil { scene.canvas.frameViews.count == 1 })
        #expect(scene.service.shells.count == 1)
    }

    @Test func `dragging the button that creates, or starting beside it, draws nothing`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let icon = Scene.icon
        scene.mouse(.leftMouseDown, icon.x, icon.y)
        scene.mouse(.leftMouseDragged, 560, 300)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 560, 300)
        #expect(!scene.canvas.isToolActive)

        scene.pickTool()
        // On the rail, out of its buttons.
        scene.mouse(.leftMouseDown, 48, 400)
        scene.mouse(.leftMouseDragged, 300, 300)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 300, 300)
        #expect(scene.canvas.isToolActive)
        try await scene.open(pickingTool: false)
        #expect(scene.service.shells.count == 1)
    }

    @Test func `a drawing may start over a terminal, which gets neither the click nor the Esc`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let below = try await scene.open(at: 100, 100)
        let other = try await scene.open(at: 500, 400)
        let shell = scene.service.shells[0]
        shell.emit("\u{1B}[?1000h\u{1B}[?1006hready")
        try #require(await waitUntil { below.text.contains("ready") })
        scene.pickTool()
        scene.mouse(.leftMouseDown, 200, 200)
        scene.mouse(.leftMouseDragged, 600, 420)
        #expect(scene.canvas.preview?.frame == CGRect(x: 200, y: 200, width: 400, height: 220))
        #expect(other.isFocused && !below.isFocused)
        scene.esc()
        scene.mouse(.leftMouseUp, 600, 420)
        #expect(scene.canvas.frameViews == [below, other])

        try await scene.open(at: 200, 200)
        #expect(shell.typed.isEmpty)
        #expect(scene.service.shells[1].typed.isEmpty)
    }

    @Test func `the question turns the tool off, and the icon does nothing behind it`() async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open()
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.pickTool()
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(!scene.canvas.isToolActive)
        scene.pickTool()
        _ = scene.canvas.createButton.accessibilityPerformPress()
        #expect(!scene.canvas.isToolActive && scene.canvas.createMenu == nil)
    }

    @Test func `VoiceOver finds the tool in the menu of the button that creates, and turns it on`() throws {
        let scene = Scene()
        let button = scene.canvas.createButton
        #expect(button.isAccessibilityElement() && button.accessibilityRole() == .button)
        #expect(button.accessibilityLabel() == "Criar" && button.accessibilityValue() == nil)
        #expect(!button.isAccessibilityExpanded())
        #expect(button.accessibilityPerformPress())
        #expect(button.isAccessibilityExpanded())

        let item = try #require(scene.canvas.createMenu?.item(.terminal))
        #expect(item.isAccessibilityElement() && item.accessibilityRole() == .menuItem)
        #expect(item.accessibilityLabel() == "Terminal")
        #expect(item.accessibilityHelp() == "Clique e arraste no canvas para desenhar a área de um terminal")
        #expect(item.accessibilityPerformPress())
        #expect(scene.canvas.isToolActive && scene.canvas.createMenu == nil)
        #expect(!button.isAccessibilityExpanded() && button.accessibilityValue() as? String == "Terminal")
        #expect(button.accessibilityPerformPress())
        #expect(!scene.canvas.isToolActive && button.accessibilityValue() == nil)
    }

    @Test func `the frame waits for the service to confirm`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.service.holdsOpening = true
        scene.drawArea()
        try await Task.sleep(for: .milliseconds(200))
        #expect(scene.canvas.frameViews.isEmpty)
        #expect(scene.controller.document.nodes.isEmpty)
        #expect(scene.layoutFile.read() == .missing)
        scene.service.gate.signal()
        #expect(await waitUntil { scene.canvas.frameViews.count == 1 })
    }

    enum WhileOpening: CaseIterable { case terminalInUseClicked, canvasClicked, enlargedAndBack, nothing }

    @Test(arguments: WhileOpening.allCases)
    func `a terminal that takes time to open gets the keyboard only if the person chose nothing else`(
        gesture: WhileOpening
    ) async throws {
        let scene = Scene()
        await scene.controller.start()
        let first = try await scene.open(at: 100, 83)
        scene.service.holdsOpening = true
        scene.drawArea(CGRect(x: 600, y: 450, width: 300, height: 200))
        switch gesture {
        case .terminalInUseClicked:
            scene.click(first.surface)
            scene.key("a")
        case .canvasClicked: scene.click(at: Scene.empty)
        case .enlargedAndBack:
            scene.click(first.enlargeButton)
            try #require(scene.canvas.enlarged === first)
            scene.esc()
            try #require(scene.canvas.enlarged == nil)
        case .nothing: break
        }
        scene.service.gate.signal()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })

        let new = try #require(scene.canvas.frameViews.last)
        #expect(new !== first && new.frame == CGRect(x: 600, y: 450, width: 300, height: 200))
        let focused: [TerminalFrameView] = switch gesture {
        case .terminalInUseClicked, .enlargedAndBack: [first]
        case .canvasClicked: []
        case .nothing: [new]
        }
        #expect(scene.canvas.frameViews.filter(\.isFocused) == focused)
        scene.key("b")
        scene.key("c")
        // What was typed before would have arrived first.
        for frameView in [first, new] {
            scene.click(frameView.surface)
            scene.key("z")
        }
        let shells = scene.service.shells
        #expect(await waitUntil { shells.allSatisfy { $0.typed.hasSuffix("z") } })
        let typed = switch gesture {
        case .terminalInUseClicked: ["abcz", "z"]
        case .enlargedAndBack: ["bcz", "z"]
        case .canvasClicked: ["z", "z"]
        case .nothing: ["z", "bcz"]
        }
        #expect(shells.map(\.typed) == typed)
    }

    /// The service opens both at the same time, and either may be ready first.
    @Test(arguments: [[0, 1], [1, 0]])
    func `of two terminals drawn in a row, the keyboard goes to the last one`(arrival: [Int]) async throws {
        let relay = OpenRelay(), service = TestService()
        let scene = Scene(service: service) { try await relay.connect(to: service) }
        await scene.controller.start()
        let inUse = try await scene.open(at: 100, 83)
        await relay.hold()
        let areas = [CGRect(x: 600, y: 450, width: 300, height: 200), CGRect(x: 600, y: 100, width: 300, height: 200)]
        for (index, area) in areas.enumerated() {
            scene.drawArea(area)
            // So that the requests are held in the order of the drawings.
            try #require(await waitUntil { await relay.held.count == index + 1 })
        }

        var lastHasArrived = false
        for (count, index) in arrival.enumerated() {
            await relay.release(index)
            try #require(await waitUntil { scene.canvas.frameViews.count == count + 2 })
            #expect(scene.canvas.frameViews.last?.frame == areas[index])
            if index == 1 { lastHasArrived = true }
            let focused = scene.canvas.frameViews.filter(\.isFocused).map(\.frame)
            #expect(focused == [lastHasArrived ? areas[1] : inUse.frame])
        }
    }

    @Test func `a shell that fails to open shows the notice, and Voltar dismisses it`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.service.refusesToOpen = true
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.notice != nil })
        #expect(scene.canvas.notice?.text.text == "O Mac não conseguiu abrir o shell configurado.")
        #expect(scene.canvas.notice?.button?.label.text == "Voltar")
        #expect(scene.canvas.frameViews.isEmpty)
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(scene.canvas.notice == nil)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct CloseTests {
    @Test func `an idle terminal closes without asking`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.click(frameView.closeButton)
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(scene.canvas.dialog == nil)
        #expect(scene.service.shells[0].terminated)
        #expect(scene.layoutFile.read() == .current(CanvasDocument(id: Scene.project)))
    }

    /// With the shell in front, the header has nothing to show about it.
    @Test func `a job behind the shell brings the question, and the frame goes on showing the shell`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.service.shells[0].job = .program(name: "npm", agent: nil)
        scene.service.shells[0].folder = "/private/tmp/projects/api"
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.text.text == "npm está em execução na pasta api.")
        #expect(frameView.state.program == nil && frameView.state.agent == nil)
        #expect(!scene.service.shells[0].terminated)
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { scene.service.shells[0].terminated })
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
    }

    enum Answer: CaseIterable {
        case cancel, x, esc, enter
    }

    @Test(arguments: Answer.allCases)
    func `only the red button interrupts the task`(answer: Answer) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.service.shells[0].folder = "/private/tmp/projects/api"
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        let dialog = try #require(scene.canvas.dialog)
        scene.window.layoutIfNeeded()
        #expect(dialog.title.text == "Fechar este terminal?")
        #expect(dialog.text.text == "npm está em execução na pasta api.")
        #expect(dialog.secondary.text == "Fechar interrompe a tarefa.")
        #expect(dialog.cancelButton.label.text == "Cancelar")
        #expect(dialog.confirmButton.label.text == "Fechar terminal")

        switch answer {
        case .cancel: scene.click(dialog.cancelButton)
        case .x: scene.click(dialog.closeButton)
        case .esc: scene.esc()
        case .enter:
            scene.key("\r", code: 36)
            #expect(scene.canvas.dialog === dialog)
            scene.esc()
        }
        #expect(scene.canvas.dialog == nil)
        #expect(frameView.isFocused)
        #expect(!scene.service.shells[0].terminated)
        #expect(scene.service.shells[0].typed.isEmpty)

        scene.click(frameView.closeButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.dialog?.confirmButton))
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(scene.service.shells[0].terminated)
    }

    @Test func `if the shell exits while the question is open, the question goes away too`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let other = try await scene.open(at: 100, 83)
        try await scene.open(at: 430, 383)
        scene.service.shells[1].inForeground = .unknown
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.dialog?.text.text == "Um programa está em execução na pasta ~.")
        scene.service.shells[1].exit()
        #expect(await waitUntil { scene.canvas.dialog == nil })
        #expect(scene.canvas.frameViews.map(\.id) == [other.id])
    }

    /// The focus blue of the light theme, as it looks through the dialog overlay.
    private static var blueUnderDialog: ColorValue {
        let blue = Tokens.of(.light).blue, overlay = Tokens.of(.light).dialogOverlay
        func mix(_ below: UInt8, _ above: UInt8) -> UInt8 {
            UInt8((CGFloat(below) * (1 - overlay.alpha) + CGFloat(above) * overlay.alpha).rounded())
        }
        return ColorValue(r: mix(blue.r, overlay.color.r), g: mix(blue.g, overlay.color.g), b: mix(blue.b, overlay.color.b))
    }

    private func withDialog() async throws -> (Scene, TerminalFrameView, DialogView) {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        return (scene, frameView, try #require(scene.canvas.dialog))
    }

    @Test func `Tab goes between the two buttons, and Space presses the one in focus`() async throws {
        let (scene, frameView, dialog) = try await withDialog()
        func inFocus() -> [Bool] { [dialog.cancelButton, dialog.confirmButton].map { scene.window.firstResponder === $0 } }
        #expect(inFocus() == [true, false])
        for (key, modifiers) in [("\t", []), ("\u{19}", .shift)] as [(String, NSEvent.ModifierFlags)] {
            scene.key(key, modifiers, code: 48)
            #expect(inFocus() == [false, true])
            scene.key(key, modifiers, code: 48)
            #expect(inFocus() == [true, false])
        }
        scene.key(" ", code: 49)
        #expect(scene.canvas.dialog == nil)
        #expect(frameView.isFocused)
        #expect(!scene.service.shells[0].terminated)

        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.key("\t", code: 48)
        scene.key(" ", code: 49)
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(scene.service.shells[0].terminated)
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    @Test func `Return confirms nothing, and no key reaches the terminal behind the question`() async throws {
        let (scene, frameView, dialog) = try await withDialog()
        for tabs in 0...1 {
            if tabs == 1 { scene.key("\t", code: 48) }
            scene.key("\r", code: 36)
            // Enter, on the numeric keypad.
            scene.key("\u{03}", .numericPad, code: 76)
            scene.key("a")
            scene.key("\u{03}", without: "c", .control, code: 8)
            #expect(scene.canvas.dialog === dialog)
        }
        // So a click outside the buttons does not take the focus away from them.
        #expect(!dialog.acceptsFirstResponder && !dialog.card.acceptsFirstResponder)
        scene.esc()
        #expect(scene.canvas.dialog == nil)
        #expect(frameView.isFocused)
        #expect(!scene.service.shells[0].terminated)
        scene.key("b")
        #expect(await waitUntil { scene.service.shells[0].typed == "b" })
    }

    @Test(arguments: Theme.allCases)
    func `the button in focus has a ring around it`(theme: Theme) async throws {
        let (scene, _, dialog) = try await withDialog()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let tokens = Tokens.of(theme)
        func ringed(_ image: NSBitmapImageRep) -> [Bool] {
            [dialog.cancelButton, dialog.confirmButton].map {
                let frame = scene.canvas.convert($0.bounds, from: $0)
                return image.color(Int(frame.midX), Int(frame.minY) - 3).isClose(tokens.accent)
            }
        }
        /// The four edges of the button, and what is between it and the ring.
        func cancelEdges(_ image: NSBitmapImageRep) -> (button: [ColorValue], gap: ColorValue) {
            let frame = scene.canvas.convert(dialog.cancelButton.bounds, from: dialog.cancelButton)
            let edges = [
                image.color(Int(frame.midX), Int(frame.minY)), image.color(Int(frame.midX), Int(frame.maxY) - 1),
                image.color(Int(frame.minX), Int(frame.midY)), image.color(Int(frame.maxX) - 1, Int(frame.midY)),
            ]
            return (edges, image.color(Int(frame.midX), Int(frame.minY) - 1))
        }
        let focused = try scene.screenshot()
        #expect(ringed(focused) == [true, false])
        scene.key("\t", code: 48)
        let unfocused = try scene.screenshot()
        #expect(ringed(unfocused) == [false, true])
        // The ring is apart from the button, and changes nothing in it.
        #expect(zip(cancelEdges(focused).button, cancelEdges(unfocused).button).allSatisfy { $0.isClose($1) })
        #expect(cancelEdges(focused).button.allSatisfy { !$0.isClose(tokens.accent) })
        #expect(cancelEdges(focused).gap.isClose(cancelEdges(unfocused).gap))
        scene.key("\t", code: 48)
        let focusedAgain = try scene.screenshot()
        #expect(ringed(focusedAgain) == [true, false])
        #expect(zip(cancelEdges(focusedAgain).button, cancelEdges(unfocused).button).allSatisfy { $0.isClose($1) })
        #expect(cancelEdges(focusedAgain).button.allSatisfy { !$0.isClose(tokens.accent) })
        #expect(cancelEdges(focusedAgain).gap.isClose(cancelEdges(unfocused).gap))
    }

    @Test func `VoiceOver finds a modal dialog with its two buttons`() async throws {
        let (scene, _, dialog) = try await withDialog()
        #expect(dialog.isAccessibilityElement())
        #expect(dialog.isAccessibilityModal())
        #expect(dialog.accessibilitySubrole() == .dialog)
        #expect(dialog.accessibilityLabel() == "Fechar este terminal?")
        let children = NSAccessibility.unignoredChildren(from: dialog.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        let buttons = children.filter { $0.accessibilityRole() == .button }
        #expect(buttons == [dialog.cancelButton, dialog.confirmButton])
        #expect(buttons.map { $0.accessibilityLabel() } == ["Cancelar", "Fechar terminal"])
        #expect(buttons.map { $0.isAccessibilityFocused() } == [true, false])
        scene.key("\t", code: 48)
        #expect(buttons.map { $0.isAccessibilityFocused() } == [false, true])
        let texts = children.compactMap { ($0 as? TextLabel)?.text }
        #expect(texts.contains("npm está em execução na pasta ~."))
    }

    enum DialogEnd: CaseIterable {
        case cancelled, confirmed, shellExited
    }

    @Test(arguments: DialogEnd.allCases)
    func `the keyboard goes back to the terminal in use when the question ends`(end: DialogEnd) async throws {
        let scene = Scene()
        await scene.controller.start()
        let busy = try await scene.open(at: 100, 83)
        let inUse = try await scene.open(at: 430, 383)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.click(busy.closeButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        // The terminal in question rises above the veil with a text-colored outline, and no terminal shows the blue ring.
        #expect(!inUse.isFocused && !inUse.isOutlined)
        #expect(busy.isDialogTarget && busy.isOutlined)
        #expect(scene.canvas.highlightedFrame === busy)
        scene.window.closeTerminal(nil)
        let dialog = try #require(scene.canvas.dialog)
        let screenshot = try scene.screenshot()
        #expect(screenshot.color(98, 250).isClose(Tokens.of(.light).text))
        #expect(!screenshot.color(428, 600).isClose(Self.blueUnderDialog))
        #expect(!screenshot.color(428, 600).isClose(Tokens.of(.light).blue))
        switch end {
        case .cancelled: scene.click(dialog.cancelButton)
        case .confirmed: scene.click(dialog.confirmButton)
        case .shellExited: scene.service.shells[0].exit()
        }
        let remaining = end == .cancelled ? 2 : 1
        #expect(await waitUntil { scene.canvas.dialog == nil && scene.canvas.frameViews.count == remaining })
        #expect(scene.window.firstResponder === inUse.surface.screen)
        #expect(inUse.isFocused)
        scene.key("a")
        #expect(await waitUntil { scene.service.shells[1].typed == "a" })
        #expect(!scene.service.shells[1].terminated)
        // The outline follows the keyboard again.
        scene.click(at: Scene.empty)
        #expect(!inUse.isOutlined)
    }

    @Test func `without a focused terminal the shortcut does nothing`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.click(at: Scene.empty)
        #expect(!frameView.isFocused)
        scene.window.closeTerminal(nil)
        scene.service.shells[0].emit("still here")
        #expect(await waitUntil { frameView.text.contains("still here") })
        #expect(scene.canvas.frameViews.count == 1)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct CanvasTerminalTests {
    @Test func `reopening brings back the place, the order and the screen`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let a = try await scene.open(at: 100, 120)
        try await scene.open(at: 400, 300)
        scene.service.shells[0].emit("\r\ntext from A")
        #expect(await waitUntil { a.text.contains("text from A") })
        // Clicking the one behind brings it to the front, and that is remembered too.
        scene.mouse(.leftMouseDown, 110, 130)
        scene.mouse(.leftMouseUp, 110, 130)
        let before = scene.canvas.frameViews
        #expect(before.last === a)

        let reopened = await scene.reopen()
        #expect(reopened.canvas.frameViews.map(\.id) == before.map(\.id))
        #expect(reopened.canvas.frameViews.map(\.frame) == before.map(\.frame))
        #expect(reopened.canvas.frameViews.map(\.state.pid) == before.map(\.state.pid))
        #expect(reopened.canvas.frameViews.last?.frame == CGRect(x: 100, y: 120, width: 540, height: 342))
        #expect(await waitUntil { reopened.canvas.frameViews.last?.text.contains("text from A") == true })
        #expect(reopened.canvas.frameViews.last?.isFocused == true)
        #expect(scene.service.shells.count == 2)
    }

    @Test func `the header has the shell and the footer follows the folder`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        let shell = scene.service.shells[0]
        #expect(frameView.name.text == "zsh")
        #expect(frameView.folder.text == "~")

        shell.inForeground = .program(name: "claude", agent: nil)
        shell.folder = Scene.home + "/projects/api"
        shell.emit("\u{1B}]0;Codex\u{07}\u{1B}]2;Codex\u{07}")
        // The limit of 3 seconds is of the service, and its own tests measure it.
        #expect(await waitUntil { frameView.folder.text == "~/projects/api" })
        #expect(frameView.name.text == "zsh")
        #expect(scene.window.title == AppChannel.current.name)

        shell.folder = Scene.home + "/start/" + String(repeating: "long-folder/", count: 12) + "end"
        #expect(await waitUntil { frameView.folder.text.contains("…") })
        #expect(frameView.folder.text.hasPrefix("~/start/"))
        #expect(frameView.folder.text.hasSuffix("/end"))
        #expect(frameView.folder.naturalWidth <= frameView.folder.frame.width)
    }

    @Test func `the tip shows only with the pointer over the X`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let close = try await scene.open().closeButton
        close.mouseEntered(with: scene.pointer(.mouseEntered, scene.center(close)))
        #expect(close.isHovered)
        #expect(scene.canvas.tip?.text.text == "Fechar terminal")
        close.mouseExited(with: scene.pointer(.mouseExited, .zero))
        #expect(!close.isHovered)
        #expect(scene.canvas.tip == nil)
    }

    @Test func `the tip leaves when the question opens, and does not show behind it`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let close = try await scene.open().closeButton
        let x = scene.center(close)
        close.mouseEntered(with: scene.pointer(.mouseEntered, x))
        try #require(scene.canvas.tip != nil)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.tip == nil && !close.isHovered)
        close.mouseMoved(with: scene.pointer(.mouseMoved, x))
        #expect(scene.canvas.tip == nil && !close.isHovered)
        close.mouseExited(with: scene.pointer(.mouseExited, .zero))
        close.mouseEntered(with: scene.pointer(.mouseEntered, x))
        #expect(scene.canvas.tip == nil && !close.isHovered)
        // The pointer is still over the X, which can be clicked again.
        scene.window.pointer = scene.canvas.convert(x, to: nil)
        scene.esc()
        #expect(scene.canvas.tip != nil && close.isHovered)
    }

    /// As when something else moves the pointer, and macOS tells only of the click.
    @Test func `the X lets go of a pointer that jumped to the answer of the question`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let close = try await scene.open().closeButton
        close.mouseEntered(with: scene.pointer(.mouseEntered, scene.center(close)))
        try #require(close.isHovered && scene.canvas.tip != nil)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")
        let answer = scene.center(dialog.cancelButton)
        scene.window.pointer = scene.canvas.convert(answer, to: nil)
        scene.click(at: answer)
        #expect(scene.canvas.dialog == nil && !close.isHovered && scene.canvas.tip == nil)
    }

    @Test func `the X has no tip where another terminal covers it`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let close = try await scene.open(at: 100, 120).closeButton
        let x = scene.center(close)
        close.mouseEntered(with: scene.pointer(.mouseEntered, x))
        try #require(scene.canvas.tip != nil)
        // The new one starts at the middle of the X, where the pointer is.
        let inFront = try await scene.open(at: x.x, x.y - 17)
        try #require(inFront.frame.minX == x.x)
        #expect(scene.canvas.tip == nil && !close.isHovered)
        for (distance, visible) in [(-6, true), (6, false), (-6, true), (6, false)] as [(CGFloat, Bool)] {
            close.mouseMoved(with: scene.pointer(.mouseMoved, CGPoint(x: x.x + distance, y: x.y)))
            #expect((scene.canvas.tip != nil) == visible && close.isHovered == visible)
        }
        // Without the one in front, the X is in view under the pointer.
        scene.click(inFront.closeButton)
        #expect(await waitUntil { scene.canvas.frameViews.count == 1 })
        #expect(scene.canvas.tip != nil && close.isHovered)
    }

    @Test func `a terminal keeps the grid it already has when the window opens`() async throws {
        let scene = Scene()
        let client = NexoClient(channel: try scene.service.connect()) { _ in }
        defer { client.close() }
        let grid = Grid(columns: 62, rows: 13), id = TerminalID()
        _ = try await client.request(.open(id: id, project: Scene.project, folder: Scene.home, expectedBranch: nil, grid: grid), as: TerminalState.self)
        await scene.controller.start()
        let frameView = try #require(scene.canvas.frameView(id))
        scene.window.layoutIfNeeded()
        #expect(frameView.frame.size == TerminalFrameView.size(for: grid))
        #expect(frameView.state.grid == grid)
        #expect(frameView.surface.screen.terminalDimensions.cols == 62)
        let states = try await client.request(.list, as: Session.self).terminals
        #expect(states.map(\.grid) == [grid])
    }

    @Test func `accents, control keys and pasted text reach the focused program`() async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open(at: 100, 83)
        let frameView = try await scene.open(at: 430, 383)
        let shell = scene.service.shells[1]
        let screen = frameView.surface.screen

        // A dead key stays marked until the letter arrives, and only the result goes to the program.
        screen.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(screen.hasMarkedText())
        screen.insertText("á", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!screen.hasMarkedText())
        scene.esc()
        scene.key("\u{03}", without: "c", .control, code: 8)
        scene.key("\r", code: 36)
        scene.key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126)
        scene.clipboard.text = "one\ntwo\u{1B}[31m"
        screen.paste(self)
        #expect(await waitUntil { shell.typed == "á\u{1B}\u{03}\r\u{1B}[Aone\rtwo[31m" })
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    @Test func `what is typed or pasted before the screen comes back waits for the modes of the shell`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        let shell = scene.service.shells[0]
        // Delimited paste and arrows in application mode, as a shell at its prompt asks for.
        shell.emit("\u{1B}[?2004h\u{1B}[?1hready")
        try #require(await waitUntil { frameView.text.contains("ready") })

        let holder = SnapshotHolder()
        let reopened = await scene.reopen { [service = scene.service] in try await holder.connect(to: service) }
        try #require(await waitUntil { await holder.isHolding })
        let screen = try #require(reopened.window.firstResponder as? TerminalScreenView)
        reopened.key("a")
        reopened.clipboard.text = "echo one\necho two\n"
        screen.paste(self)
        // What counts is the text at the moment of the paste.
        reopened.clipboard.text = "later"
        reopened.key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126)
        screen.insertText("ç", replacementRange: NSRange(location: NSNotFound, length: 0))
        reopened.key("\r", code: 36)

        await holder.release()
        #expect(await waitUntil { shell.typed.hasSuffix("ç\r") })
        #expect(shell.typed == "a\u{1B}[200~echo one\recho two\r\u{1B}[201~\u{1B}OAç\r")
    }

    @Test(arguments: [
        ("\r", "\r", [], 36, "\r"), ("\t", "\t", [], 48, "\t"), ("\u{1B}", "\u{1B}", [], 53, "\u{1B}"),
        ("\u{03}", "c", .control, 8, "\u{03}"), ("\u{F700}", "\u{F700}", [.function, .numericPad], 126, "\u{1B}[A"),
    ] as [(String, String, NSEvent.ModifierFlags, UInt16, String)])
    func `a key that is not text confirms the pending accent and still reaches the program`(
        text: String, plain: String, modifiers: NSEvent.ModifierFlags, code: UInt16, bytes: String
    ) async throws {
        let scene = Scene()
        await scene.controller.start()
        let screen = try await scene.open().surface.screen
        screen.setMarkedText("~", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        scene.key(text, without: plain, modifiers, code: code)
        #expect(!screen.hasMarkedText())
        scene.key("\r", code: 36)
        #expect(await waitUntil { scene.service.shells[0].typed == "~" + bytes + "\r" })
    }

    @Test func `selecting copies the text, and the program cannot reach the clipboard`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.clipboard.text = "my text"
        scene.service.shells[0].emit("\u{1B}]52;c;aW50cnVkZXI=\u{07}\u{1B}[H\u{1B}[2Jcopy this\r\nother")
        try #require(await waitUntil { frameView.text.contains("other") })
        #expect(scene.clipboard.text == "my text")

        let origin = frameView.surface.convert(CGPoint.zero, to: scene.canvas)
        scene.mouse(.leftMouseDown, origin.x + 16, origin.y + 20)
        scene.mouse(.leftMouseDragged, origin.x + 500, origin.y + 20)
        scene.mouse(.leftMouseUp, origin.x + 500, origin.y + 20)
        frameView.surface.screen.copy(self)
        #expect(scene.clipboard.text == "copy this")
    }

    @Test func `only the focused terminal gets the wheel, and Page Up goes to the program`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        let shell = scene.service.shells[0], screen = frameView.surface.screen
        let wheel = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0
        ).flatMap(NSEvent.init(cgEvent:)))
        shell.emit("\u{1B}[?1000h\u{1B}[?1006hready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        // The event comes with a place out of the terminal, and here only the one of the gesture counts.
        let point = scene.center(screen), gesture = try #require(PointerGesture(wheel, at: point))
        #expect(gesture.kind == .scroll(CGSize(width: 0, height: wheel.scrollingDeltaY * 19)))
        scene.click(at: Scene.empty)
        #expect(!frameView.isFocused)
        scene.canvas.navigate(gesture)
        #expect(scene.canvas.camera.origin.y < 0)
        scene.scroll(0, -wheel.scrollingDeltaY * 19)
        scene.click(frameView.folder)
        #expect(shell.typed.isEmpty)
        scene.scroll(0, 19, at: point)
        #expect(await waitUntil { shell.typed.hasPrefix("\u{1B}[<64;") })
        #expect(scene.window.keeps(wheel))

        shell.emit("\u{1B}[?1000l\u{1B}[H\u{1B}[2Joff")
        try #require(await waitUntil { frameView.text.contains("off") })
        // The last wheel is of the terminal too, and what it sent may still be on the way. The letter goes after it.
        scene.key("x")
        scene.key(String(UnicodeScalar(NSPageUpFunctionKey)!), .function, code: 116)
        #expect(await waitUntil { shell.typed.hasSuffix("x\u{1B}[5~") })
    }

    @Test func `the margins belong to the text, and a closed terminal is let go`() async throws {
        let scene = Scene()
        await scene.controller.start()
        weak var screen: TerminalScreenView?
        do {
            let frameView = try await scene.open()
            screen = frameView.surface.screen
            scene.click(at: Scene.empty)
            #expect(!frameView.isFocused)
            let corner = frameView.surface.convert(CGPoint(x: 5, y: 5), to: scene.canvas)
            scene.mouse(.leftMouseDown, corner.x, corner.y)
            scene.mouse(.leftMouseUp, corner.x, corner.y)
            #expect(frameView.isFocused)
            scene.click(frameView.closeButton)
        }
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty && screen == nil })
    }

    @Test func `changing the theme recolors what is already on the screen`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        let block = "\u{1B}[H\u{1B}[41m   \u{1B}[0m\u{1B}[48;2;10;200;30m   \u{1B}[0m"
        scene.service.shells[0].emit(block + "\r\nready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        let fixed = ColorValue(r: 10, g: 200, b: 30)
        let light = try scene.screenshot(frameView.surface)
        #expect(light.color(5, 200).isClose(ColorValue(0xFBFCFE)))
        #expect(frameView.surface.screen.layerBackground == ColorValue(0xFBFCFE))
        #expect(light.color(25, 10).isClose(TerminalPalette.of(.light).ansi[1]))
        #expect(light.color(50, 10).isClose(fixed))

        scene.window.appearance = NSAppearance(named: .darkAqua)
        #expect(await waitUntil { scene.canvas.theme == .dark })
        let dark = try scene.screenshot(frameView.surface)
        #expect(dark.color(5, 200).isClose(ColorValue(0x1B1C21)))
        #expect(frameView.surface.screen.layerBackground == ColorValue(0x1B1C21))
        #expect(dark.color(25, 10).isClose(ColorValue(0xFF8E8E)))
        #expect(dark.color(50, 10).isClose(fixed))

        #expect(await waitUntil {
            scene.service.shells[0].emit("\u{1B}]11;?\u{07}")
            return scene.service.shells[0].typed.hasSuffix("\u{1B}]11;rgb:1b1b/1c1c/2121\u{07}")
        })
        #expect(scene.service.shells.count == 1)
    }

    @Test func `what is typed right after a theme change finds the service already in the new theme`() async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open()
        let shell = scene.service.shells[0]
        shell.answerToTyping = "\u{1B}]11;?\u{07}"
        scene.window.appearance = NSAppearance(named: .darkAqua)
        #expect(scene.canvas.theme == .dark)
        // Nothing waits in between: the key goes out in the same turn as the theme.
        scene.key("\r", code: 36)
        #expect(await waitUntil { shell.typed.hasSuffix("\u{07}") })
        #expect(shell.typed == "\r\u{1B}]11;rgb:1b1b/1c1c/2121\u{07}")
    }
}

@MainActor
@Suite(.serialized)
struct DrawingTests {
    private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) <= 1 }

    @Test(arguments: Theme.allCases)
    func `metrics and colors follow the design`(theme: Theme) async throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        let frameView = try await scene.open()
        let tokens = Tokens.of(theme)

        #expect(scene.canvas.bounds.size == CGSize(width: 1120, height: 780))
        #expect(scene.window.contentMinSize == CGSize(width: 640, height: 480))
        #expect(scene.canvas.desk == CGRect(x: 96, y: 72, width: 1008, height: 692))
        #expect(scene.canvas.toolbar.frame == CGRect(x: 12, y: 72, width: 72, height: 692))
        #expect(scene.canvas.createButton.frame == CGRect(x: 20, y: 80, width: 56, height: 56))
        #expect(scene.canvas.spacesButton.frame == CGRect(x: 22, y: 164, width: 52, height: 52))
        #expect(scene.canvas.searchButton.frame == CGRect(x: 22, y: 224, width: 52, height: 52))
        let map = scene.canvas.toolbar.mapButton
        #expect(scene.canvas.convert(map.bounds, from: map) == CGRect(x: 22, y: 702, width: 52, height: 52))
        let screenshot = try scene.screenshot()
        #expect(Surface.of(.well, theme).paints(screenshot.color(200, 410)) && Surface.of(.well, theme).paints(screenshot.color(48, 410)))
        #expect(Surface.of(.window, theme).paints(screenshot.color(300, 15)) && Surface.of(.window, theme).paints(screenshot.color(90, 410)))
        #expect(Surface.of(.focusedFrame, theme).paints(screenshot.color(500, 288)))
        // From the end of the header on, all of the frame has the color of the terminal.
        for y in [337, 600, 620] { #expect(screenshot.color(600, y).isNear(TerminalPalette.of(theme).background, 1), "\(y)") }
        #expect(screenshot.color(298, 500).isClose(TerminalPalette.of(theme).background))
        #expect(frameView.surface.screen.layerBackground == TerminalPalette.of(theme).background)
        // The one in use has a light in its edge, and no ring.
        #expect(Surface.of(.well, theme).paints(screenshot.color(200, 450)) && !screenshot.color(289, 450).isNear(tokens.accent, 40))
        let shellIcon = CGRect(x: 310, y: 301, width: 20, height: 20), close = CGRect(x: 794, y: 302, width: 18, height: 18)
        #expect(screenshot.has(tokens.blue, in: shellIcon) && !screenshot.has(tokens.frameIcons, in: shellIcon))
        #expect(!screenshot.has(tokens.blue, in: close))

        #expect(frameView.surface.frame == CGRect(x: 1, y: 56, width: 538, height: 252))
        #expect(frameView.focusFrame == CGRect(x: -2, y: -2, width: 544, height: 346))
        #expect(isClose(frameView.closeButton.frame.midX, 540 - 27) && isClose(frameView.closeButton.frame.midY, 28))
        #expect(frameView.closeButton.frame.size == CGSize(width: 28, height: 28))
        #expect(frameView.name.frame.minX == 51 && frameView.folder.frame.minX == 41)

        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.window.layoutIfNeeded()
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.card.frame == CGRect(x: 307, y: 289, width: 506, height: 203))
        #expect(dialog.confirmButton.frame == CGRect(x: 305, y: 133, width: 173, height: 42))
        #expect(dialog.cancelButton.frame == CGRect(x: 173, y: 133, width: 122, height: 42))
        let withDialog = try scene.screenshot()
        #expect(Surface.of(.destructive, theme).paints(withDialog.color(630, 443)))
        #expect(Surface.of(.menu, theme).paints(withDialog.color(400, 480)))
    }

    @Test func `the outline follows the corners of the frame without a gap`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        #expect(frameView.isOutlined && !frameView.hasRing)
        frameView.isSelected = true
        #expect(frameView.hasRing)
        let area = frameView.focusFrame, radius = 28.0
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(area.width), pixelsHigh: Int(area.height), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        // There is nothing behind here but the shadow, so a gap is a pixel that is not opaque.
        frameView.cacheDisplay(in: area, to: image)
        for x in 0..<Int(radius) {
            for y in 0..<Int(radius) {
                let distance = hypot(radius - Double(x) - 0.5, radius - Double(y) - 0.5)
                for (column, row) in [
                    (x, y), (image.pixelsWide - 1 - x, y), (x, image.pixelsHigh - 1 - y),
                    (image.pixelsWide - 1 - x, image.pixelsHigh - 1 - y),
                ] {
                    var pixel = [Int](repeating: 0, count: 4)
                    image.getPixel(&pixel, atX: column, y: row)
                    if distance < radius - 1 { #expect(pixel[3] == 255, "\(column), \(row)") }
                    if distance > radius + 1 { #expect(pixel[3] < 50, "\(column), \(row)") }
                }
            }
        }
    }

    @Test func `the notice has the size and the places of the design`() throws {
        let scene = Scene()
        for kind in [
            CanvasNotice.shellFailedToOpen, .layout(.resizeCancelled), .layout(.undone(.align)),
            .folderLocated(path: "/a", restored: false), .folderMissing("/tmp/a"), .alreadyOpen("app-pedidos"),
        ] {
            scene.canvas.show(notice: kind)
            scene.window.layoutIfNeeded()
            let notice = try #require(scene.canvas.notice), end = notice.text.frame.maxX
            #expect(isClose(notice.frame.midX, 600) && notice.frame.minY == 694 && notice.frame.height == 52, "\(kind)")
            // The icon has 19 points, and 12 after it.
            #expect(notice.text.frame.minX == (kind.icon == nil ? 18 : 49), "\(kind)")
            #expect((kind.icon == nil) == (kind.tone == .neutral), "\(kind)")
            #expect(notice.text.text == kind.text && notice.text.frame.width == notice.text.naturalWidth, "\(kind)")
            #expect((notice.button == nil) == (kind.action == nil))
            guard let button = notice.button else {
                #expect(notice.frame.width == end + 18, "\(kind)")
                continue
            }
            button.layoutSubtreeIfNeeded()
            // 14 points to each side of its text. All the end of the notice takes the click.
            #expect(button.label.frame.width == button.label.naturalWidth + 28 && button.label.frame.minX == 12, "\(kind)")
            #expect(button.frame.minX == end && button.frame.maxX == notice.frame.width && button.frame.height == 52, "\(kind)")
            #expect(button.frame.maxX - (button.frame.minX + button.label.frame.maxX) == 9, "\(kind)")
        }
        let integration = CanvasNotice.merged(WorktreeCompareRequest(
            project: "/a", sourcePath: "/b", sourceBranch: "feat/filtros", targetBranch: "main"
        ))
        // In the smallest window every notice still fits, with the whole text.
        scene.window.setContentSize(Metrics.minWindow)
        for kind in [
            CanvasNotice.shellFailedToOpen, .shellFailedToReopen, .folderMissing("/tmp/" + String(repeating: "w", count: 80)),
            .destinationChanged, .noService, .reconnecting, .serviceStopped, .otherVersion, .layoutNotSaved, .textNotSaved,
            .otherLayoutNotSaved(Workspace(id: UUID(), folder: "/tmp/app-pedidos")), .listNotSaved, .newerList, .listFull,
            .textNotRemoved, .newerLayout, .damagedLayout, .placesLost(20), .newerSession, .unreadableSession, .terminalsLost(20),
            integration,
        ] {
            scene.canvas.show(notice: kind)
            scene.window.layoutIfNeeded()
            let notice = try #require(scene.canvas.notice)
            #expect(scene.canvas.bounds.contains(notice.frame))
            #expect(notice.text.frame.width >= notice.text.naturalWidth)
        }
    }

    @Test func `the macOS buttons are in the middle of the header, also after resizing`() async throws {
        let scene = Scene()
        let closeButton = try #require(scene.window.standardWindowButton(.closeButton))
        func isInPlace() -> Bool {
            let center = scene.canvas.convert(CGPoint(x: closeButton.bounds.midX, y: closeButton.bounds.midY), from: closeButton)
            return isClose(center.x, 28) && isClose(center.y, 34)
        }
        // macOS redoes the title bar in each of these, and the buttons come back once it is done.
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            scene.window.appearance = NSAppearance(named: name)
            scene.window.layoutIfNeeded()
            #expect(await waitUntil { isInPlace() }, "\(name.rawValue)")
        }
        scene.window.title = "Other"
        scene.window.layoutIfNeeded()
        #expect(await waitUntil { isInPlace() })
        for size in [Metrics.window, Metrics.minWindow, CGSize(width: 1400, height: 900)] {
            scene.window.setContentSize(size)
            scene.window.layoutIfNeeded()
            // A narrow window has a lower header.
            let isNarrow = size == Metrics.minWindow, first: CGFloat = isNarrow ? 24 : 28, middleY: CGFloat = isNarrow ? 30 : 34
            for (kind, x) in [
                (NSWindow.ButtonType.closeButton, first), (.miniaturizeButton, first + 20), (.zoomButton, first + 40),
            ] as [(NSWindow.ButtonType, CGFloat)] {
                let button = try #require(scene.window.standardWindowButton(kind))
                let middle = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
                let center = scene.canvas.convert(middle, from: button)
                #expect(isClose(center.x, x) && isClose(center.y, middleY), "\(center)")
                // Outside its container a button shows but does not take the click.
                let windowView = try #require(scene.canvas.superview)
                #expect(windowView.hitTest(windowView.convert(middle, from: button)) === button)
            }
        }
    }

    @Test(arguments: ["a program with a really long name, one that takes more than a whole line and still goes on a bit", "npm"])
    func `the dialog text does not touch the buttons`(program: String) {
        Fonts.register()
        let dialog = DialogView(
            .closing(TerminalID(), program: String(program.prefix(80)), folder: "/tmp/" + String(repeating: "p", count: 40), home: "/"),
            theme: .light, onAnswer: { _ in }
        )
        dialog.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        dialog.layout()
        #expect(dialog.secondary.frame.minY >= dialog.text.frame.maxY)
        #expect(dialog.secondary.frame.maxY <= dialog.confirmButton.frame.minY)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ConnectionTests {
    @Test func `a silent service becomes a notice, and trying again connects`() async throws {
        let service = TestService()
        let silentService = SilentService()
        let scene = Scene(service: service, timeout: .seconds(2)) {
            if silentService.isSilent { return try silentService.channel() }
            let channel = try service.connect()
            // Slower than the limit that proves the silence, as on a busy machine.
            try await Task.sleep(for: .seconds(3))
            return channel
        }
        let document = CanvasDocument(id: Scene.project, nodes: [CanvasNode(terminal: UUID(), frame: CGRect(x: 200, y: 150, width: 540, height: 342))])
        try scene.layoutFile.write(document)
        await scene.controller.start()
        #expect(scene.canvas.notice?.text.text == "Não foi possível iniciar o serviço do Nexo.")
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")
        #expect(scene.layoutFile.read() == .current(document))

        // Meanwhile, drawing an area creates nothing and does not retry on its own.
        scene.drawArea()
        try await Task.sleep(for: .milliseconds(100))
        #expect(silentService.attempts == 1)

        // The short limit was only for the silence.
        scene.controller.environment.timeout = .seconds(60)
        silentService.isSilent = false
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(await waitUntil { service.connections == 1 && scene.canvas.notice == nil })
        try await scene.open()
    }

    @Test func `a session of a newer version keeps the layout as it is`() async throws {
        let folder = TestFolder.new()
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"version":99}"#.utf8).write(to: folder.appending(path: "terminals.json"))
        let scene = Scene(service: TestService(folder: folder))
        try scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: [
            CanvasNode(terminal: UUID(), frame: CGRect(x: 200, y: 150, width: 540, height: 342)),
        ]))
        let before = try Data(contentsOf: scene.json)
        await scene.controller.start()
        #expect(scene.canvas.notice?.text.text == "Os terminais anteriores são de uma versão mais nova do Nexo.")
        #expect(scene.canvas.notice?.button?.label.text == "Voltar")
        try await scene.open()
        #expect(await scene.controller.quit())
        #expect(try Data(contentsOf: scene.json) == before)
        scene.controller.shutDown()
    }

    /// Accepts the connection and never answers.
    private final class SilentService: @unchecked Sendable {
        private let lock = NSLock()
        private var otherEnds: [Channel] = []
        private var _isSilent = true
        var isSilent: Bool {
            get { lock.withLock { _isSilent } }
            set { lock.withLock { _isSilent = newValue } }
        }
        var attempts: Int { lock.withLock { otherEnds.count } }

        func channel() throws -> Channel {
            let (windowSide, serviceSide) = try TestService.pair()
            lock.withLock { otherEnds.append(serviceSide) }
            return windowSide
        }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WindowLayoutTests {
    /// A live terminal at (200,150), saved twice so that a previous copy exists.
    private func withTerminal() async throws -> (Scene, TerminalFrameView) {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 150)
        try scene.layoutFile.write(scene.controller.document)
        return (scene, frameView)
    }

    @Test func `a layout of a newer version is not overwritten`() async throws {
        let (scene, frameView) = try await withTerminal()
        let newer = Data(#"{"version":99,"field":"future"}"#.utf8)
        try newer.write(to: scene.json)
        let reopened = await scene.reopen()
        #expect(reopened.canvas.notice?.text.text == "Este layout é de uma versão mais nova do Nexo.")
        #expect(reopened.canvas.frameViews.map(\.id) == [frameView.id])
        try await reopened.open()
        reopened.controller.shutDown()
        #expect(try Data(contentsOf: scene.json) == newer)
    }

    @Test func `a save failure shows a notice, and trying again writes it`() async throws {
        let (scene, _) = try await withTerminal()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scene.folder.path)
        try await scene.open()
        #expect(scene.canvas.notice?.text.text == "Não foi possível salvar o layout neste Mac.")
        #expect(scene.canvas.frameViews.count == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scene.folder.path)
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(scene.canvas.notice == nil)
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
    }

    @Test func `a terminal without a position does not cover another, and a position without a terminal goes away`() async throws {
        let (scene, frameView) = try await withTerminal()
        let other = try await scene.open(at: 100, 100)
        let frame = CGRect(x: 100, y: 100, width: 540, height: 342)
        #expect(other.frame == frame)
        try scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: [
            CanvasNode(terminal: other.id.value, frame: frame),
            CanvasNode(terminal: UUID(), frame: CGRect(x: 400, y: 300, width: 540, height: 342)),
        ]))
        let reopened = await scene.reopen()
        #expect(Set(reopened.controller.document.nodes.map(\.id)) == [other.id.value, frameView.id.value])
        #expect(reopened.canvas.frameView(other.id)?.frame == frame)
        #expect(reopened.canvas.frameView(frameView.id)?.frame.intersects(frame) == false)
        #expect(reopened.canvas.notice == nil)
    }

    @Test func `without a saved camera, terminals out of the window come back in view, and the saved place stays`() async throws {
        let (scene, frameView) = try await withTerminal()
        let other = try await scene.open()
        let document = CanvasDocument(id: Scene.project, nodes: [
            CanvasNode(terminal: other.id.value, frame: CGRect(x: 1400, y: 900, width: 540, height: 342)),
            CanvasNode(terminal: frameView.id.value, frame: CGRect(x: 1500, y: 950, width: 540, height: 342)),
        ])
        let reopened = try await scene.reopen(with: document)
        let shown = reopened.canvas.frameViews
        try #require(shown.map(\.id) == [other.id, frameView.id])
        #expect(shown.map(\.frame) == document.nodes.map(\.frame))
        #expect(shown.allSatisfy { reopened.canvas.bounds.contains(reopened.shownFrame($0)) })
        #expect(reopened.controller.document.nodes == document.nodes)
    }

    @Test func `resizing the window moves neither the terminals nor the camera`() async throws {
        let (scene, frameView) = try await withTerminal()
        let other = try await scene.open(at: 560, 400)
        scene.scroll(-30, 40)
        let camera = scene.canvas.camera, places = [frameView, other].map(scene.shownFrame)
        for size in [CGSize(width: 800, height: 600), Metrics.minWindow, CGSize(width: 2240, height: 1400), Metrics.window] {
            scene.window.setContentSize(size)
            scene.window.layoutIfNeeded()
            try #require(scene.canvas.bounds.size == size)
            #expect(scene.canvas.camera == camera)
            #expect([frameView, other].map(scene.shownFrame) == places)
            #expect([frameView, other].map(\.frame) == [
                CGRect(x: 200, y: 150, width: 540, height: 342), CGRect(x: 560, y: 400, width: 540, height: 342),
            ])
        }
    }

    @Test func `the window grows to the size it had, and goes no further than the screen`() {
        let window = CanvasWindow(screenArea: CGRect(x: 0, y: 0, width: 1200, height: 800))
        window.grow(toShow: CGSize(width: 800, height: 600))
        #expect(window.canvasView.bounds.size == Metrics.window)
        window.grow(toShow: CGSize(width: 1130, height: 790))
        #expect(window.canvasView.bounds.size == CGSize(width: 1130, height: 790))
        window.grow(toShow: CGSize(width: 5000, height: 5000))
        #expect(window.canvasView.bounds.size == CGSize(width: 1200, height: 800))
    }

    @Test func `nothing typed or printed goes to disk`() async throws {
        let (scene, frameView) = try await withTerminal()
        scene.key("fake-text-123")
        scene.service.shells[0].emit("fake-text-123")
        try #require(await waitUntil { frameView.text.contains("fake-text-123") })
        let reopened = await scene.reopen()
        reopened.controller.shutDown()
        let files = try #require(FileManager.default.enumerator(at: scene.base, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
        #expect(files.contains { $0.lastPathComponent == scene.json.lastPathComponent })
        for file in files where !file.hasDirectoryPath {
            #expect(try Data(contentsOf: file).range(of: Data("fake-text-123".utf8)) == nil)
            let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(permissions == 0o600)
        }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PointerTests {
    /// No `await` comes between a movement and its cursor: the cursor belongs to the process, and other tests change it.
    private func cursor(_ scene: Scene, _ point: CGPoint) -> NSCursor {
        scene.window.sendEvent(scene.pointer(.mouseMoved, point))
        return NSCursor.current
    }

    /// Sends a mouse event through the window path (`keeps` and `pointerMoved`).
    private func mouse(
        _ scene: Scene, _ kind: NSEvent.EventType, _ point: CGPoint, modifiers: NSEvent.ModifierFlags = []
    ) {
        scene.window.layoutIfNeeded()
        scene.window.sendEvent(NSEvent.mouseEvent(
            with: kind, location: scene.canvas.convert(point, to: nil), modifierFlags: modifiers, timestamp: 0,
            windowNumber: scene.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
        )!)
    }

    private func dialog(_ frameView: TerminalFrameView) -> DialogView {
        DialogView(.closing(frameView.id, program: "npm", folder: "/", home: "/"), theme: .light, onAnswer: { _ in })
    }

    @Test func `the I-beam is only over the text, and the hand over what takes a click`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 150)
        #expect(cursor(scene, scene.center(frameView.surface)) == .iBeam)
        #expect(cursor(scene, CGPoint(x: 400, y: 165)) == .arrow)
        #expect(cursor(scene, CGPoint(x: 400, y: 480)) == .arrow)
        #expect(cursor(scene, scene.center(frameView.closeButton)) == .pointingHand)
        #expect(cursor(scene, Scene.empty) == .arrow)
        #expect(cursor(scene, Scene.icon) == .pointingHand)
        #expect(cursor(scene, CGPoint(x: 400, y: 34)) == .arrow && cursor(scene, CGPoint(x: 48, y: 400)) == .arrow)

        scene.canvas.show(notice: .shellFailedToOpen)
        let notice = try #require(scene.canvas.notice)
        #expect(cursor(scene, scene.center(try #require(notice.button))) == .pointingHand)
        #expect(cursor(scene, CGPoint(x: notice.frame.minX + 30, y: notice.frame.midY)) == .arrow)
    }

    @Test func `where a frame covers the text of another, the cursor is of the one in front`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let behind = try await scene.open(at: 100, 100)
        try await scene.open(at: 200, 200)
        let header = CGPoint(x: 400, y: 215)
        #expect(cursor(scene, CGPoint(x: 150, y: 215)) == .iBeam)
        #expect(cursor(scene, header) == .arrow)
        // The library sets the cursor on its own, and gets the same answer.
        #expect(behind.surface.screen.pointerCursor(modifiers: []) == .arrow)
    }

    @Test func `the question changes the cursor at once, and gives it back when it closes`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 290, 200), screen = frameView.surface.screen
        // Where the text of the terminal is behind the overlay, behind a button and behind the X of the question.
        let question = dialog(frameView)
        scene.canvas.show(dialog: question)
        let button = scene.center(question.cancelButton), close = scene.center(question.closeButton)
        scene.canvas.show(dialog: nil)
        for (point, expected) in [
            (CGPoint(x: 310, y: 400), NSCursor.arrow), (button, .pointingHand), (close, .pointingHand),
        ] {
            #expect(cursor(scene, point) == .iBeam)
            // The pointer does not move from here on.
            scene.canvas.show(dialog: dialog(frameView))
            #expect(NSCursor.current == expected)
            #expect(screen.pointerCursor(modifiers: []) == expected)
            scene.canvas.show(dialog: nil)
            #expect(NSCursor.current == .iBeam)
            #expect(screen.pointerCursor(modifiers: []) == .iBeam)
        }
        scene.canvas.show(dialog: dialog(frameView))
        for point in [Scene.icon, scene.center(frameView.closeButton), Scene.empty] {
            #expect(cursor(scene, point) == .arrow)
        }
    }

    @Test func `with the tool on, the canvas and the terminals have the cursor of a drawing`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        let text = scene.center(frameView.surface)
        scene.pickTool()
        for point in [Scene.empty, text, scene.center(frameView.closeButton)] {
            #expect(cursor(scene, point) == Cursors.drawing)
        }
        #expect(frameView.surface.screen.pointerCursor(modifiers: []) == Cursors.drawing)
        #expect(cursor(scene, Scene.icon) == .pointingHand)
        #expect(cursor(scene, text) == Cursors.drawing)
        scene.esc()
        #expect(NSCursor.current == .iBeam)
    }

    @Test func `the cursor of a drawing leaves with the tool, the gesture and the pointer`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(), text = scene.center(frameView.surface), empty = CGPoint(x: 900, y: 300)
        // Esc in the middle of the drawing, over the text of a terminal and out of the window.
        for (end, expected) in [(text, NSCursor.iBeam), (CGPoint(x: 1300, y: 300), .arrow)] {
            scene.pickTool()
            #expect(cursor(scene, empty) == Cursors.drawing)
            scene.mouse(.leftMouseDown, empty.x, empty.y)
            scene.mouse(.leftMouseDragged, end.x, end.y)
            #expect(scene.canvas.preview != nil && NSCursor.current == Cursors.drawing)
            #expect(frameView.surface.screen.pointerCursor(modifiers: []) == Cursors.drawing)
            scene.esc()
            #expect(NSCursor.current == expected)
            scene.mouse(.leftMouseUp, end.x, end.y)
        }

        // Out of the canvas with the tool on, and back.
        scene.pickTool()
        #expect(cursor(scene, empty) == Cursors.drawing)
        scene.canvas.mouseExited(with: scene.pointer(.mouseExited, CGPoint(x: -5, y: 300)))
        #expect(NSCursor.current == .arrow && scene.canvas.isToolActive)
        #expect(cursor(scene, empty) == Cursors.drawing)

        // A click on the icon turns the tool off.
        scene.click(at: Scene.icon)
        #expect(!scene.canvas.isToolActive && cursor(scene, empty) == .arrow)

        // The release.
        scene.pickTool()
        #expect(cursor(scene, empty) == Cursors.drawing)
        scene.mouse(.leftMouseDown, empty.x, empty.y)
        scene.mouse(.leftMouseDragged, 1300, 500)
        scene.mouse(.leftMouseUp, 1300, 500)
        #expect(!scene.canvas.isToolActive && NSCursor.current == .arrow)
    }

    @Test func `a drag that ends out of the window re-applies cursors on return for every canvas gesture`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 150)
        let tracking = try #require(scene.canvas.trackingAreas.first)
        #expect(!tracking.options.contains(.enabledDuringMouseDrag))

        var applied: [NSCursor] = []
        scene.canvas.applyCursor = {
            applied.append($0)
            $0.set()
        }
        let empty = CGPoint(x: 900, y: 300), outside = CGPoint(x: 1300, y: 500)

        // Lasso released outside invalidates the applied cursor so returning re-applies even matching cursors.
        #expect(cursor(scene, empty) == .arrow)
        mouse(scene, .leftMouseDown, empty)
        mouse(scene, .leftMouseDragged, outside)
        #expect(scene.canvas.arrange.overlay.lasso != nil)
        mouse(scene, .leftMouseUp, outside)
        #expect(scene.canvas.arrange.overlay.lasso == nil)
        NSCursor.arrow.set()
        applied.removeAll()
        scene.window.sendEvent(scene.pointer(.mouseMoved, empty))
        #expect(applied == [.arrow])

        mouse(scene, .leftMouseDown, empty)
        mouse(scene, .leftMouseDragged, outside)
        mouse(scene, .leftMouseUp, outside)
        NSCursor.pointingHand.set()
        applied.removeAll()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied == [.pointingHand])

        // A drawing press within click slack keeps the tool active; a drawing drag cancelled with Esc outside resets and
        // re-applies both hover and drawing cursors on return.
        scene.pickTool()
        #expect(cursor(scene, empty) == Cursors.drawing)
        mouse(scene, .leftMouseDown, empty)
        mouse(scene, .leftMouseDragged, CGPoint(x: empty.x + 1, y: empty.y))
        mouse(scene, .leftMouseUp, CGPoint(x: empty.x + 1, y: empty.y))
        #expect(scene.canvas.isToolActive && scene.canvas.frameViews.count == 1 && NSCursor.current == Cursors.drawing)

        mouse(scene, .leftMouseDown, empty)
        mouse(scene, .leftMouseDragged, outside)
        #expect(NSCursor.current == Cursors.drawing)
        applied.removeAll()
        scene.esc()
        #expect(!scene.canvas.isToolActive && applied == [.arrow] && NSCursor.current == .arrow)
        mouse(scene, .leftMouseUp, outside)
        applied.removeAll()
        scene.canvas.toggleTool(.terminal)
        #expect(scene.canvas.isToolActive && applied.isEmpty)
        Cursors.drawing.set()
        scene.window.sendEvent(scene.pointer(.mouseMoved, empty))
        #expect(applied == [Cursors.drawing])
        scene.esc()

        // Resizing a terminal out of the window keeps the resize cursor, resets on release, and re-applies on return.
        let frame = scene.shownFrame(frameView)
        let rightEdge = CGPoint(x: frame.maxX, y: frame.midY)
        let resizeCursor = try #require(ArrangeInteraction.cursors[.right])
        #expect(cursor(scene, rightEdge) == resizeCursor)
        mouse(scene, .leftMouseDown, rightEdge)
        mouse(scene, .leftMouseDragged, outside)
        #expect(NSCursor.current == resizeCursor)
        applied.removeAll()
        mouse(scene, .leftMouseUp, outside)
        #expect(applied == [.arrow] && NSCursor.current == .arrow)
        NSCursor.pointingHand.set()
        applied.removeAll()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied == [.pointingHand])

        // Moving a terminal out of the window keeps the closed hand, resets on release, and re-applies on return.
        let header = CGPoint(x: frame.minX + 80, y: frame.minY + 15)
        #expect(cursor(scene, header) == .arrow)
        mouse(scene, .leftMouseDown, header)
        mouse(scene, .leftMouseDragged, outside)
        #expect(NSCursor.current == .closedHand)
        applied.removeAll()
        mouse(scene, .leftMouseUp, outside)
        #expect(applied == [.arrow] && NSCursor.current == .arrow)
        NSCursor.pointingHand.set()
        applied.removeAll()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied == [.pointingHand])

        // Completing a drawing drag out of the window resets to arrow on release and re-applies on return.
        let lowerEmpty = Scene.empty
        scene.pickTool()
        #expect(cursor(scene, lowerEmpty) == Cursors.drawing)
        mouse(scene, .leftMouseDown, lowerEmpty)
        mouse(scene, .leftMouseDragged, outside)
        #expect(NSCursor.current == Cursors.drawing)
        applied.removeAll()
        mouse(scene, .leftMouseUp, outside)
        #expect(!scene.canvas.isToolActive && applied == [.arrow] && NSCursor.current == .arrow)
        NSCursor.pointingHand.set()
        applied.removeAll()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied == [.pointingHand])
        // Turning the tool on while the pointer is still outside also re-applies its cursor on return.
        scene.canvas.mouseExited(with: scene.pointer(.mouseExited, outside))
        applied.removeAll()
        scene.canvas.toggleTool(.terminal)
        #expect(scene.canvas.isToolActive && applied.isEmpty)
        Cursors.drawing.set()
        scene.window.sendEvent(scene.pointer(.mouseMoved, lowerEmpty))
        #expect(applied == [Cursors.drawing])
    }

    @Test func `the canvas only changes the cursor while it owns the pointer`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 150)
        var applied: [NSCursor] = []
        scene.canvas.applyCursor = {
            applied.append($0)
            $0.set()
        }
        let empty = CGPoint(x: 900, y: 300)

        // Losing activation invalidates pointer and appliedCursor without calling set().
        scene.pickTool()
        #expect(cursor(scene, empty) == Cursors.drawing)
        mouse(scene, .leftMouseDown, empty)
        mouse(scene, .leftMouseDragged, CGPoint(x: 960, y: 360))
        applied.removeAll()
        scene.leaveFront()
        #expect(applied.isEmpty && !scene.canvas.isToolActive)
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        scene.canvas.show(notice: .shellFailedToOpen)
        #expect(applied.isEmpty)
        scene.comeToFront()
        scene.canvas.show(notice: nil)
        #expect(applied.isEmpty)
        NSCursor.pointingHand.set()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied == [.pointingHand])

        // An attached system sheet also keeps the canvas from changing the cursor.
        #expect(cursor(scene, empty) == .arrow)
        scene.window.folderPanel = NSWindow()
        applied.removeAll()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        scene.canvas.mouseEntered(with: scene.pointer(.mouseEntered, Scene.icon))
        scene.canvas.cursorUpdate(with: scene.pointer(.cursorUpdate, Scene.icon))
        scene.canvas.show(notice: .shellFailedToOpen)
        #expect(applied.isEmpty)
        scene.window.folderPanel = nil
        scene.canvas.show(notice: nil)
        #expect(applied.isEmpty)
        NSCursor.pointingHand.set()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied == [.pointingHand])

        // Content updates while pointer is nil do not force the cursor back to arrow.
        scene.canvas.mouseExited(with: scene.pointer(.mouseExited, CGPoint(x: -5, y: 300)))
        NSCursor.iBeam.set()
        applied.removeAll()
        scene.canvas.show(notice: .shellFailedToOpen)
        scene.canvas.show(selection: [frameView.id], canUndo: false)
        scene.canvas.show(notice: nil)
        #expect(applied.isEmpty && NSCursor.current == .iBeam)
    }

    @Test func `a drag that starts inside a terminal leaves the cursor to the terminal until release`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 150)
        let screen = frameView.surface.screen, text = scene.center(frameView.surface)
        let outside = CGPoint(x: 1300, y: 500)
        var applied: [NSCursor] = []
        scene.canvas.applyCursor = {
            applied.append($0)
            $0.set()
        }

        // Text selection drag: leaving and re-entering the window cannot overwrite the terminal cursor.
        #expect(cursor(scene, text) == .iBeam)
        applied.removeAll()
        mouse(scene, .leftMouseDown, text)
        mouse(scene, .leftMouseDragged, outside)
        scene.canvas.mouseExited(with: scene.pointer(.mouseExited, outside))
        scene.canvas.mouseEntered(with: scene.pointer(.mouseEntered, Scene.icon))
        scene.canvas.cursorUpdate(with: scene.pointer(.cursorUpdate, Scene.icon))
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        scene.canvas.show(notice: .shellFailedToOpen)
        #expect(applied.isEmpty && NSCursor.current == .iBeam)
        #expect(screen.pointerCursor(modifiers: []) == .iBeam)
        mouse(scene, .leftMouseUp, outside)
        #expect(applied == [.arrow] && NSCursor.current == .arrow)
        NSCursor.pointingHand.set()
        applied.removeAll()
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied == [.pointingHand])
        scene.canvas.show(notice: nil)

        // Program with mouse reporting: its cursor also stays untouched across exits until release.
        let shell = scene.service.shells[0]
        shell.emit("\u{1B}[?1002h\u{1B}[?1006hready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        #expect(cursor(scene, text) == .arrow)
        applied.removeAll()
        mouse(scene, .leftMouseDown, text)
        mouse(scene, .leftMouseDragged, outside)
        scene.canvas.mouseExited(with: scene.pointer(.mouseExited, outside))
        scene.canvas.mouseEntered(with: scene.pointer(.mouseEntered, Scene.icon))
        scene.canvas.cursorUpdate(with: scene.pointer(.cursorUpdate, Scene.icon))
        scene.window.sendEvent(scene.pointer(.mouseMoved, Scene.icon))
        #expect(applied.isEmpty && NSCursor.current == .arrow)
        #expect(screen.pointerCursor(modifiers: []) == .arrow)
        mouse(scene, .leftMouseUp, Scene.icon)
        #expect(applied == [.pointingHand] && NSCursor.current == .pointingHand)
    }

    @Test func `back over the text the I-beam shows, also when macOS puts its arrow after it`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 150), text = scene.center(frameView.surface)
        // What the person sees. macOS changes it without a word to the app, which goes on with the cursor it had set.
        var seen = NSCursor.arrow, changes = 0
        scene.canvas.applyCursor = {
            seen = $0
            changes += 1
            $0.set()
        }
        func move(_ x: CGFloat) { scene.window.sendEvent(scene.pointer(.mouseMoved, CGPoint(x: text.x + x, y: text.y))) }

        for outside in [CGPoint(x: 1300, y: 400), CGPoint(x: 500, y: -80), CGPoint(x: 500, y: 900)] {
            move(0)
            #expect(seen == .iBeam)
            mouse(scene, .leftMouseDown, text)
            mouse(scene, .leftMouseDragged, outside)
            scene.canvas.mouseExited(with: scene.pointer(.mouseExited, outside))
            mouse(scene, .leftMouseUp, outside)
            #expect(NSCursor.current == .arrow, "released at \(outside)")
            seen = .arrow
            scene.canvas.mouseEntered(with: scene.pointer(.mouseEntered, text))
            #expect(seen == .iBeam)
            seen = .arrow
            move(1)
            #expect(seen == .iBeam, "back from \(outside)")
        }

        // The same from the edge that resizes the window.
        scene.window.sendEvent(scene.pointer(.mouseMoved, CGPoint(x: 2, y: 400)))
        seen = .arrow
        move(0)
        #expect(seen == .iBeam)
        seen = .arrow
        move(1)
        #expect(seen == .iBeam)

        // After that the cursor is left alone.
        for x in 0..<20 { move(CGFloat(x)) }
        changes = 0
        move(0)
        #expect(changes == 0 && seen == .iBeam)
    }

    @Test func `the cursor of a drawing is the one of the design, with its point in the middle`() throws {
        #expect(Cursors.drawing.image.size == CGSize(width: 20, height: 20) && Cursors.drawing.hotSpot == CGPoint(x: 10, y: 10))
        let drawings = Cursors.drawingImage().representations.compactMap { $0 as? NSBitmapImageRep }
        // One for each kind of screen.
        #expect(drawings.map(\.pixelsWide) == [20, 40] && drawings.map(\.pixelsHigh) == [20, 40])
        #expect(drawings.allSatisfy { $0.size == CGSize(width: 20, height: 20) })
        let image = try #require(drawings.last)
        let blue = ColorValue(0x2261F0), black = ColorValue(0x14161D), white = ColorValue(0xFFFFFF)
        // Two pixels per point, and the middle is between the 19 and the 20.
        for (a, b) in [(19, 19), (19, 20), (20, 19), (20, 20)] { #expect(image.color(a, b).isClose(blue)) }
        for along in [10, 29] {
            for (across, expected) in [(17, white), (19, black), (20, black), (22, white)] {
                #expect(image.color(along, across).isClose(expected), "\(along), \(across)")
                #expect(image.color(across, along).isClose(expected), "\(across), \(along)")
            }
        }
        #expect(image.colorAt(x: 10, y: 10)?.alphaComponent == 0)
    }

    @Test func `the edges and the macOS buttons keep what macOS does with them`() {
        let scene = Scene()
        #expect(cursor(scene, Scene.empty) == .arrow)
        NSCursor.crosshair.set()
        #expect(cursor(scene, CGPoint(x: 2, y: 400)) == .crosshair)
        scene.pickTool()
        #expect(cursor(scene, CGPoint(x: 26, y: 31)) == .arrow)
        scene.mouse(.leftMouseDown, 26, 31)
        scene.mouse(.leftMouseDragged, 400, 400)
        #expect(scene.canvas.preview == nil)
    }

    private func doubleClick(_ scene: Scene, _ x: CGFloat, _ y: CGFloat) {
        for clicks in 1...2 {
            scene.mouse(.leftMouseDown, x, y, clicks: clicks)
            scene.mouse(.leftMouseUp, x, y, clicks: clicks)
        }
    }

    @Test(arguments: [
        ("Maximize", [.zoom, .zoom]), ("Fill", [.zoom, .zoom]), ("Minimize", [.minimize, .minimize]), ("None", []),
    ] as [(String, [TestWindow.Action])])
    func `two clicks on the free strip follow the choice in System Settings`(
        choice: String, actions: [TestWindow.Action]
    ) {
        let settings = UserDefaults.standard, before = settings.volatileDomain(forName: UserDefaults.argumentDomain)
        settings.setVolatileDomain(
            before.merging(["AppleActionOnDoubleClick": choice]) { $1 }, forName: UserDefaults.argumentDomain
        )
        defer { settings.setVolatileDomain(before, forName: UserDefaults.argumentDomain) }
        let scene = Scene()
        doubleClick(scene, 300, 20)
        doubleClick(scene, 900, 55)
        #expect(scene.window.actions == actions)
    }

    @Test func `the icon, the terminals, the question and the canvas do not act as the title bar`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 80)
        doubleClick(scene, Scene.icon.x, Scene.icon.y)
        doubleClick(scene, 48, 400)
        doubleClick(scene, 400, 95)
        doubleClick(scene, Scene.empty.x, Scene.empty.y)
        scene.canvas.show(dialog: dialog(frameView))
        doubleClick(scene, 300, 20)
        #expect(scene.window.actions.isEmpty)
    }

    @Test func `dragging the free strip moves the window, and a click there leaves the keyboard alone`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open()
        scene.mouse(.leftMouseDown, 300, 20)
        scene.mouse(.leftMouseDragged, 303, 20)
        scene.mouse(.leftMouseUp, 303, 20)
        #expect(scene.window.actions.isEmpty)
        scene.mouse(.leftMouseDown, 300, 20)
        scene.mouse(.leftMouseDragged, 310, 20)
        scene.mouse(.leftMouseDragged, 330, 30)
        scene.mouse(.leftMouseUp, 330, 30, clicks: 2)
        #expect(scene.window.actions == [.move])
        #expect(frameView.isFocused)

        // With the tool on it is still of the window: a terminal starts on the desk.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 300, 20)
        scene.mouse(.leftMouseDragged, 700, 400)
        #expect(scene.canvas.preview == nil && scene.canvas.isToolActive)
        #expect(scene.window.actions == [.move, .move])
    }
}
