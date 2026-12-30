import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct CloseDialogClarityTests {
    @Test(arguments: Theme.allCases)
    func `target terminal sits above the veil with a text-colored outline and hides blue rings`(theme: Theme) async throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        let busy = try await scene.open(at: 100, 560)
        scene.canvas.place([busy.id: CGRect(x: 100, y: 560, width: 440, height: 140)])
        let other = try await scene.open(at: 100, 103)
        scene.service.shells[0].folder = "/private/tmp/app-pedidos/timeout"
        scene.service.shells[0].inForeground = .program(name: "Antigravity", agent: .antigravity)
        scene.service.shells[0].emit(" ")
        try #require(await waitUntil { busy.name.text == "Antigravity" && other.isFocused })

        scene.click(busy.closeButton)
        let dialog = try await scene.dialog("Fechar este terminal?")
        #expect(dialog.text.text == "Antigravity está em execução na pasta timeout.")
        #expect(dialog.secondary.text == "Fechar interrompe a tarefa.")
        #expect(scene.canvas.highlightedFrame === busy)
        #expect(busy.isDialogTarget && busy.isOutlined)
        #expect(!other.isFocused && !other.isOutlined && !other.keepsOutline)

        let tokens = Tokens.of(theme)
        let image = try scene.screenshot()
        // Outer 2 pt outline of the highlighted terminal uses the un-dimmed theme text color.
        let busyShown = scene.shownFrame(busy)
        #expect(image.color(Int(busyShown.minX) - 2, Int(busyShown.midY)).isClose(tokens.text))
        #expect(image.color(Int(busyShown.maxX) + 1, Int(busyShown.midY)).isClose(tokens.text))
        // The previously focused terminal shows no blue outline while the close dialog is open.
        let otherShown = scene.shownFrame(other)
        #expect(!image.color(Int(otherShown.minX) - 2, Int(otherShown.midY)).isClose(tokens.blue))

        scene.click(dialog.cancelButton)
        #expect(scene.canvas.dialog == nil)
        #expect(scene.canvas.highlightedFrame == nil)
        #expect(!busy.isDialogTarget && !busy.isOutlined)
        #expect(other.isFocused && other.isOutlined)
        scene.key("a")
        #expect(await waitUntil { scene.service.shells[1].typed == "a" })
    }

    @Test func `veil blocks interaction on the highlighted terminal and restores cursor and focus on cancel`() async throws {
        let scene = Scene()
        await scene.controller.start()
        var currentCursor: NSCursor?
        scene.canvas.applyCursor = { currentCursor = $0 }
        let busy = try await scene.open(at: 100, 560)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        try await scene.print(1...80, in: scene.service.shells[0], busy)
        let lineBefore = busy.firstLine
        let frameBefore = busy.frame
        let cameraBefore = scene.canvas.camera

        let textPoint = CGPoint(x: busy.frame.minX + 80, y: busy.frame.minY + 80)
        scene.canvas.pointerMoved(scene.pointer(.mouseMoved, textPoint))
        #expect(currentCursor == .iBeam)

        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")

        // Pointer over the highlighted terminal and dialog card stays the normal arrow; buttons show hand.
        scene.canvas.pointerMoved(scene.pointer(.mouseMoved, textPoint))
        #expect(currentCursor == .arrow)
        scene.canvas.pointerMoved(scene.pointer(.mouseMoved, scene.center(busy.closeButton)))
        #expect(currentCursor == .arrow)
        #expect(!busy.closeButton.isHovered && scene.canvas.tip == nil)
        scene.canvas.pointerMoved(scene.pointer(.mouseMoved, CGPoint(x: dialog.card.frame.minX + 40, y: dialog.card.frame.minY + 90)))
        #expect(currentCursor == .arrow)
        scene.canvas.pointerMoved(scene.pointer(.mouseMoved, scene.center(dialog.cancelButton)))
        #expect(currentCursor == .pointingHand)
        scene.canvas.pointerMoved(scene.pointer(.mouseMoved, scene.center(dialog.closeButton)))
        #expect(currentCursor == .pointingHand)

        // Click, double-click, drag, scroll, pinch, typing and ⌘W are all blocked on the highlighted terminal.
        scene.click(at: textPoint)
        scene.doubleClick(CGPoint(x: busy.frame.minX + 80, y: busy.frame.minY + 15))
        scene.drag(from: CGPoint(x: busy.frame.minX + 80, y: busy.frame.minY + 15), to: CGPoint(x: 200, y: 200))
        scene.scroll(0, 120, at: textPoint)
        scene.pinch(to: 1.5, at: textPoint)
        scene.key("x")
        scene.window.closeTerminal(nil)
        #expect(scene.canvas.dialog === dialog)
        #expect(scene.canvas.enlarged == nil)
        #expect(busy.frame == frameBefore)
        #expect(busy.firstLine == lineBefore)
        #expect(scene.canvas.camera == cameraBefore)
        #expect(scene.service.shells[0].typed.isEmpty)

        // Cancelling restores focus, typing and the I-beam cursor over the terminal text.
        scene.esc()
        #expect(scene.canvas.dialog == nil && busy.isFocused)
        scene.canvas.pointerMoved(scene.pointer(.mouseMoved, textPoint))
        #expect(currentCursor == .iBeam)
        scene.key("y")
        #expect(await waitUntil { scene.service.shells[0].typed == "y" })
    }

    @Test func `terminal text selection stays intact after cancelling the close dialog`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let busy = try await scene.open(at: 100, 560)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.service.shells[0].emit("keep this selection")
        try #require(await waitUntil { busy.text.contains("keep this selection") })

        busy.surface.screen.selectAll(nil)
        let selectedBefore = try #require(busy.surface.screen.getSelection())
        try #require(selectedBefore.contains("keep this selection"))

        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")
        #expect(scene.canvas.highlightedFrame === busy)

        scene.click(dialog.cancelButton)
        #expect(scene.canvas.dialog == nil && scene.canvas.highlightedFrame == nil)
        #expect(busy.isFocused)
        #expect(busy.surface.screen.getSelection() == selectedBefore)
    }

    @Test func `replacing the frame list with a close dialog open re-highlights the same id or restores the veil`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let busy = try await scene.open(at: 100, 560)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        let sample = (x: 30, y: 300)
        let clearPixel = try scene.screenshot().color(sample.x, sample.y)

        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")
        #expect(scene.canvas.highlightedFrame === busy)
        #expect(!dialog.drawsOverlay)

        // Replacing with a fresh view of the same terminal id re-highlights it above the backdrop.
        let replacement = TerminalFrameView(
            state: busy.state, theme: scene.canvas.theme, home: scene.home, clipboard: scene.clipboard
        )
        replacement.frame = CGRect(x: 470, y: 330, width: 180, height: 120)
        scene.canvas.frameViews = [replacement]
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.highlightedFrame === replacement)
        #expect(replacement.isDialogTarget && replacement.isOutlined)
        #expect(!busy.isDialogTarget)
        #expect(!dialog.drawsOverlay)
        let header = scene.canvas.convert(
            CGRect(x: 0, y: 0, width: replacement.bounds.width, height: Metrics.TerminalFrame.header), from: replacement
        )
        #expect(!dialog.card.frame.intersects(header))

        // Replacing with no matching terminal returns the veil to the dialog itself so a dialog never loses its veil.
        scene.canvas.frameViews = []
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.highlightedFrame == nil)
        #expect(dialog.drawsOverlay)
        let dimmedPixel = try scene.screenshot().color(sample.x, sample.y)
        let expected = Self.blend(clearPixel, over: Tokens.of(.light).dialogOverlay)
        #expect(dimmedPixel.isClose(expected) && !dimmedPixel.isClose(clearPixel))
        scene.esc()
    }

    @Test func `enlarged terminal keeps the normal veil without highlight and toggling enlarged never drops the veil`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let busy = try await scene.open(at: 100, 560)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        let overlay = Tokens.of(.light).dialogOverlay
        let margin = (x: 30, y: 300), header = (x: 560, y: 110)
        let canvasPixel = try scene.screenshot().color(margin.x, margin.y)
        let dimmedCanvas = Self.blend(canvasPixel, over: overlay)

        scene.click(busy.enlargeButton)
        try #require(scene.canvas.enlarged === busy)
        let enlargedShot = try scene.screenshot()
        let enlargedMargin = enlargedShot.color(margin.x, margin.y)
        let enlargedHeader = enlargedShot.color(header.x, header.y)
        let dimmedEnlargedMargin = Self.blend(enlargedMargin, over: overlay)
        let dimmedEnlargedHeader = Self.blend(enlargedHeader, over: overlay)

        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")
        #expect(scene.canvas.highlightedFrame == nil)
        #expect(!busy.isDialogTarget && !busy.isOutlined)
        #expect(dialog.drawsOverlay)
        let openShot = try scene.screenshot()
        #expect(openShot.color(margin.x, margin.y).isClose(dimmedEnlargedMargin))
        #expect(openShot.color(header.x, header.y).isClose(dimmedEnlargedHeader))

        // Leaving enlarged while open restores the highlight above the backdrop without losing the veil.
        scene.canvas.show(enlarged: nil)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.highlightedFrame === busy && busy.isDialogTarget && busy.isOutlined)
        #expect(!dialog.drawsOverlay)
        #expect(try scene.screenshot().color(margin.x, margin.y).isClose(dimmedCanvas))

        // Re-enlarging while open drops the highlight and returns the veil to the dialog itself.
        scene.canvas.show(enlarged: busy.id)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.highlightedFrame == nil && !busy.isDialogTarget && !busy.isOutlined)
        #expect(dialog.drawsOverlay)
        let reEnlargedShot = try scene.screenshot()
        #expect(reEnlargedShot.color(margin.x, margin.y).isClose(dimmedEnlargedMargin))
        #expect(reEnlargedShot.color(header.x, header.y).isClose(dimmedEnlargedHeader))
        scene.esc()
    }

    @Test func `stale mouseExited from a detached tracking area does not clear hover after cancelling close dialog`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let close = try await scene.open(at: 100, 560).closeButton
        if close.trackingAreas.isEmpty { close.updateTrackingAreas() }
        let beforeOpen = try #require(close.trackingAreas.first)
        let point = scene.center(close)
        close.mouseEntered(with: scene.pointer(.mouseEntered, point))
        try #require(close.isHovered && scene.canvas.tip != nil)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)

        scene.window.closeTerminal(nil)
        _ = try await scene.dialog("Fechar este terminal?")
        #expect(!close.isHovered && scene.canvas.tip == nil)
        let duringDialog = try #require(close.trackingAreas.first)
        #expect(duringDialog !== beforeOpen)
        // A delayed exit from the pre-dialog tracking area changes nothing.
        close.mouseExited(area: beforeOpen)

        scene.window.pointer = scene.canvas.convert(point, to: nil)
        scene.esc()
        #expect(close.isHovered && scene.canvas.tip != nil)
        let afterCancel = try #require(close.trackingAreas.first)
        #expect(afterCancel !== duringDialog)

        // A delayed exit from the highlighted-layer tracking area is ignored; exiting the current area clears hover and tip.
        close.mouseExited(area: duringDialog)
        #expect(close.isHovered && scene.canvas.tip != nil)
        close.mouseExited(area: afterCancel)
        #expect(!close.isHovered && scene.canvas.tip == nil)
    }

    private static func blend(_ below: ColorValue, over overlay: AlphaColor) -> ColorValue {
        func mix(_ b: UInt8, _ a: UInt8) -> UInt8 {
            UInt8((CGFloat(b) * (1 - overlay.alpha) + CGFloat(a) * overlay.alpha).rounded())
        }
        return ColorValue(r: mix(below.r, overlay.color.r), g: mix(below.g, overlay.color.g), b: mix(below.b, overlay.color.b))
    }

    @Test func `terminal behind another rises above it during close question and returns behind it on cancel`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let back = try await scene.open(at: 100, 100)
        let front = try await scene.open(at: 120, 180)
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        try #require(scene.canvas.frameViews.map(\.id) == [back.id, front.id])

        scene.click(back.closeButton)
        let dialog = try await scene.dialog("Fechar este terminal?")
        #expect(scene.canvas.highlightedFrame === back)
        #expect(scene.canvas.frameViews.map(\.id) == [back.id, front.id])
        #expect(back.superview !== front.superview)

        scene.click(dialog.cancelButton)
        #expect(scene.canvas.dialog == nil && scene.canvas.highlightedFrame == nil)
        #expect(back.superview === front.superview)
        let siblings = try #require(back.superview?.subviews)
        let backIndex = try #require(siblings.firstIndex { $0 === back })
        let frontIndex = try #require(siblings.firstIndex { $0 === front })
        #expect(backIndex < frontIndex)
    }

    @Test func `dialog moves down or up only when centered would cover the whole terminal`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 470, 330)
        scene.canvas.place([frameView.id: CGRect(x: 470, y: 330, width: 180, height: 120)])
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)

        // Fully covered by the centered card: shifts so the header (name and X) appears without leaving the window.
        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")
        let header = scene.canvas.convert(
            CGRect(x: 0, y: 0, width: frameView.bounds.width, height: Metrics.TerminalFrame.header), from: frameView
        )
        #expect(scene.canvas.bounds.contains(dialog.card.frame))
        #expect(!dialog.card.frame.intersects(header))
        #expect(dialog.card.frame.minY >= header.maxY || dialog.card.frame.maxY <= header.minY)
        scene.esc()

        // Zoomed out to 42%, a large terminal centered under the dialog is fully covered and still reveals its header.
        scene.canvas.place([frameView.id: CGRect(x: 300, y: 240, width: 520, height: 300)])
        scene.pinch(to: 0.42, at: CGPoint(x: 560, y: 390))
        scene.window.closeTerminal(nil)
        let zoomedDialog = try await scene.dialog("Fechar este terminal?")
        let zoomedHeader = scene.canvas.convert(
            CGRect(x: 0, y: 0, width: frameView.bounds.width, height: Metrics.TerminalFrame.header), from: frameView
        )
        #expect(scene.canvas.bounds.contains(zoomedDialog.card.frame))
        #expect(!zoomedDialog.card.frame.intersects(zoomedHeader))
        scene.esc()

        // At 100%, the same large terminal sticks out from the centered card, so the dialog stays centered.
        scene.pinch(to: 1, at: CGPoint(x: 560, y: 390))
        scene.window.closeTerminal(nil)
        let centeredDialog = try await scene.dialog("Fechar este terminal?")
        let expectedCenteredY = ((scene.canvas.bounds.height - centeredDialog.card.frame.height) / 2).rounded()
        #expect(centeredDialog.card.frame.minY == expectedCenteredY)
        scene.esc()

        // In 640×480 there is room below the header of a terminal in the dead center.
        scene.window.setContentSize(Metrics.minWindow)
        scene.canvas.place([frameView.id: CGRect(x: 230, y: 210, width: 180, height: 110)])
        scene.window.closeTerminal(nil)
        let tightDialog = try await scene.dialog("Fechar este terminal?")
        let tightHeader = scene.canvas.convert(
            CGRect(x: 0, y: 0, width: frameView.bounds.width, height: Metrics.TerminalFrame.header), from: frameView
        )
        #expect(scene.canvas.bounds.contains(tightDialog.card.frame))
        #expect(!tightDialog.card.frame.intersects(tightHeader))

        // Where neither above nor below fits, the card stays centered.
        let target = CGRect(x: 230, y: 145, width: 180, height: 110)
        let still = DialogView(.closing(frameView.id, program: "npm", folder: "/a", home: "/"), theme: .light) { _ in }
        still.targetRects = {
            let header = CGRect(x: target.minX, y: target.minY, width: target.width, height: Metrics.TerminalFrame.header)
            return DialogView.TargetRects(frame: target, header: header, outline: target)
        }
        still.frame = CGRect(x: 0, y: 0, width: Metrics.minWindow.width, height: 360)
        still.layoutSubtreeIfNeeded()
        #expect(still.card.frame.contains(target))
        #expect(still.card.frame.minY == ((360 - still.card.frame.height) / 2).rounded())
        scene.esc()
    }

    @Test func `terminal out of view keeps the camera still and leaves the dialog centered`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 200)
        scene.service.shells[0].folder = "/private/tmp/app-pedidos/api"
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.scroll(-2000, -2000)
        let cameraBefore = scene.canvas.camera
        try #require(!scene.canvas.bounds.intersects(scene.shownFrame(frameView)))

        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")
        #expect(scene.canvas.camera == cameraBefore)
        #expect(dialog.text.text == "npm está em execução na pasta api.")
        let centeredY = ((scene.canvas.bounds.height - dialog.card.frame.height) / 2).rounded()
        #expect(dialog.card.frame.minY == centeredY)
        scene.esc()
    }

    @Test func `window resize and theme change update layout and outline while close dialog is open`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 470, 330)
        scene.canvas.place([frameView.id: CGRect(x: 470, y: 330, width: 180, height: 120)])
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)

        scene.window.closeTerminal(nil)
        let dialog = try await scene.dialog("Fechar este terminal?")
        let displacedY = dialog.card.frame.minY
        let centeredLargeY = ((Metrics.window.height - dialog.card.frame.height) / 2).rounded()
        #expect(displacedY != centeredLargeY)

        // Switching theme while open updates the highlighted outline from light text color to dark text color.
        scene.window.appearance = NSAppearance(named: .darkAqua)
        try #require(await waitUntil { scene.canvas.theme == .dark })
        let darkShot = try scene.screenshot()
        let shown = scene.shownFrame(frameView)
        #expect(darkShot.color(Int(shown.midX), Int(shown.minY) - 2).isClose(Tokens.of(.dark).text))

        scene.window.appearance = NSAppearance(named: .aqua)
        try #require(await waitUntil { scene.canvas.theme == .light })
        let lightShot = try scene.screenshot()
        #expect(lightShot.color(Int(shown.midX), Int(shown.minY) - 2).isClose(Tokens.of(.light).text))

        // Resizing the window keeps the dialog inside bounds and recalculates target overlap.
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(dialog.card.frame))
        let centeredSmallY = ((Metrics.minWindow.height - dialog.card.frame.height) / 2).rounded()
        #expect(dialog.card.frame.minY == centeredSmallY)
        scene.esc()
    }

    @Test func `selection rings hide while close dialog is open and return on cancel`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let first = try await scene.open(at: 100, 120)
        let second = try await scene.open(at: 560, 120)
        scene.canvas.place([
            first.id: CGRect(x: 100, y: 120, width: 440, height: 280),
            second.id: CGRect(x: 560, y: 120, width: 440, height: 280),
        ])
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.canvas.arrange.onSelect?([first.elementID, second.elementID])
        try #require(first.isSelected && second.isSelected)

        scene.click(first.closeButton)
        let dialog = try await scene.dialog("Fechar este terminal?")
        #expect(first.isDialogTarget && first.isOutlined)
        #expect(!second.isSelected && !second.isOutlined)

        scene.click(dialog.cancelButton)
        #expect(scene.canvas.dialog == nil && scene.canvas.highlightedFrame == nil)
        #expect(first.isSelected && second.isSelected)
        #expect(first.isOutlined && second.isOutlined)
    }

    @Test func `focused terminal exiting on its own during close dialog clears highlight without stealing focus`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let other = try await scene.open(at: 100, 120)
        let busy = try await scene.open(at: 560, 120)
        scene.service.shells[1].inForeground = .program(name: "npm", agent: nil)
        try #require(busy.isFocused)

        scene.window.closeTerminal(nil)
        _ = try await scene.dialog("Fechar este terminal?")
        #expect(scene.canvas.highlightedFrame === busy)

        scene.service.shells[1].exit()
        #expect(await waitUntil { scene.canvas.dialog == nil && scene.canvas.frameViews.map(\.id) == [other.id] })
        #expect(scene.canvas.highlightedFrame == nil)
        #expect(!other.isFocused && !other.isOutlined)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct QuitDialogClarityTests {
    private static func samplePrograms(_ count: Int) -> [RunningProgram] {
        let pairs: [(String, String)] = [
            ("Claude Code", "/casa/pessoa/app-pedidos/filtros"),
            ("Codex", "/casa/pessoa/app-pedidos/filtros"),
            ("Antigravity", "/casa/pessoa/app-pedidos/timeout"),
            ("npm", "/casa/pessoa/app-pedidos/api"),
            ("vim", "/casa/pessoa/app-pedidos/docs"),
            ("swift", "/casa/pessoa/app-pedidos/build"),
            ("node", "/casa/pessoa/app-pedidos/web"),
            ("python3", "/casa/pessoa/app-pedidos/scripts"),
            ("tail", "/casa/pessoa/app-pedidos/logs"),
        ]
        return (0..<count).map { index in
            let pair = pairs[index % pairs.count]
            return RunningProgram(id: TerminalID(), program: pair.0, folder: pair.1)
        }
    }

    @Test(arguments: Theme.allCases)
    func `quit dialog grows up to six rows, wraps explanations naturally, and scrolls with fade behind scroller`(
        theme: Theme
    ) throws {
        Fonts.register()
        let home = "/casa/pessoa"

        // 1 program: singular heading, one row, no scroll or fade.
        let one = DialogView(.question(.running(Self.samplePrograms(1)), home: home), theme: theme) { _ in }
        one.frame = CGRect(origin: .zero, size: Metrics.window)
        one.layout()
        let oneList = try #require(one.programList)
        #expect(one.text.text == "Em execução  ·  1 programa")
        #expect(oneList.frame.height == 28)
        #expect(!oneList.canScroll && !oneList.showsTopFade && !oneList.showsBottomFade)

        // 5 programs: 444 pt height, 28 pt row pitch, folder column at +165 pt, bold lead-ins and natural line breaks.
        let five = DialogView(.question(.running(Self.samplePrograms(5)), home: home), theme: theme) { _ in }
        five.frame = CGRect(origin: .zero, size: Metrics.window)
        five.layout()
        let fiveList = try #require(five.programList)
        #expect(five.text.text == "Em execução  ·  5 programas")
        #expect(five.card.frame.width == 539)
        #expect(abs(five.card.frame.height - 444) <= 0.5, "\(five.card.frame.height)")
        #expect(fiveList.frame.height == 140)
        #expect(fiveList.rows[1].frame.minY - fiveList.rows[0].frame.minY == 28)
        #expect(fiveList.rows[0].folderArea.frame.minX == 165)
        #expect(!fiveList.canScroll && !fiveList.showsTopFade && !fiveList.showsBottomFade)
        #expect(five.secondary.leadIn?.prefix == "Deixar rodando")
        #expect(five.note?.leadIn?.prefix == "Encerrar tudo")
        #expect(five.secondary.leadIn?.color == Tokens.of(theme).text.ns)
        #expect(five.titles == ["Cancelar", "Deixar rodando", "Encerrar tudo"])
        #expect(five.buttons.map(\.frame.width) == [110, 154, 141])
        #expect(five.buttons.map(\.style) == [.normal, .normal, .destructive])

        // Explanation widths wrap before "30 minutos" and after "Ao reabrir, os" / "prontos para novos".
        let note = try #require(five.note)
        #expect(five.secondary.frame.height == 40)
        #expect(note.frame.height == 60)
        #expect(Self.wrappedLines(of: five.secondary) == [
            "Deixar rodando fecha só a janela. O Nexo se encerra",
            "30 minutos depois que o último programa terminar.",
        ])
        #expect(Self.wrappedLines(of: note) == [
            "Encerrar tudo interrompe os programas. Ao reabrir, os",
            "terminais voltam com o texto anterior, prontos para novos",
            "comandos. Nada roda de novo sozinho.",
        ])

        // VoiceOver announces the heading once (not duplicated on the scroll area).
        #expect(fiveList.scrollView.accessibilityLabel()?.isEmpty != false)
        #expect(Self.spokenTexts(in: five).filter { $0 == "Em execução  ·  5 programas" }.count == 1)

        // 6 programs: grows card by one row, no scroll or fade.
        let six = DialogView(.question(.running(Self.samplePrograms(6)), home: home), theme: theme) { _ in }
        six.frame = CGRect(origin: .zero, size: Metrics.window)
        six.layout()
        let sixList = try #require(six.programList)
        #expect(sixList.frame.height == 168)
        #expect(six.card.frame.height - five.card.frame.height == 28)
        #expect(!sixList.canScroll && !sixList.showsTopFade && !sixList.showsBottomFade)

        // 8 programs: capped below seven rows, scrollable, fade only on edges with more content and behind the scrollbar.
        let eight = DialogView(.question(.running(Self.samplePrograms(8)), home: home), theme: theme) { _ in }
        eight.frame = CGRect(origin: .zero, size: Metrics.window)
        eight.layout()
        let eightList = try #require(eight.programList)
        #expect(eight.text.text == "Em execução  ·  8 programas")
        #expect(eightList.frame.height == 190)
        #expect(eightList.canScroll)
        #expect(!eightList.showsTopFade && eightList.showsBottomFade)

        let siblings = eightList.scrollView.subviews
        let contentIndex = try #require(siblings.firstIndex { $0 === eightList.scrollView.contentView })
        let scroller = try #require(eightList.scrollView.verticalScroller)
        let scrollerIndex = try #require(siblings.firstIndex { $0 === scroller })
        for fade in eightList.fadeViews {
            #expect(fade.superview === eightList.scrollView)
            let fadeIndex = try #require(siblings.firstIndex { $0 === fade })
            #expect(fadeIndex > contentIndex && fadeIndex < scrollerIndex)
        }

        eightList.scroll(by: 15)
        #expect(eightList.showsTopFade && eightList.showsBottomFade)

        eightList.scroll(to: .greatestFiniteMagnitude)
        #expect(eightList.showsTopFade && !eightList.showsBottomFade)
    }

    @Test(arguments: [Theme.light, .dark])
    func `the fade of the program list stays inside the list`(theme: Theme) throws {
        let scene = Scene()
        let dialog = DialogView(.question(.running(Self.samplePrograms(9)), home: "/casa/pessoa"), theme: theme) { _ in }
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()
        let list = try #require(dialog.programList)
        list.scroll(by: 25)
        try #require(list.showsTopFade && list.showsBottomFade)
        let card = scene.canvas.convert(dialog.card.bounds, from: dialog.card)
        let faded = try scene.screenshot()
        let strips = list.fadeViews.map { scene.canvas.convert($0.bounds, from: $0) }
        list.fadeViews.forEach { $0.isHidden = true }
        let plain = try scene.screenshot()
        for strip in strips {
            for y in Int(strip.minY.rounded(.up))..<Int(strip.maxY) {
                for x in [15, Int(card.minX) - 40, Int(strip.minX) - 4, Int(strip.maxX) + 4, Int(card.maxX) + 40] {
                    #expect(faded.color(x, y) == plain.color(x, y))
                }
            }
        }
    }

    @Test func `keyboard scrolls the program list while keeping focus on buttons and blocking Return`() throws {
        let scene = Scene()
        var answer: Int?
        let dialog = DialogView(.question(.running(Self.samplePrograms(9)), home: "/casa/pessoa"), theme: .light) {
            answer = $0
            scene.canvas.show(dialog: nil)
        }
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()
        let list = try #require(dialog.programList)
        try #require(list.canScroll && list.scrollOffset == 0)
        #expect(scene.window.firstResponder === dialog.buttons[0])

        scene.key(Direction.down.key, code: 125)
        #expect(list.scrollOffset == 28)
        #expect(list.showsTopFade && list.showsBottomFade)
        #expect(scene.window.firstResponder === dialog.buttons[0])

        scene.key(String(UnicodeScalar(NSPageDownFunctionKey)!), code: 121)
        #expect(list.scrollOffset > 28)

        scene.key(String(UnicodeScalar(NSEndFunctionKey)!), code: 119)
        #expect(list.scrollOffset == list.maxScrollOffset)
        #expect(list.showsTopFade && !list.showsBottomFade)

        scene.key(Direction.up.key, code: 126)
        #expect(list.scrollOffset == list.maxScrollOffset - 28)
        #expect(list.showsBottomFade)

        scene.key(String(UnicodeScalar(NSHomeFunctionKey)!), code: 115)
        #expect(list.scrollOffset == 0)
        #expect(!list.showsTopFade && list.showsBottomFade)

        // Tab cycles the three buttons, Return confirms nothing, Esc cancels.
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === dialog.buttons[1])
        scene.key("\r", code: 36)
        #expect(answer == nil && scene.canvas.dialog === dialog)
        scene.esc()
        #expect(answer == 0 && scene.canvas.dialog == nil)
    }

    @Test func `scrolling over the quit list moves the list without reaching a terminal underneath or the canvas`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let under = try await scene.open(at: 260, 180)
        scene.canvas.place([under.id: CGRect(x: 260, y: 180, width: 600, height: 420)])
        try await scene.print(1...80, in: scene.service.shells[0], under)
        let lineBefore = under.firstLine
        let cameraBefore = scene.canvas.camera

        let dialog = DialogView(.question(.running(Self.samplePrograms(8)), home: "/casa/pessoa"), theme: .light) { _ in }
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()

        let list = try #require(dialog.programList)
        let listCenter = scene.center(list)
        try #require(scene.shownFrame(under).contains(listCenter))
        try #require(list.canScroll && list.scrollOffset == 0)
        let hit = try #require(scene.canvas.hitTest(scene.canvas.convert(listCenter, to: scene.canvas.superview)))
        #expect(hit.isDescendant(of: list) && !hit.isDescendant(of: under))

        for phase in [1, 2, 4] as [Int64] {
            let event = try Self.scrollEvent(in: scene, deltaY: phase == 4 ? 0 : -40, at: listCenter, phase: phase)
            #expect(!scene.window.keeps(event))
        }
        // From here on AppKit moves the list, which follows a gesture only in a window that is on a screen.
        list.scroll(by: 40)
        #expect(list.scrollOffset > 0)
        #expect(list.showsTopFade)
        #expect(under.firstLine == lineBefore)
        #expect(scene.canvas.camera == cameraBefore)

        scene.scroll(80, 80, at: CGPoint(x: 20, y: 20))
        scene.pinch(to: 1.4, at: listCenter)
        #expect(under.firstLine == lineBefore)
        #expect(scene.canvas.camera == cameraBefore)
    }

    @Test(arguments: Theme.allCases)
    func `short window shrinks the program list first and keeps title, explanations and buttons visible`(
        theme: Theme
    ) throws {
        Fonts.register()
        let dialog = DialogView(.question(.running(Self.samplePrograms(6)), home: "/casa/pessoa"), theme: theme) { _ in }
        let list = try #require(dialog.programList)
        func resize(_ size: CGSize) {
            dialog.frame = CGRect(origin: .zero, size: size)
            dialog.layoutSubtreeIfNeeded()
        }
        func expectOrder() throws {
            #expect(dialog.bounds.contains(dialog.card.frame))
            #expect(dialog.title.frame.maxY <= dialog.text.frame.minY)
            #expect(dialog.text.frame.maxY <= list.frame.minY)
            #expect(list.frame.maxY < dialog.secondary.frame.minY)
            let note = try #require(dialog.note)
            #expect(dialog.secondary.frame.maxY < note.frame.minY)
            #expect(note.frame.maxY < dialog.buttons[0].frame.minY)
            #expect(dialog.buttons.allSatisfy { dialog.card.bounds.contains($0.frame) })
        }
        // The smallest window has room for all of them.
        resize(Metrics.minWindow)
        #expect(list.frame.height == list.naturalHeight && !list.canScroll)
        try expectOrder()

        resize(CGSize(width: Metrics.minWindow.width, height: 400))
        #expect(list.frame.height < list.naturalHeight)
        #expect(list.canScroll && !list.showsTopFade && list.showsBottomFade)
        try expectOrder()

        // Growing the window back clamps scroll offset to 0 when all 6 rows fit again.
        list.scroll(to: .greatestFiniteMagnitude)
        #expect(list.scrollOffset > 0)
        resize(Metrics.window)
        #expect(list.scrollOffset == 0 && !list.canScroll && !list.showsTopFade && !list.showsBottomFade)
    }

    @Test func `long names truncate in the middle preserving start and end, expose tooltips, and VoiceOver reads every row`() throws {
        Fonts.register()
        let home = "/casa/pessoa"
        let programs = (1...9).map { index in
            RunningProgram(
                id: TerminalID(),
                program: "programa-com-nome-muito-comprido-numero-\(index)-abcdefghijkl",
                folder: "\(home)/workspace/pasta-com-nome-muito-comprido-numero-\(index)-xyz"
            )
        }
        let dialog = DialogView(.question(.running(programs), home: home), theme: .light) { _ in }
        dialog.frame = CGRect(origin: .zero, size: Metrics.window)
        dialog.layout()

        let list = try #require(dialog.programList)
        #expect(list.rows.count == 9)
        for (index, row) in list.rows.enumerated() {
            let number = index + 1
            let expectedName = "programa-com-nome-muito-comprido-numero-\(number)-abcdefghijkl"
            let expectedFolder = "pasta-com-nome-muito-comprido-numero-\(number)-xyz"
            let expectedFull = "~/workspace/\(expectedFolder)"
            #expect(row.nameArea.toolTip == expectedName)
            #expect(row.folderArea.toolTip == expectedFull)
            // Middle truncation keeps both the beginning and the ending inside the column width.
            #expect(row.nameLabel.text.hasPrefix("prog"))
            #expect(row.nameLabel.text.contains("…"))
            #expect(row.nameLabel.text.hasSuffix("ijkl"))
            #expect(row.nameLabel.text.count < expectedName.count)
            #expect(row.nameLabel.naturalWidth <= row.nameLabel.frame.width)
            #expect(row.folderLabel.text.hasPrefix("pasta-"))
            #expect(row.folderLabel.text.contains("…"))
            #expect(row.folderLabel.text.hasSuffix("-xyz"))
            #expect(row.folderLabel.text.count < expectedFolder.count)
            #expect(row.folderLabel.naturalWidth <= row.folderLabel.frame.width)
            #expect(row.isAccessibilityElement())
            #expect(row.accessibilityValue() as? String == "\(expectedName), \(expectedFolder)")
        }
        // VoiceOver reaches all 9 rows from the dialog, including rows past the 6th.
        let accessibleRows = Self.accessibleRows(in: dialog)
        #expect(accessibleRows.count == 9)
        #expect(accessibleRows.last?.accessibilityValue() as? String
            == "programa-com-nome-muito-comprido-numero-9-abcdefghijkl, pasta-com-nome-muito-comprido-numero-9-xyz")
    }

    @Test(arguments: Theme.allCases)
    func `version-mismatch dialog reuses the scrollable list with its own texts and buttons`(theme: Theme) throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let summaries = Self.samplePrograms(8).map { HelloResponse.Summary(program: $0.program, folder: $0.folder) }
        let busy = DialogView(
            .otherVersion(HelloResponse(version: 7, terminals: summaries), home: "/casa/pessoa", windowVersion: 24),
            theme: theme
        ) { _ in }
        scene.canvas.show(dialog: busy)
        scene.window.layoutIfNeeded()

        let list = try #require(busy.programList)
        #expect(busy.title.text == "Os terminais abertos são de outra versão do Nexo")
        #expect(busy.text.text == "Encerrar vai parar:")
        #expect(busy.secondary.text == "Eles voltam no mesmo lugar, com o texto anterior e um shell novo.")
        #expect(busy.titles == ["Sair", "Encerrar e continuar"])
        #expect(list.frame.height == 190 && list.canScroll && !list.showsTopFade && list.showsBottomFade)
        #expect(Self.spokenTexts(in: busy).filter { $0 == "Encerrar vai parar:" }.count == 1)

        // Keyboard scrolling and VoiceOver work the same as in the quit dialog.
        scene.key(Direction.down.key, code: 125)
        #expect(list.scrollOffset == 28 && list.showsTopFade)
        let rows = Self.accessibleRows(in: busy)
        #expect(rows.count == 8)

        // Fits in 640×480 with title, explanation and buttons visible.
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(busy.card.frame))
        #expect(busy.buttons.allSatisfy { busy.card.bounds.contains($0.frame) })

        // Without running programs, no list is shown.
        let idle = DialogView(
            .otherVersion(HelloResponse(version: 7, terminals: [.init(program: nil, folder: "/tmp")]), home: "/"),
            theme: theme
        ) { _ in }
        #expect(idle.programList == nil)
        #expect(idle.text.text == "Nenhum programa está rodando.")
    }

    private static func accessibleRows(in root: NSView) -> [ProgramRowView] {
        accessibilityTree(in: root).compactMap { $0 as? ProgramRowView }
    }

    private static func spokenTexts(in root: NSView) -> [String] {
        accessibilityTree(in: root).flatMap { element -> [String] in
            var result: [String] = []
            if let label = element.accessibilityLabel(), !label.isEmpty { result.append(label) }
            if let value = element.accessibilityValue() as? String, !value.isEmpty { result.append(value) }
            return result
        }
    }

    private static func accessibilityTree(in root: NSView) -> [any NSAccessibilityProtocol] {
        func inside(_ element: any NSAccessibilityProtocol, _ depth: Int) -> [any NSAccessibilityProtocol] {
            guard depth < 20 else { return [] }
            let children = (element.accessibilityChildren() ?? []).compactMap { $0 as? any NSAccessibilityProtocol }
            return children + children.flatMap { inside($0, depth + 1) }
        }
        return inside(root, 0)
    }

    /// Computes the wrapped lines of a multi-line `TextLabel` at its laid-out width using `NSLayoutManager`.
    private static func wrappedLines(of label: TextLabel) -> [String] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        if let pitch = label.linePitch {
            paragraph.lineSpacing = pitch - (label.font.ascender - label.font.descender + label.font.leading)
        }
        let storage = NSTextStorage(
            string: label.text,
            attributes: [.font: label.font, .foregroundColor: label.color, .paragraphStyle: paragraph]
        )
        if let leadIn = label.leadIn, label.text.hasPrefix(leadIn.prefix) {
            storage.addAttributes(
                [.font: leadIn.font, .foregroundColor: leadIn.color],
                range: NSRange(location: 0, length: (leadIn.prefix as NSString).length)
            )
        }
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: label.frame.width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let string = label.text as NSString
        var lines: [String] = []
        var glyphIndex = 0
        while glyphIndex < layout.numberOfGlyphs {
            var range = NSRange(location: 0, length: 0)
            layout.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: &range)
            let charRange = layout.characterRange(forGlyphRange: range, actualGlyphRange: nil)
            lines.append(string.substring(with: charRange).trimmingCharacters(in: .whitespaces))
            glyphIndex = NSMaxRange(range)
        }
        return lines
    }

    private static func scrollEvent(in scene: Scene, deltaY: Int32, at point: CGPoint, phase: Int64) throws -> NSEvent {
        let source = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: deltaY, wheel2: 0, wheel3: 0
        ))
        source.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        source.location = .zero
        let zero = try #require(NSEvent(cgEvent: source)).locationInWindow
        let place = scene.canvas.convert(point, to: nil)
        source.location = CGPoint(x: place.x - zero.x, y: zero.y - place.y)
        return try #require(NSEvent(cgEvent: source))
    }
}
