import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let scales: [CGFloat] = [0.1, 0.42, 1, 1.55, 3]

private func isClose(_ a: CGFloat, _ b: CGFloat, _ slack: CGFloat = 0.01) -> Bool { abs(a - b) <= slack }

private func terminal(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: x, y: y, width: 540, height: 342) }

@MainActor
private func wheel(_ x: Int32, _ y: Int32, _ unit: CGScrollEventUnit) throws -> NSEvent {
    try #require(CGEvent(
        scrollWheelEvent2Source: nil, units: unit, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0
    ).flatMap(NSEvent.init(cgEvent:)))
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct CameraMovementTests {
    @Test func `the pinch keeps what is under the pointer, also over the focused terminal, and asks nothing of the service`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 400, 300)
        #expect(frameView.isFocused)
        let pointer = CGPoint(x: 600, y: 400)
        // The pointer starts at (200, 100) of the frame.
        func underPointer() -> CGPoint { scene.canvas.convert(CGPoint(x: 200, y: 100), from: frameView) }
        for scale in [0.42, 0.1, 1.55, 3] as [CGFloat] {
            scene.pinch(to: scale, at: pointer)
            #expect(isClose(scene.canvas.camera.scale, scale))
            #expect(isClose(underPointer().x, 600, 1) && isClose(underPointer().y, 400, 1))
            if scale == 0.42 {
                #expect(isClose(scene.canvas.camera.origin.x, -828.6, 0.1) && isClose(scene.canvas.camera.origin.y, -552.4, 0.1))
            }
        }
        for (asked, limit) in [(20, 3), (0.001, 0.1)] as [(CGFloat, CGFloat)] {
            scene.pinch(to: asked, at: pointer)
            #expect(scene.canvas.camera.scale == limit)
        }

        scene.pinch(to: 1, at: pointer)
        let before = scene.shownFrame(frameView)
        scene.scroll(120, 80)
        let after = scene.shownFrame(frameView)
        #expect(isClose(after.minX - before.minX, 120, 1) && isClose(after.minY - before.minY, 80, 1))
        #expect(scene.canvas.camera.scale == 1)

        #expect(frameView.frame == terminal(400, 300))
        #expect(frameView.surface.screen.terminalDimensions.cols == 62 && frameView.surface.screen.terminalDimensions.rows == 13)
        scene.key("a")
        #expect(await waitUntil { scene.service.shells[0].typed == "a" })
        #expect(scene.service.shells[0].resizes == 0)
    }

    @Test(.enabled(if: hasPTY)) func `a real shell goes on through zoom and movement, with the same size and variables`() async throws {
        let scene = Scene(service: TestService(realShell: ()))
        await scene.controller.start()
        scene.drawArea(terminal(400, 300))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0], pid = frameView.state.pid
        scene.key("TESTE=azul")
        scene.key("\r", code: 36)
        for scale in [0.42, 0.1, 1.55, 3, 0.42] as [CGFloat] { scene.pinch(to: scale, at: CGPoint(x: 600, y: 400)) }
        scene.scroll(120, 80)
        scene.key("echo \"<$(stty size) $TESTE $$>\"")
        scene.key("\r", code: 36)
        // Apart from the macro, which would write what the shell printed in the log.
        let answered = await waitUntil { frameView.text.contains("<13 62 azul \(pid)>") }
        #expect(answered)
    }

    @Test func `the trackpad moves in points on both axes, and a wheel, in lines`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let trackpad = try wheel(-30, 40, .pixel), common = try wheel(0, -2, .line)
        try #require(trackpad.hasPreciseScrollingDeltas && !common.hasPreciseScrollingDeltas)
        #expect(scene.window.keeps(trackpad))
        #expect(scene.canvas.camera.origin == CGPoint(x: 30, y: -40))
        #expect(scene.window.keeps(common))
        #expect(scene.canvas.camera.origin == CGPoint(x: 30, y: -40 - common.scrollingDeltaY * 19))
        #expect(common.scrollingDeltaY < 0)
    }

    @Test func `the cursor follows what comes under a still pointer`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 150)
        let text = scene.center(frameView.surface)
        scene.window.sendEvent(scene.pointer(.mouseMoved, text))
        #expect(NSCursor.current == .iBeam)
        scene.scroll(800, 0)
        #expect(NSCursor.current == .arrow)
        scene.scroll(-800, 0)
        #expect(NSCursor.current == .iBeam)
        // The controls have the hand over what takes a click.
        scene.openMap()
        let zoom = scene.canvas.zoomControls
        for button in [zoom.zoomOut, zoom.percentage, zoom.zoomIn, zoom.fitAll] {
            scene.window.sendEvent(scene.pointer(.mouseMoved, scene.center(button)))
            #expect(NSCursor.current == .pointingHand)
        }
    }

    @Test func `the tip goes with the X, and leaves when the X does`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let close = try await scene.open(at: 200, 150).closeButton
        close.mouseEntered(with: scene.pointer(.mouseEntered, scene.center(close)))
        let before = try #require(scene.canvas.tip).frame
        scene.scroll(5, 0)
        #expect(scene.canvas.tip?.frame == before.offsetBy(dx: 5, dy: 0))
        scene.scroll(200, 0)
        #expect(scene.canvas.tip == nil && !close.isHovered)
    }

    @Test func `twelve terminals follow 120 cameras in a row`() async throws {
        let scene = Scene()
        await scene.controller.start()
        for i in 0..<12 { try await scene.open(at: CGFloat(100 + i * 40), CGFloat(80 + i * 20)) }
        for shell in scene.service.shells {
            shell.emit((0..<12).map { "\r\n\u{1B}[3\($0 % 8)mline \($0) of text long enough to fill the row" }.joined() + "done")
        }
        try #require(await waitUntil { scene.canvas.frameViews.allSatisfy { $0.text.contains("done") } })
        scene.canvas.frameViews.forEach { $0.surface.screen.publishFrame() }
        let clock = ContinuousClock()
        let movement = clock.measure { for _ in 0..<120 { scene.scroll(-3, -1) } } / 120
        let pinch = clock.measure {
            for i in 0..<120 { scene.pinch(to: 0.42 + CGFloat(i) * 0.005, at: CGPoint(x: 600, y: 400)) }
        } / 120
        func draw(_ layer: CALayer) {
            layer.display()
            layer.sublayers?.forEach(draw)
        }
        let drawing = clock.measure { for _ in 0..<5 { scene.canvas.frameViews.forEach { draw($0.layer!) } } } / 5
        print("12 terminals: \(movement) per movement, \(pinch) per step of the pinch, \(drawing) to draw all of them again")
        #expect(isClose(scene.canvas.camera.scale, 1.015))
        #expect(scene.service.shells.allSatisfy { $0.resizes == 0 })
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ScaledContentTests {
    /// A camera at this scale with this point of the document at this place on the screen.
    private func camera(_ scale: CGFloat, _ document: CGPoint, at view: CGPoint) -> Camera {
        Camera(origin: CGPoint(x: document.x - view.x / scale, y: document.y - view.y / scale), scale: scale)
    }

    /// `top` is where the frame starts on the screen: in the open, and right below the header of the window.
    @Test(arguments: scales, [150, 80] as [CGFloat])
    func `click, selection and X reach their target at any scale`(scale: CGFloat, top: CGFloat) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        scene.service.shells[0].emit("\u{1B}[H\u{1B}[2JIl1 O0 abc")
        try #require(await waitUntil { frameView.text.contains("abc") })
        scene.canvas.show(camera(scale, CGPoint(x: 100, y: 100), at: CGPoint(x: 300, y: top)))
        scene.click(at: Scene.empty)
        #expect(!frameView.isFocused)

        // A cell is 8 × 19, and the text starts at (20, 58) of the frame. "abc" goes from column 7 to 9, and the cell where
        // a drag ends stays out of the selection.
        func shown(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: 300 + x * scale, y: top + y * scale) }
        let start = shown(20 + 7 * 8 + 1, 67), end = shown(20 + 10 * 8 + 1, 67)
        scene.mouse(.leftMouseDown, start.x, start.y)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        scene.mouse(.leftMouseUp, end.x, end.y)
        #expect(frameView.isFocused)
        frameView.surface.screen.copy(self)
        #expect(scene.clipboard.text == "abc")

        scene.window.sendEvent(scene.pointer(.mouseMoved, start))
        #expect(NSCursor.current == .iBeam)
        let header = shown(200, 28)
        scene.window.sendEvent(scene.pointer(.mouseMoved, header))
        #expect(NSCursor.current == .arrow)

        // The X is at (513, 28) of the frame. Here the frame moves so that it shows also at 300%.
        scene.canvas.show(camera(scale, CGPoint(x: 100 + 513, y: 100), at: CGPoint(x: 800, y: top)))
        #expect(scene.window.actions.isEmpty)
        let close = CGPoint(x: 800, y: top + 28 * scale)
        scene.mouse(.leftMouseDown, close.x, close.y)
        scene.mouse(.leftMouseUp, close.x, close.y)
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(scene.service.shells[0].terminated)
    }

    @Test func `a terminal that goes beyond the desk leaves the header to the window, and the macOS buttons come first`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 200, 100)
        scene.click(at: Scene.empty)
        scene.scroll(-190, -90)
        #expect(scene.shownFrame(frameView).origin == CGPoint(x: 10, y: 10))
        #expect(scene.window.zone(at: scene.canvas.convert(CGPoint(x: 28, y: 34), to: nil)) == .macButton)
        // Where the header of the frame would be, and beside its text.
        for start in [CGPoint(x: 400, y: 34), CGPoint(x: 90, y: 300)] {
            scene.window.actions = []
            scene.mouse(.leftMouseDown, start.x, start.y)
            scene.mouse(.leftMouseDragged, start.x + 50, start.y)
            scene.mouse(.leftMouseUp, start.x + 50, start.y)
            #expect(scene.window.actions == [.move], "\(start)")
        }
        #expect(!frameView.isFocused && scene.shownFrame(frameView).origin == CGPoint(x: 10, y: 10))
        // What is on the desk still takes the click.
        scene.click(at: CGPoint(x: 300, y: 200))
        #expect(frameView.isFocused)
    }

    @Test(arguments: [0.42, 3] as [CGFloat])
    func `the text is drawn with the pixels it takes on the screen`(scale: CGFloat) async throws {
        let scene = Scene()
        await scene.controller.start()
        let layer = try #require(try await scene.open(at: 100, 100).surface.screen.layer)
        scene.canvas.show(Camera(scale: scale))
        layer.display()
        // Otherwise the screen would stretch an image made for 100%.
        #expect(isClose(layer.contentsScale, scale * scene.window.backingScaleFactor))
    }

    /// Without the shadow, AppKit leaves the empty cells transparent in the image, and with it that depends on the machine.
    @Test(arguments: [true, false])
    func `at 42% the letters differ and the blocks have no gap`(hasShadow: Bool) async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        if !hasShadow { frameView.layer?.shadowOpacity = 0 }
        // 126 whole points to the right and down.
        scene.canvas.show(Camera(origin: CGPoint(x: -300, y: -300), scale: 0.42))
        /// The pixels of the first cell, on a screen of 2 per point.
        func firstCell(_ letter: String) async throws -> [Int] {
            shell.emit("\u{1B}[H\u{1B}[2J\(letter)\r\n\(String(repeating: "█", count: 20))\r\n")
            try #require(await waitUntil { frameView.text.hasPrefix(letter) })
            let image = try scene.screenshot(pixelsPerPoint: 2)
            // The text starts at (120, 158) of the document, and a cell is 8 × 19.
            let pixel: CGFloat = 0.42 * 2, moved: CGFloat = 126 * 2, text = TerminalPalette.of(.light).text, background = TerminalPalette.of(.light).background
            let cell = CGRect(
                x: moved + 120 * pixel, y: moved + 158 * pixel, width: 8 * pixel, height: 19 * pixel
            ).integral
            // The middle of the row of blocks, half a cell away from each end.
            let row = Int(moved + 186.5 * pixel), first = Int(moved + 124 * pixel), last = Int(moved + 276 * pixel)
            for x in first...last { #expect(image.color(x, row).isClose(text), "\(letter), \(x)") }
            var pixels: [Int] = []
            for y in Int(cell.minY)..<Int(cell.maxY) {
                for x in Int(cell.minX)..<Int(cell.maxX) { pixels.append(image.red(x, y, over: background)) }
            }
            return pixels
        }
        let cells = [try await firstCell("I"), try await firstCell("l"), try await firstCell("1")]
        for (a, b) in [(0, 1), (0, 2), (1, 2)] {
            // At least two pixels change by more than a quarter of the way from black to white.
            let different = zip(cells[a], cells[b]).filter { abs($0 - $1) > 64 }.count
            #expect(different >= 2, "\(a), \(b)")
        }
    }

    @Test func `the desk has no grid, and stays as it is while the camera moves`() async throws {
        let scene = Scene()
        await scene.controller.start()
        func desk() throws -> [ColorValue] {
            let image = try scene.screenshot()
            return (200..<300).map { image.color($0, 410) }
        }
        let before = try desk()
        // The desk well has a vertical gradient that Core Graphics dithers by at most one step per channel across a row.
        #expect(before.allSatisfy { $0.isClose(before[0]) })
        #expect(Surface.of(.well, scene.canvas.theme).paints(before[0]))
        scene.scroll(7, 3)
        scene.pinch(to: 1.56, at: CGPoint(x: 600, y: 400))
        #expect(try desk() == before)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ZoomControlsTests {
    private func press(_ scene: Scene, _ button: NSView) { scene.click(button) }

    @Test(arguments: [(Metrics.window, CGPoint(x: 800, y: 648)), (Metrics.minWindow, CGPoint(x: 330, y: 358))])
    func `each control works, whole, around the middle of the desk`(window: CGSize, corner: CGPoint) async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open(at: 100, 100)
        scene.window.setContentSize(window)
        scene.window.layoutIfNeeded()
        scene.openMap()
        let zoom = scene.canvas.zoomControls, middle = CGPoint(x: scene.canvas.desk.midX, y: scene.canvas.desk.midY)
        #expect(zoom.frame == CGRect(origin: corner, size: CGSize(width: 272, height: 44)))
        #expect(scene.canvas.mapPanel?.frame.contains(zoom.frame) == true && scene.canvas.desk.contains(zoom.frame))
        #expect(zoom.percentage.text == "100%")
        for (button, text) in [
            (zoom.zoomOut, "80%"), (zoom.zoomOut, "64%"), (zoom.percentage, "100%"), (zoom.zoomIn, "125%"), (zoom.percentage, "100%"),
        ] {
            press(scene, button)
            #expect(zoom.percentage.text == text)
            let center = scene.canvas.camera.toDocument(middle)
            #expect(isClose(center.x, middle.x) && isClose(center.y, middle.y))
        }
        for (button, scale, text) in [(zoom.zoomOut, 0.1, "10%"), (zoom.zoomIn, 3, "300%")] as [(ZoomButton, CGFloat, String)] {
            for _ in 0..<20 { press(scene, button) }
            let camera = scene.canvas.camera
            #expect(camera.scale == scale && zoom.percentage.text == text)
            press(scene, button)
            #expect(scene.canvas.camera == camera)
        }
        press(scene, zoom.fitAll)
        #expect(zoom.percentage.text == "\(Int((scene.canvas.camera.scale * 100).rounded()))%")
        #expect(scene.canvas.desk.contains(scene.shownFrame(scene.canvas.frameViews[0])))
        // The map gives the keyboard back.
        scene.pressMap()
        #expect(scene.canvas.mapPanel == nil && scene.canvas.frameViews[0].isFocused)
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    @Test func `VoiceOver finds the five controls, and the scale`() async {
        let scene = Scene()
        await scene.controller.start()
        scene.openMap()
        let zoom = scene.canvas.zoomControls
        let buttons = [scene.canvas.toolbar.mapButton, zoom.zoomOut, zoom.percentage, zoom.zoomIn, zoom.fitAll]
        #expect(buttons.allSatisfy { $0.isAccessibilityElement() && $0.accessibilityRole() == .button })
        #expect(buttons.map { $0.accessibilityLabel() } == ["Mapa do projeto", "Afastar", "Tamanho real", "Aproximar", "Enquadrar tudo"])
        #expect(zoom.percentage.accessibilityValue() as? String == "100%")
        #expect(zoom.zoomOut.accessibilityPerformPress())
        #expect(zoom.percentage.accessibilityValue() as? String == "80%")
    }

    @Test(arguments: Theme.allCases)
    func `the controls have the colors of the theme`(theme: Theme) async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.openMap()
        // Changes while they are on the screen.
        scene.window.appearance = NSAppearance(named: theme == .light ? .darkAqua : .aqua)
        _ = try scene.screenshot()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let image = try scene.screenshot(pixelsPerPoint: 2), tokens = Tokens.of(theme), zoom = scene.canvas.zoomControls
        func has(_ color: ColorValue, _ button: NSView) -> Bool {
            let frame = scene.canvas.convert(button.bounds, from: button)
            return image.has(color, in: CGRect(x: frame.minX * 2, y: frame.minY * 2, width: frame.width * 2, height: frame.height * 2))
        }
        for button in [zoom.zoomOut, zoom.zoomIn, zoom.fitAll] { #expect(has(tokens.secondary, button)) }
        // Of what is open.
        #expect(has(tokens.blue, scene.canvas.toolbar.mapButton))
        #expect(has(tokens.text, zoom.percentage))
    }

    @Test func `the menu does the same, with its shortcuts`() async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open(at: 100, 100)
        let menu = try #require(NexoApp.menu().item(withTitle: "Visualizar")?.submenu)
        #expect(menu.items.filter { !$0.isHidden }.map(\.title) == ["Aproximar", "Afastar", "Tamanho real", "Enquadrar tudo"])
        #expect(menu.items.map(\.keyEquivalent) == ["+", "=", "-", "0", "9"])
        #expect(menu.items.allSatisfy { $0.keyEquivalentModifierMask == .command && (!$0.isHidden || $0.allowsKeyEquivalentWhenHidden) })
        for (index, text) in [(0, "125%"), (3, "100%"), (1, "125%"), (2, "100%"), (2, "80%"), (4, "100%")] {
            let item = menu.items[index]
            #expect(scene.window.validateMenuItem(item))
            #expect(scene.window.tryToPerform(try #require(item.action), with: item))
            #expect(scene.canvas.zoomControls.percentage.text == text)
        }
        // A shortcut the menu refuses gets to the window, and stops there.
        for (key, plain) in [("+", "+"), ("=", "="), ("-", "-"), ("0", "0"), ("9", "9")] { scene.key(key, without: plain, .command) }
        scene.key("a")
        #expect(await waitUntil { scene.service.shells[0].typed == "a" })
    }

    private func everyCommand(_ scene: Scene) {
        scene.scroll(100, 100)
        scene.pinch(to: 2, at: CGPoint(x: 600, y: 400))
        let zoom = scene.canvas.zoomControls
        for button in [zoom.zoomOut, zoom.percentage, zoom.zoomIn, zoom.fitAll] { _ = button.accessibilityPerformPress() }
        for item in NexoApp.menu().item(withTitle: "Visualizar")!.submenu!.items {
            #expect(!scene.window.validateMenuItem(item))
            _ = scene.window.tryToPerform(item.action!, with: item)
        }
    }

    @Test func `nothing moves the camera while drawing or behind the question`() async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open(at: 100, 100)
        scene.scroll(10, 20)
        let camera = scene.canvas.camera
        scene.pickTool()
        scene.mouse(.leftMouseDown, 300, 500)
        everyCommand(scene)
        scene.mouse(.leftMouseDragged, 600, 700)
        everyCommand(scene)
        #expect(scene.canvas.camera == camera && scene.canvas.preview != nil)
        scene.esc()
        scene.mouse(.leftMouseUp, 600, 700)

        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        everyCommand(scene)
        scene.click(scene.canvas.toolbar.mapButton)
        #expect(scene.canvas.camera == camera && scene.canvas.mapPanel == nil)
        scene.esc()
        scene.scroll(1, 0)
        #expect(scene.canvas.camera != camera)
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    @Test func `with the tool on and nothing being drawn, the camera moves and the tool stays`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pickTool()
        scene.pinch(to: 0.5, at: CGPoint(x: 600, y: 400))
        #expect(scene.canvas.camera.scale == 0.5)
        scene.openMap()
        press(scene, scene.canvas.zoomControls.percentage)
        #expect(scene.canvas.camera.scale == 1)
        #expect(scene.canvas.isToolActive && scene.canvas.preview == nil)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ShowAllTests {
    /// The terminals of a layout, all alive.
    private func scene(_ frames: [CGRect]) async throws -> Scene {
        let first = Scene()
        await first.controller.start()
        for _ in frames { try await first.open() }
        let ids = first.canvas.frameViews.map(\.id.value)
        return try await first.reopen(with: CanvasDocument(
            id: Scene.project, nodes: zip(ids, frames).map { CanvasNode(terminal: $0, frame: $1) },
            camera: SavedCamera(camera: Camera(), viewport: Metrics.window)
        ))
    }

    private func union(_ scene: Scene) -> CGRect {
        scene.canvas.frameViews.map(scene.shownFrame).reduce(CGRect.null) { $0.union($1) }
    }

    @Test func `with everything out of view, a button brings it all back`() async throws {
        let scene = try await scene([terminal(100, 100), terminal(900, 100), terminal(100, 900), terminal(2100, 1400)])
        #expect(scene.canvas.showItems == nil)
        scene.scroll(3000, 3000)
        #expect(scene.canvas.showItems == nil)
        try #require(await waitUntil { scene.canvas.showItems != nil })
        let button = try #require(scene.canvas.showItems)
        #expect(button.label.text == "Mostrar os 4 itens do canvas")
        #expect(isClose(button.frame.midX, 600, 1) && button.frame.width == button.label.naturalWidth + 38)
        #expect(button.frame.minY == 390 && button.frame.height == 42)
        #expect(!button.acceptsFirstResponder)

        // It leaves on its own with a frame in view, and comes back.
        scene.scroll(-2500, -2500)
        #expect(scene.canvas.showItems == nil)
        scene.scroll(2500, 2500)
        try #require(await waitUntil { scene.canvas.showItems != nil })

        scene.click(try #require(scene.canvas.showItems))
        #expect(scene.canvas.showItems == nil)
        let shown = union(scene)
        #expect(isClose(shown.midX, 600, 1) && isClose(shown.midY, 418, 1))
        #expect(CGRect(x: 119, y: 95, width: 962, height: 646).contains(shown))
        #expect(scene.canvas.zoomControls.percentage.text == "38%")
    }

    @Test func `with one terminal the button says so, and it shows at its real size`() async throws {
        let scene = try await scene([terminal(100, 100)])
        scene.scroll(-3000, 0)
        try #require(await waitUntil { scene.canvas.showItems != nil })
        #expect(scene.canvas.showItems?.label.text == "Mostrar o item do canvas")
        scene.click(try #require(scene.canvas.showItems))
        #expect(scene.canvas.camera.scale == 1)
        #expect(isClose(union(scene).midX, 600, 1) && isClose(union(scene).midY, 418, 1))
        // Without terminals there is nothing to bring back.
        scene.scroll(-3000, 0)
        try #require(await waitUntil { scene.canvas.showItems != nil })
        scene.service.shells[0].exit()
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(scene.canvas.showItems == nil)
    }

    @Test func `very far apart, the scale stops at 10%`() async throws {
        let scene = try await scene([terminal(0, 100), terminal(20_000, 100)])
        scene.openMap()
        scene.click(scene.canvas.zoomControls.fitAll)
        #expect(scene.canvas.camera.scale == 0.1)
    }

    @Test func `the empty canvas moves, and has nothing to show`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.pinch(to: 0.5, at: CGPoint(x: 600, y: 400))
        scene.scroll(3000, 3000)
        let camera = scene.canvas.camera
        #expect(camera.scale == 0.5 && camera.origin.x < -5000)
        scene.openMap()
        scene.click(scene.canvas.zoomControls.fitAll)
        #expect(scene.canvas.camera == camera)
        try await Task.sleep(for: .milliseconds(500))
        #expect(scene.canvas.showItems == nil)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ScaledDrawingTests {
    @Test(arguments: [
        (CGPoint(x: 496, y: 434), CGRect(x: 714, y: 714, width: 467, height: 319)),
        (CGPoint(x: 400, y: 360), CGRect(x: 714, y: 714, width: 238, height: 143)),
        (CGPoint(x: 340, y: 340), CGRect(x: 714, y: 714, width: 140, height: 130)),
    ])
    func `at 42% the terminal is born under the drawing`(end: CGPoint, area: CGRect) async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.canvas.show(Camera())
        scene.pinch(to: 0.42, at: .zero)
        let camera = scene.canvas.camera
        #expect(camera.origin == .zero)
        scene.pickTool()
        // Three points on the screen are a click, although they are seven in the document.
        scene.mouse(.leftMouseDown, 300, 300)
        scene.mouse(.leftMouseDragged, 303, 300)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 303, 300)
        #expect(scene.canvas.isToolActive)

        scene.mouse(.leftMouseDown, 300, 300)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        let preview = try #require(scene.canvas.preview), shown = scene.canvas.convert(preview.bounds, from: preview)
        #expect(isClose(shown.minX, 300, 1) && isClose(shown.minY, 300, 1))
        #expect(isClose(shown.maxX, end.x, 1) && isClose(shown.maxY, end.y, 1))
        scene.mouse(.leftMouseUp, end.x, end.y)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.frame) == [area] })
        #expect(scene.canvas.camera == camera)
        guard case .current(let saved) = scene.layoutFile.read() else {
            Issue.record("no layout")
            return
        }
        #expect(saved.nodes.map(\.frame) == [area])
    }

    /// Two opposite corners on the screen, in the four directions.
    private nonisolated static let strokes = [
        (CGPoint(x: 300, y: 250), CGPoint(x: 620, y: 480)), (CGPoint(x: 620, y: 480), CGPoint(x: 300, y: 250)),
        (CGPoint(x: 620, y: 250), CGPoint(x: 300, y: 480)), (CGPoint(x: 300, y: 480), CGPoint(x: 620, y: 250)),
    ]

    @Test(arguments: [0.42, 1, 1.56] as [CGFloat], strokes)
    func `with the canvas moved, the frame is exactly where the preview was`(
        scale: CGFloat, stroke: (start: CGPoint, end: CGPoint)
    ) async throws {
        let scene = Scene(), (start, end) = stroke
        await scene.controller.start()
        scene.scroll(-143, 87)
        scene.pinch(to: scale, at: CGPoint(x: 600, y: 400))
        try #require(isClose(scene.canvas.camera.scale, scale) && scene.canvas.camera.origin != .zero)
        scene.pickTool()
        scene.mouse(.leftMouseDown, start.x, start.y)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        let preview = try #require(scene.canvas.preview), shown = scene.canvas.convert(preview.bounds, from: preview)
        // Whole points of the document, and whole pixels of the screen.
        let slack = scale / 2 + 0.5
        #expect(isClose(shown.minX, 300, slack) && isClose(shown.minY, 250, slack))
        #expect(isClose(shown.maxX, 620, slack) && isClose(shown.maxY, 480, slack))
        let area = preview.frame
        scene.mouse(.leftMouseUp, end.x, end.y)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0]
        #expect(frameView.frame == area && scene.shownFrame(frameView) == shown)
        #expect(frameView.state.grid == TerminalFrameView.grid(for: area.size))
    }

    @Test(arguments: [0.42, 1, 1.56] as [CGFloat])
    func `the smallest size is of the document, and a click is of the screen`(scale: CGFloat) async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.scroll(-143, 87)
        scene.pinch(to: scale, at: CGPoint(x: 600, y: 400))
        scene.pickTool()
        scene.mouse(.leftMouseDown, 500, 400)
        scene.mouse(.leftMouseDragged, 504, 400)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseDragged, 505, 400)
        #expect(scene.canvas.preview != nil)
        scene.mouse(.leftMouseDragged, 520, 420)
        let preview = try #require(scene.canvas.preview).frame
        #expect(isClose(preview.width, 20 / scale, 1) && isClose(preview.height, 20 / scale, 1))
        scene.mouse(.leftMouseUp, 520, 420)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let frameView = scene.canvas.frameViews[0]
        #expect(frameView.frame == CGRect(origin: preview.origin, size: CGSize(width: 140, height: 130)))
        #expect(frameView.state.grid == Grid(columns: 12, rows: 2))
    }

    @Test func `in the smallest window at 300%, the smallest one fits by moving back`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.window.setContentSize(Metrics.minWindow)
        scene.pinch(to: 3, at: .zero)
        scene.pickTool()
        #expect(scene.canvas.isToolActive)
        scene.mouse(.leftMouseDown, 300, 300)
        scene.mouse(.leftMouseDragged, 303, 300)
        #expect(scene.canvas.preview == nil)
        scene.mouse(.leftMouseUp, 303, 300)
        scene.mouse(.leftMouseDown, 300, 300)
        scene.mouse(.leftMouseDragged, 330, 330)
        scene.mouse(.leftMouseUp, 330, 330)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.frame) == [CGRect(x: 69, y: 26, width: 140, height: 130)] })
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SavedCameraTests {
    private static let frames = [terminal(100, 100), terminal(2200, 200)]
    private static let saved = SavedCamera(camera: Camera(scale: 0.42), viewport: Metrics.window)

    private func inode(_ scene: Scene) throws -> UInt64 {
        try #require(try FileManager.default.attributesOfItem(atPath: scene.json.path)[.systemFileNumber] as? UInt64)
    }

    private func savedDocument(_ scene: Scene) throws -> CanvasDocument {
        guard case .current(let document) = scene.layoutFile.read() else { throw CocoaError(.fileReadCorruptFile) }
        return document
    }

    /// Two live terminals, and the layout that has them in these places.
    private func layout(
        _ frames: [CGRect] = frames, camera: SavedCamera? = saved, service: TestService = TestService()
    ) async throws -> (Scene, CanvasDocument) {
        let scene = Scene(service: service)
        await scene.controller.start()
        for _ in frames { try await scene.open() }
        let ids = scene.canvas.frameViews.map(\.id.value)
        return (scene, CanvasDocument(
            id: Scene.project, nodes: zip(ids, frames).map { CanvasNode(terminal: $0, frame: $1) }, camera: camera
        ))
    }

    @Test func `many movements are written once, after they stop, and reopening brings the camera back`() async throws {
        let (first, document) = try await layout()
        let scene = try await first.reopen(with: document)
        #expect(scene.canvas.camera == Self.saved.camera)
        #expect(scene.canvas.zoomControls.percentage.text == "42%")
        let before = try inode(scene)
        for i in 0..<20 { scene.scroll(i.isMultiple(of: 2) ? 10 : -10, 0) }
        #expect(try inode(scene) == before)
        try #require(await waitUntil { (try? inode(scene)) != before })
        let written = try inode(scene)
        #expect(try savedDocument(scene).nodes == document.nodes)
        let camera = try #require(try savedDocument(scene).camera)
        #expect(isClose(camera.camera.origin.x, 0) && camera.camera.scale == 0.42 && camera.viewport == Metrics.window)
        try await Task.sleep(for: .milliseconds(800))
        #expect(try inode(scene) == written)
        #expect(try FileManager.default.attributesOfItem(atPath: scene.json.path)[.posixPermissions] as? Int == 0o600)

        let reopened = await scene.reopen()
        #expect(reopened.canvas.camera == camera.camera)
        #expect(reopened.canvas.frameViews.map(\.frame) == Self.frames)
    }

    @Test func `leaving right after a movement keeps it, and leaving without one writes nothing`() async throws {
        let (first, document) = try await layout()
        let scene = try await first.reopen(with: document)
        scene.scroll(-40, 30)
        let camera = scene.canvas.camera
        let reopened = await scene.reopen()
        #expect(reopened.canvas.camera == camera)
        let before = try inode(reopened)
        reopened.controller.shutDown()
        #expect(try inode(reopened) == before)
    }

    @Test func `the window grows to the size it had, and never shrinks`() async throws {
        for (viewport, size) in [
            (CGSize(width: 1300, height: 900), CGSize(width: 1300, height: 900)), (CGSize(width: 700, height: 500), Metrics.window),
        ] {
            let (first, document) = try await layout(camera: SavedCamera(camera: Camera(scale: 0.42), viewport: viewport))
            let scene = try await first.reopen(with: document)
            #expect(scene.canvas.bounds.size == size)
            #expect(scene.canvas.camera.scale == 0.42)
        }
    }

    @Test func `the size of the window is kept on the way out`() async throws {
        let (scene, _) = try await layout([terminal(100, 100)], camera: nil)
        scene.window.setContentSize(CGSize(width: 1300, height: 900))
        let reopened = await scene.reopen()
        #expect(reopened.canvas.bounds.size == CGSize(width: 1300, height: 900))
    }

    @Test func `on a smaller screen everything is shown, and the places in the file stay`() async throws {
        let (first, document) = try await layout()
        let scene = try await first.reopen(with: document, screen: CGRect(x: 0, y: 0, width: 800, height: 600))
        #expect(scene.canvas.bounds.size == CGSize(width: 800, height: 600))
        #expect(scene.canvas.zoomControls.percentage.text == "26%")
        #expect(scene.canvas.frameViews.allSatisfy { scene.canvas.bounds.contains(scene.shownFrame($0)) })
        scene.controller.shutDown()
        #expect(try savedDocument(scene).nodes == document.nodes)
    }

    @Test(arguments: ["", "\"scale\":0", "\"scale\":5", "\"scale\":\"abc\"", "\"x\":2000000", "\"width\":0"])
    func `without a camera, or with a bad one, the canvas opens at its real size`(bad: String) async throws {
        let frames = [terminal(100, 100), terminal(700, 100)]
        let (first, document) = try await layout(frames, camera: nil)
        first.controller.shutDown()
        try first.layoutFile.write(document)
        if !bad.isEmpty {
            let text = try String(contentsOf: first.json, encoding: .utf8)
            let good = ["\"x\":0", "\"y\":0", "\"scale\":1", "\"width\":1120", "\"height\":780"]
                .filter { $0.split(separator: ":")[0] != bad.split(separator: ":")[0] }
            let camera = "{\"camera\":{" + (good + [bad]).joined(separator: ",") + "},"
            try Data((camera + text.dropFirst()).utf8).write(to: first.json)
        }
        let scene = await first.reopen()
        #expect(scene.canvas.camera == Camera())
        #expect(scene.canvas.frameViews.map(\.frame) == frames)
        #expect(scene.canvas.notice == nil)
        #expect(!FileManager.default.fileExists(atPath: scene.json.path + ".corrupted"))
        scene.scroll(10, 0)
        #expect(scene.canvas.camera.origin.x == -10)
    }

    @Test func `without a camera, a terminal far away makes everything show`() async throws {
        let (first, document) = try await layout([terminal(100, 100), terminal(5000, 5000)], camera: nil)
        let scene = try await first.reopen(with: document)
        #expect(scene.canvas.frameViews.allSatisfy { scene.canvas.bounds.contains(scene.shownFrame($0)) })
    }

    @Test func `a folder that takes no writes shows the notice, and the camera stays where it went`() async throws {
        let (first, document) = try await layout()
        let scene = try await first.reopen(with: document)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scene.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scene.folder.path) }
        scene.scroll(-40, 30)
        let camera = scene.canvas.camera
        #expect(await waitUntil { scene.canvas.notice?.text.text == "Não foi possível salvar o layout neste Mac." })
        #expect(scene.canvas.camera == camera)
        scene.scroll(-40, 30)
        #expect(scene.canvas.camera != camera)
    }

    @Test func `with a layout of a newer version the canvas moves and the file stays the same`() async throws {
        let (first, _) = try await layout()
        first.controller.shutDown()
        let newer = Data(#"{"version":99,"camera":{"zoom":2}}"#.utf8)
        try newer.write(to: first.json)
        let scene = await first.reopen()
        scene.scroll(-40, 30)
        #expect(scene.canvas.camera.origin == CGPoint(x: 40, y: -30))
        try await Task.sleep(for: .milliseconds(700))
        scene.controller.shutDown()
        #expect(try Data(contentsOf: scene.json) == newer)
    }

    @Test func `while the service is down the camera moves, and goes to the file once the terminals are back`() async throws {
        let service = RestartingService()
        let (first, document) = try await layout(service: service.current)
        first.controller.shutDown()
        try first.layoutFile.write(document)
        let scene = await first.reopen(connect: service.connect)
        let before = try Data(contentsOf: scene.json), camera = scene.canvas.camera
        service.isDown = true
        service.current.crash()
        _ = try await scene.notice("Reconectando…")
        #expect(scene.canvas.camera == camera && scene.canvas.frameViews.map(\.frame) == Self.frames)
        scene.scroll(-40, 30)
        let moved = scene.canvas.camera
        #expect(moved != camera)
        try await Task.sleep(for: .milliseconds(700))
        #expect(try Data(contentsOf: scene.json) == before)

        service.isDown = false
        try #require(await waitUntil { scene.canvas.notice == nil })
        #expect(scene.canvas.camera == moved)
        #expect(try savedDocument(scene).camera?.camera == moved)
        #expect(try savedDocument(scene).nodes == document.nodes)
    }

    @Test func `quitting right after a movement keeps it`() async throws {
        let (first, document) = try await layout()
        let scene = try await first.reopen(with: document)
        scene.scroll(-40, 30)
        #expect(await scene.controller.quit())
        #expect(try savedDocument(scene).camera?.camera == scene.canvas.camera)
    }

    /// Only the first answer of the service tells that the session is of a newer version.
    @Test func `a movement before the service answers does not reach a file that must stay`() async throws {
        let service = RestartingService()
        try FileManager.default.createDirectory(at: service.folder, withIntermediateDirectories: true)
        try Data(#"{"version":99}"#.utf8).write(to: service.folder.appending(path: "terminals.json"))
        service.isDown = true
        let scene = Scene(connect: service.connect)
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: UUID(), frame: Self.frames[0])], camera: Self.saved
        ))
        let before = try Data(contentsOf: scene.json)
        let start = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.camera == Self.saved.camera })
        scene.scroll(-40, 30)
        try await Task.sleep(for: .milliseconds(700))
        service.isDown = false
        await start.value
        _ = try await scene.notice("Os terminais anteriores são de uma versão mais nova do Nexo.")
        scene.controller.shutDown()
        #expect(try Data(contentsOf: scene.json) == before)
    }
}
