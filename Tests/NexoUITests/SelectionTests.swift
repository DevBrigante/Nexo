import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let scales: [CGFloat] = [0.42, 1, 1.56]

/// Three terminals apart from each other, all in view at every scale: B to the right of A, and C under A.
private let trio = [
    CGRect(x: 100, y: 200, width: 180, height: 130), CGRect(x: 340, y: 200, width: 180, height: 130),
    CGRect(x: 100, y: 400, width: 180, height: 130),
]

/// Puts this point of the document at (200, 130) of the canvas.
private func camera(_ scale: CGFloat, showing point: CGPoint = trio[0].origin) -> Camera {
    Camera(origin: CGPoint(x: point.x - 200 / scale, y: point.y - 130 / scale), scale: scale)
}

@MainActor
private extension Scene {
    var selected: Set<TerminalID> { Set(canvas.frameViews.filter(\.isSelected).map(\.id)) }
    var bar: SelectionBar { canvas.arrange.bar }
    /// What the bar offers. `nil` while it is not there.
    var actions: [String]? {
        bar.isHidden ? nil : [bar.align, bar.distribute, bar.undo].filter { !$0.isHidden }.map(\.label.text)
    }
    /// Of the lasso.
    var count: String? { canvas.arrange.countTag.isHidden ? nil : canvas.arrange.countTag.text.text }
    var box: CGRect? { canvas.arrange.overlay.groupBox }

    func click(_ point: CGPoint, _ modifiers: NSEvent.ModifierFlags) {
        mouse(.leftMouseDown, point.x, point.y, modifiers)
        mouse(.leftMouseUp, point.x, point.y, modifiers)
    }

    func footer(_ frameView: TerminalFrameView) -> CGPoint {
        canvas.convert(CGPoint(x: frameView.bounds.width / 2, y: frameView.bounds.height - 13), from: frameView)
    }

    /// From one point of the document to another, without releasing. Returns where the pointer is.
    @discardableResult
    func lasso(_ x: CGFloat, _ y: CGFloat, to endX: CGFloat, _ endY: CGFloat, _ modifiers: NSEvent.ModifierFlags = []) -> CGPoint {
        let start = shown(x, y), end = shown(endX, endY)
        mouse(.leftMouseDown, start.x, start.y, modifiers)
        mouse(.leftMouseDragged, (start.x + end.x) / 2, (start.y + end.y) / 2, modifiers)
        mouse(.leftMouseDragged, end.x, end.y, modifiers)
        return end
    }

    /// Leaves only these selected, each one by its header, and the keyboard with the canvas. `grid` is a free point.
    func select(_ frameViews: TerminalFrameView..., grid: CGPoint = Scene.empty) {
        click(at: grid)
        for frameView in frameViews { click(header(frameView), .shift) }
        #expect(selected == Set(frameViews.map(\.id)))
        #expect(window.firstResponder === canvas)
    }

    func arrow(_ direction: Direction, _ modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) {
        key(direction.key, modifiers.union([.function, .numericPad]), isRepeat: isRepeat)
    }

    /// ⌥⌘ and an arrow, as macOS does it.
    func focusNeighbor(_ title: String) {
        let item = NexoApp.menu().item(withTitle: "Terminal")!.submenu!.item(withTitle: title)!
        if window.validateMenuItem(item) { _ = window.tryToPerform(item.action!, with: item) }
        else { key(item.keyEquivalent, [.command, .option, .function, .numericPad]) }
    }

    /// The corner or the middle of a side of the box around the group.
    func groupHandle(_ handle: ResizeHandle) throws -> CGPoint { ArrangeOverlayView.center(of: handle, in: try #require(box)) }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct SelectionTests {
    @Test(arguments: scales)
    func `the lasso takes every terminal it touches`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale))
        let (a, b, c) = (frames[0], frames[1], frames[2])
        #expect(c.isFocused)
        var end = scene.lasso(310, 350, to: 330, 390)
        #expect(scene.canvas.arrange.overlay.lasso != nil && scene.count == nil && scene.selected.isEmpty)
        scene.release(end)
        #expect(scene.selected.isEmpty && !c.isFocused && scene.window.firstResponder === scene.canvas)

        end = scene.lasso(310, 350, to: 270, 310)
        #expect(scene.count == "1 terminal" && a.isOutlined && !b.isOutlined)
        scene.release(end)
        #expect(scene.selected == [a.id] && a.isOutlined && scene.box == nil && scene.actions == nil)
        #expect(scene.count == nil && scene.canvas.arrange.overlay.lasso == nil)

        end = scene.lasso(250, 360, to: 350, 310)
        #expect(scene.count == "2 terminais" && scene.box == nil && scene.actions == nil)
        let tag = scene.canvas.arrange.countTag.frame, lasso = try #require(scene.canvas.arrange.overlay.lasso)
        #expect(tag.height == 30 && abs(tag.maxX - lasso.maxX + 17) <= 1 && abs(tag.minY - lasso.maxY - 12) <= 1)
        scene.release(end)
        #expect(scene.selected == [a.id, b.id] && a.isOutlined && b.isOutlined && !c.isOutlined)
        #expect(scene.canvas.frameViews == [c, b, a] && scene.savedFrames == [trio[2], trio[1], trio[0]])
        #expect(scene.actions == ["Alinhar acima"] && scene.bar.count.text == "2 selecionados")
        let around = CGRect(origin: scene.shown(100, 200), size: CGSize(width: 420 * scale, height: 130 * scale))
        let box = try #require(scene.box), expected = around.insetBy(dx: -9, dy: -9)
        #expect(abs(box.minX - expected.minX) <= 1 && abs(box.minY - expected.minY) <= 1)
        #expect(abs(box.width - expected.width) < 0.001 && abs(box.height - expected.height) < 0.001)

        // With ⇧ it adds. Esc, and the app in the back, give back the selection there was.
        for byEsc in [true, false] {
            end = scene.lasso(310, 385, to: 270, 410, .shift)
            #expect(scene.count == "3 terminais" && c.isOutlined)
            if byEsc { scene.esc() } else { scene.leaveFront() }
            #expect(scene.selected == [a.id, b.id] && scene.count == nil && scene.actions != nil && scene.box == box)
            scene.mouse(.leftMouseDragged, end.x - 5, end.y, .shift)
            scene.release(end)
            #expect(scene.selected == [a.id, b.id])
        }
        scene.release(scene.lasso(310, 385, to: 330, 395, .shift))
        #expect(scene.selected == [a.id, b.id])
        scene.release(scene.lasso(310, 385, to: 270, 410, .shift))
        #expect(scene.selected == [a.id, b.id, c.id] && scene.bar.count.text == "3 selecionados")
        #expect(scene.actions == ["Alinhar acima", "Distribuir"])

        #expect(frames.map(\.frame) == trio && scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test(arguments: scales)
    func `⇧ on the header or on the footer puts a terminal in the selection and takes it out`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene([trio[2], trio[1], trio[0]], camera(scale))
        let (c, b, a) = (frames[0], frames[1], frames[2]), grid = scene.shown(310, 390)
        #expect(a.isFocused)
        scene.click(scene.header(b), .shift)
        #expect(scene.selected == [a.id, b.id] && !a.isFocused && scene.window.firstResponder === scene.canvas)
        scene.click(scene.footer(b), .shift)
        #expect(scene.selected == [a.id])
        scene.click(scene.footer(c), .shift)
        #expect(scene.selected == [a.id, c.id])
        scene.click(grid, .shift)
        #expect(scene.selected == [a.id, c.id])
        // Not a click.
        let header = scene.header(b)
        scene.mouse(.leftMouseDown, header.x, header.y, .shift)
        scene.mouse(.leftMouseDragged, header.x + 9, header.y, .shift)
        scene.mouse(.leftMouseUp, header.x, header.y, .shift)
        #expect(scene.selected == [a.id, c.id])

        // A click on one of the group waits for the release, because it may be a drag.
        scene.press(scene.header(a))
        #expect(scene.selected == [a.id, c.id])
        scene.release(scene.header(a))
        #expect(scene.selected.isEmpty && a.isFocused && scene.actions == nil && scene.box == nil)

        // On the one in use, it alone. Twice, none.
        scene.click(scene.header(a), .shift)
        #expect(scene.selected == [a.id] && !a.isFocused)
        scene.click(scene.header(a), .shift)
        #expect(scene.selected.isEmpty && !a.isFocused)
        scene.select(a, b, grid: grid)
        scene.click(at: grid)
        #expect(scene.selected.isEmpty && scene.window.firstResponder === scene.canvas)
        scene.select(a, b, grid: grid)
        scene.doubleClick(scene.header(b))
        #expect(scene.canvas.enlarged === b && scene.selected.isEmpty)
        scene.esc()
        #expect(frames.map(\.frame) == [trio[2], trio[1], trio[0]] && scene.notice == nil)
        #expect(scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `⇧ over the text is still of the terminal, and the strip at the top, of the window`() async throws {
        let (scene, frames) = try await openScene([trio[0], trio[1]], Camera(origin: CGPoint(x: 0, y: 50)))
        let (a, b) = (frames[0], frames[1])
        scene.select(a, b)
        scene.click(scene.center(b.surface), .shift)
        #expect(scene.selected.isEmpty && b.isFocused)
        scene.select(a, b)
        scene.mouse(.leftMouseDown, 700, 40)
        scene.mouse(.leftMouseDragged, 760, 300)
        scene.mouse(.leftMouseUp, 760, 300)
        #expect(scene.window.actions == [.move] && scene.selected == [a.id, b.id] && scene.count == nil)
    }

    @Test func `a terminal that ends during the lasso does not count, and one that opens later takes the keyboard`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1))
        let (a, b, c) = (frames[0], frames[1], frames[2])
        let end = scene.lasso(250, 360, to: 350, 310)
        #expect(scene.count == "2 terminais")
        scene.service.shells[0].exit()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.count == "1 terminal")
        scene.release(end)
        #expect(scene.selected == [b.id] && !scene.canvas.frameViews.contains(a))
        scene.select(b, c)
        scene.service.shells[1].exit()
        try #require(await waitUntil { scene.canvas.frameViews == [c] })
        #expect(scene.selected == [c.id] && scene.actions == nil && scene.box == nil)
        scene.drawArea(CGRect(x: 700, y: 300, width: 340, height: 200))
        #expect(await waitUntil { scene.canvas.frameViews.count == 2 && scene.canvas.frameViews.last?.isFocused == true })
        #expect(scene.selected.isEmpty)

        scene.select(c)
        scene.service.crash()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 && !scene.canvas.frameViews.contains(c) })
        #expect(scene.selected == [c.id] && scene.actions == nil && scene.box == nil)
        #expect(scene.window.firstResponder === scene.canvas)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct GroupTests {
    private let pair = [CGRect(x: 100, y: 200, width: 400, height: 300), CGRect(x: 700, y: 300, width: 500, height: 300)]
    private let away = CGRect(x: 5000, y: 5000, width: 540, height: 342)

    /// A and B, both selected, with B in the middle of the window.
    private func openGroup(_ scale: CGFloat) async throws -> (Scene, [TerminalFrameView]) {
        let (scene, frames) = try await openScene([away] + pair, camera(scale, showing: pair[1].origin))
        scene.canvas.arrange.onSelect?([frames[1].elementID, frames[2].elementID])
        #expect(scene.selected == [frames[1].id, frames[2].id])
        return (scene, frames)
    }

    @Test(arguments: scales)
    func `a header moves the whole group, and one undo brings it back`(scale: CGFloat) async throws {
        let (scene, frames) = try await openGroup(scale), (a, b) = (frames[1], frames[2]), before = try Data(contentsOf: scene.json)
        let resizes = scene.service.shells.map(\.resizes)
        let end = scene.drag(scene.header(b), by: 50, 40)
        #expect(Set(scene.canvas.arrange.previousPlaces.map(\.minX)) == [100, 700])
        #expect(try Data(contentsOf: scene.json) == before)
        scene.release(end)
        #expect(a.frame == pair[0].offsetBy(dx: 50, dy: 40) && b.frame == pair[1].offsetBy(dx: 50, dy: 40))
        #expect(scene.notice == "2 terminais movidos juntos." && scene.savedFrames == [away, a.frame, b.frame])
        // One write: a second one would have taken the place of the copy.
        #expect(try Data(contentsOf: URL(filePath: scene.json.path + ".previous")) == before)
        #expect(scene.selected == [a.id, b.id] && scene.actions == ["Alinhar acima", "Desfazer"])
        try await scene.settle(scene.service.shells[1], a)
        #expect(scene.service.shells.map(\.resizes) == resizes && scene.service.shells.map(\.typed) == ["", "·", ""])
        scene.shortcut("Desfazer")
        #expect(frames.map(\.frame) == [away] + pair && scene.notice == "Movimento desfeito.")
        #expect(scene.selected == [a.id, b.id] && scene.actions == ["Alinhar acima"])
        scene.shortcut("Refazer")
        #expect(a.frame.minX == 150 && b.frame.minX == 750 && scene.notice == "Movimento refeito.")
    }

    @Test(arguments: scales)
    func `a point of the box resizes all in proportion, up to the first minimum`(scale: CGFloat) async throws {
        let (scene, frames) = try await openGroup(scale), (a, b) = (frames[1], frames[2]), shells = scene.service.shells
        let tag = scene.canvas.arrange.sizeTag, resizes = shells.map(\.resizes)
        var end = scene.drag(try scene.groupHandle(.right), by: -110, 0)
        #expect(tag.text.text == "990 × 400" && scene.canvas.arrange.overlay.handle == nil)
        #expect(a.frame == CGRect(x: 100, y: 200, width: 360, height: 300) && b.frame == CGRect(x: 640, y: 300, width: 450, height: 300))
        try await scene.settle(shells[1], a)
        #expect(shells.map(\.resizes) == resizes)
        scene.release(end)
        #expect(scene.notice == "2 terminais redimensionados.")
        for frameView in [a, b] {
            #expect(await waitUntil { frameView.state.grid == TerminalFrameView.grid(for: frameView.frame.size) })
        }
        #expect(shells.map(\.resizes) == [resizes[0], resizes[1] + 1, resizes[2] + 1])
        scene.shortcut("Desfazer")
        #expect(frames.map(\.frame) == [away] + pair && scene.notice == "Tamanho desfeito.")

        end = scene.drag(try scene.groupHandle(.right), by: -800, 0)
        #expect(tag.text.text == "Mínimo · 385 × 400" && scene.canvas.bounds.contains(tag.frame))
        scene.release(end)
        #expect(a.frame == CGRect(x: 100, y: 200, width: 140, height: 300) && b.frame == CGRect(x: 310, y: 300, width: 175, height: 300))
        scene.shortcut("Desfazer")
        #expect(frames.map(\.frame) == [away] + pair)

        // The edge of one of them is only of that one.
        let area = scene.shownFrame(b)
        scene.dragAndDrop(CGPoint(x: area.maxX, y: area.midY), by: 40, 0)
        #expect(a.frame == pair[0] && b.frame == CGRect(x: 700, y: 300, width: 540, height: 300))
        #expect(scene.selected.isEmpty && b.isFocused && scene.notice == "Terminal redimensionado.")
    }

    @Test func `each of the eight points takes 16 of the screen, and comes before the terminals`() async throws {
        let (scene, frames) = try await openScene(pair, Camera(origin: CGPoint(x: -50, y: 0), scale: 0.8)), cursors = ArrangeInteraction.cursors
        scene.select(frames[0], frames[1])
        func target(_ point: CGPoint) -> ArrangeInteraction.Target? { scene.canvas.arrange.target(at: point) }
        for handle in ResizeHandle.allCases {
            let point = try scene.groupHandle(handle)
            for (dx, dy) in [(0, 0), (7, 7), (-7, 7), (7, -7), (-7, -7)] as [(CGFloat, CGFloat)] {
                let found = target(CGPoint(x: point.x + dx, y: point.y + dy))
                #expect(found?.isGroup == true && found?.kind == .resize(handle), "\(handle)")
            }
            #expect(target(CGPoint(x: point.x + 9, y: point.y + 9))?.isGroup != true, "\(handle)")
            #expect(scene.canvas.arrange.cursor(at: point) == cursors[handle])
        }
        // A click there does nothing.
        scene.click(at: try scene.groupHandle(.bottom))
        #expect(scene.selected.count == 2 && frames.map(\.frame) == pair && scene.notice == nil)
    }

    enum End: CaseIterable { case esc, otherApp, exit, enlarged }

    @Test(arguments: End.allCases, [true, false])
    func `what ends the gesture puts all of them back`(end: End, isMoving: Bool) async throws {
        let (scene, frames) = try await openScene([away] + pair, Camera(scale: 0.8)), (a, b) = (frames[1], frames[2])
        scene.select(a, b)
        let saved = scene.savedFrames
        let point = scene.drag(isMoving ? scene.header(a) : try scene.groupHandle(.bottomRight), by: 70, 50)
        #expect(a.frame != pair[0] && b.frame != pair[1])
        switch end {
        case .esc: scene.esc()
        case .otherApp: scene.leaveFront()
        case .exit:
            scene.service.shells[2].exit()
            try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        case .enlarged: _ = a.enlargeButton.accessibilityPerformPress()
        }
        scene.mouse(.leftMouseDragged, point.x + 50, point.y + 50)
        scene.release(point)
        #expect(scene.notice == (end == .esc && !isMoving ? "Tamanho anterior restaurado." : nil) && !scene.canDo("Desfazer"))
        if end == .enlarged { scene.esc() }
        #expect(a.frame == pair[0] && (end == .exit || b.frame == pair[1]))
        #expect(scene.selected == (end == .exit ? [a.id] : end == .enlarged ? [] : [a.id, b.id]))
        #expect(end == .exit || Set(scene.savedFrames?.map(\.minX) ?? []) == Set(saved?.map(\.minX) ?? []))
        #expect(scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `when the service goes down in the middle, the group comes back selected and in the old places`() async throws {
        let (scene, frames) = try await openScene(pair, Camera(scale: 0.8)), (a, b) = (frames[0], frames[1])
        scene.dragAndDrop(scene.header(a), by: 40, 0)
        #expect(scene.canDo("Desfazer"))
        scene.select(a, b)
        let saved = try Data(contentsOf: scene.json), point = scene.drag(scene.header(a), by: 70, 50)
        scene.service.crash()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 && !scene.canvas.frameViews.contains(a) })
        scene.mouse(.leftMouseDragged, point.x + 50, point.y + 50)
        scene.release(point)
        #expect(scene.selected == [a.id, b.id] && scene.box != nil && scene.canvas.arrange.previousPlaces.isEmpty)
        #expect(try Data(contentsOf: scene.json) == saved)
        #expect(scene.canvas.frameViews.map(\.frame) == scene.savedFrames)
        scene.shortcut("Desfazer")
        #expect(scene.canvas.frameViews.count == 2 && Set(scene.savedFrames?.map(\.minX) ?? []) == Set(pair.map(\.minX)))
    }

    @Test func `the bar aligns, distributes and undoes`() async throws {
        let trio = [
            CGRect(x: 100, y: 300, width: 400, height: 300), CGRect(x: 600, y: 200, width: 340, height: 250),
            CGRect(x: 1200, y: 400, width: 500, height: 300),
        ]
        let (scene, frames) = try await openScene(trio, Camera(scale: 0.6)), (a, b, c) = (frames[0], frames[1], frames[2])
        let resizes = scene.service.shells.map(\.resizes)
        func origins() -> [CGPoint] { frames.map(\.frame.origin) }
        func points(_ xs: [CGFloat], _ ys: [CGFloat]) -> [CGPoint] { zip(xs, ys).map { CGPoint(x: $0, y: $1) } }
        scene.select(a, b)
        #expect(scene.actions == ["Alinhar acima"])
        let bar = scene.bar.frame
        #expect(bar.maxY == scene.canvas.desk.maxY - 18 && bar.height == 52 && abs(bar.midX - scene.canvas.desk.midX) <= 1)
        scene.click(scene.header(c), .shift)
        scene.click(scene.bar.align)
        #expect(origins() == points([100, 600, 1200], [200, 200, 200]) && scene.notice == "Terminais alinhados.")
        #expect(scene.actions == ["Alinhar acima", "Distribuir", "Desfazer"] && scene.selected.count == 3)
        #expect(Set(scene.savedFrames?.map(\.origin.y) ?? []) == [200])
        let saved = try Data(contentsOf: scene.json), told = scene.announcements.count
        scene.click(scene.bar.align)
        #expect(try Data(contentsOf: scene.json) == saved)
        #expect(scene.announcements.count == told)
        scene.click(scene.bar.distribute)
        #expect(origins() == points([100, 680, 1200], [200, 200, 200]) && scene.notice == "Terminais distribuídos.")
        scene.click(scene.bar.undo)
        #expect(origins() == points([100, 600, 1200], [200, 200, 200]) && scene.notice == "Distribuição desfeita.")
        scene.click(scene.bar.undo)
        #expect(frames.map(\.frame) == trio && scene.notice == "Alinhamento desfeito.")
        #expect(scene.actions == ["Alinhar acima", "Distribuir"])
        for text in ["Alinhamento refeito.", "Distribuição refeita."] {
            scene.shortcut("Refazer")
            #expect(scene.notice == text)
        }
        try await scene.settle(scene.service.shells[0], a)
        #expect(scene.service.shells.map(\.resizes) == resizes)
        // It is not there to be used behind a gesture.
        let header = scene.header(a), before = origins()
        scene.press(header)
        scene.mouse(.leftMouseDragged, header.x + 60, header.y + 60)
        _ = scene.bar.undo.accessibilityPerformPress()
        _ = scene.bar.align.accessibilityPerformPress()
        scene.esc()
        scene.release(header)
        #expect(origins() == before)
    }

    @Test(arguments: Theme.allCases, scales)
    func `the box, the bar and the lasso have the colors of the theme, as thick at any scale`(theme: Theme, scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale)), tokens = Tokens.of(theme)
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        scene.select(frames[0], frames[1], frames[2], grid: scene.shown(310, 390))
        // On the screen the shadow of the bar goes down. In an image it goes up, over the handle at the bottom.
        scene.bar.isHidden = true
        let image = try scene.screenshot(pixelsPerPoint: 2), box = try #require(scene.box)
        scene.bar.isHidden = false
        let withBar = try scene.screenshot(pixelsPerPoint: 2)
        for handle in ResizeHandle.allCases {
            let point = try scene.groupHandle(handle), x = Int(point.x * 2), y = Int(point.y * 2)
            #expect(image.color(x, y).isNear(Surface.solid(.raised, theme), 3), "\(handle)")
            // Nine points wide: the line goes from 2.5 to 4.5 points of the middle.
            #expect(image.color(x + 7, y).isNear(tokens.accent, 3), "\(handle)")
            #expect(!image.color(x + 11, y + 4).isClose(tokens.accent), "\(handle)")
        }
        // Dashes, along the top, after the round corner.
        let row = (0..<30).map { image.color(Int(box.minX * 2) + 80 + $0, Int(box.minY * 2)) }
        #expect(Set(row.map { $0.isClose(row[0]) }).count == 2)
        let bar = CGRect(x: scene.bar.frame.minX * 2, y: scene.bar.frame.minY * 2, width: scene.bar.frame.width * 2, height: 104)
        #expect(withBar.has(tokens.blue, in: bar) && withBar.has(tokens.buttonText, in: bar))
        #expect(Surface.of(.menu, theme).paints(withBar.color(Int(bar.minX) + 20, Int(bar.midY))))

        scene.lasso(250, 360, to: 350, 310)
        let taking = try scene.screenshot(pixelsPerPoint: 2), tag = scene.canvas.arrange.countTag.frame
        #expect(Surface.of(.primary, theme).paints(taking.color(Int(tag.minX * 2) + 14, Int(tag.midY * 2))))
        let lasso = try #require(scene.canvas.arrange.overlay.lasso)
        let inside = taking.color(Int(lasso.midX * 2) + 3, Int(lasso.maxY * 2) - 8)
        #expect(!inside.isClose(taking.color(Int(lasso.midX * 2) + 3, Int(lasso.maxY * 2) + 20)))
        scene.esc()
    }

    @Test func `the notice and the card of the map leave the bar free`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), canvas = scene.canvas
        scene.controller.notices.notify(.shellFailedToOpen)
        let usual = try #require(canvas.notice).frame
        scene.select(frames[0], frames[1])
        try #require(!scene.bar.isHidden && canvas.notice != nil)
        #expect(canvas.notice!.frame.maxY < scene.bar.frame.minY)
        // The same, whatever has to move.
        for width in [Metrics.window.width, Metrics.minWindow.width] {
            scene.window.setContentSize(CGSize(width: width, height: Metrics.window.height))
            scene.openMap()
            scene.window.layoutIfNeeded()
            let map = try #require(canvas.mapPanel).frame
            #expect(!map.intersects(scene.bar.frame) && canvas.desk.contains(scene.bar.frame), "\(width)")
            canvas.show(mapPanel: nil)
            #expect(abs(scene.bar.frame.midX - canvas.desk.midX) <= 1, "\(width)")
        }
        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        canvas.arrange.onSelect?([])
        #expect(scene.bar.isHidden && canvas.notice?.frame == usual)
    }

    @Test func `the bar and the count fit the smallest window`() throws {
        let scene = Scene()
        scene.window.setContentSize(Metrics.minWindow)
        scene.bar.show(count: 100, canUndo: true)
        scene.bar.place(in: scene.canvas.desk)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.desk.contains(scene.bar.frame))
        for button in [scene.bar.align, scene.bar.distribute, scene.bar.undo] {
            #expect(scene.bar.bounds.contains(button.frame) && button.label.frame.width >= button.label.naturalWidth)
        }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct KeyboardTests {
    /// The last one is in front, and only in part in view.
    private let places = [
        CGRect(x: 100, y: 200, width: 400, height: 300), CGRect(x: 700, y: 510, width: 400, height: 300),
        CGRect(x: 1000, y: 200, width: 400, height: 300),
    ]

    @Test func `the arrows and Tab pick a terminal, and the camera goes only as far as it takes`() async throws {
        let (scene, frames) = try await openScene(places, Camera()), (a, b, c) = (frames[0], frames[1], frames[2])
        scene.click(at: Scene.empty)
        scene.key("\t", code: 48)
        #expect(scene.selected == [c.id])
        scene.scroll(296, 0)
        try #require(scene.canvas.camera == Camera())

        scene.select(a)
        scene.arrow(.up)
        #expect(scene.selected == [a.id] && scene.canvas.camera == Camera())
        scene.arrow(.right)
        #expect(scene.selected == [c.id] && c.isOutlined && !a.isOutlined && scene.canvas.camera.origin == CGPoint(x: 296, y: 0))
        #expect(scene.canvas.frameViews == [b, a, c] && scene.announcements.last == "zsh, ~")

        // Back to A. Tab goes on while it is held.
        scene.key("\u{19}", .shift, code: 48)
        #expect(scene.selected == [a.id])
        for (i, expected) in [c, b, a].enumerated() {
            scene.key("\t", code: 48, isRepeat: i > 0)
            #expect(scene.selected == [expected.id])
        }
        scene.key("\u{19}", .shift, code: 48)
        #expect(scene.selected == [b.id] && scene.canvas.desk.contains(scene.shownFrame(b)))
        // From the one in front of the two.
        scene.canvas.arrange.onSelect?([a.elementID, b.elementID])
        #expect(scene.canvas.frameViews.last === b)
        scene.arrow(.left)
        #expect(scene.selected == [a.id])
        #expect(frames.map(\.frame) == places && scene.canvas.camera.scale == 1)
        #expect(scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `⌥⌘ and an arrow take the keyboard to the neighbor`() async throws {
        let (scene, frames) = try await openScene(places, Camera()), (a, c) = (frames[0], frames[2]), shells = scene.service.shells
        scene.click(a.surface)
        scene.focusNeighbor("Terminal à direita")
        #expect(c.isFocused && scene.selected.isEmpty && scene.canvas.camera.origin == CGPoint(x: 296, y: 0))
        // ⌘ and ⌥ are up, and the arrow is still down.
        scene.arrow(.right, isRepeat: true)
        scene.key("c")
        #expect(await waitUntil { shells[2].typed == "c" })
        scene.focusNeighbor("Terminal acima")
        #expect(c.isFocused)
        scene.focusNeighbor("Terminal abaixo")
        #expect(frames[1].isFocused)
        scene.scroll(scene.canvas.camera.origin.x, scene.canvas.camera.origin.y)
        scene.select(a)
        scene.focusNeighbor("Terminal à direita")
        #expect(c.isFocused && scene.selected.isEmpty)
        scene.focusNeighbor("Terminal à esquerda")
        #expect(!c.isFocused && shells[0].typed.isEmpty && shells[1].typed.isEmpty)

        let items = NexoApp.menu().item(withTitle: "Terminal")!.submenu!.items.filter { !$0.isSeparatorItem }
        #expect(items.map(\.title) == [
            "Fechar terminal", "Ampliar terminal", "Ir para o canvas",
            "Terminal à esquerda", "Terminal à direita", "Terminal acima", "Terminal abaixo",
            "Perguntar o que abrir",
        ])
        let neighborItems = items.dropFirst(3).prefix(4)
        #expect(neighborItems.map(\.keyEquivalent) == [Direction.left, .right, .up, .down].map(\.key))
        #expect(neighborItems.allSatisfy { $0.keyEquivalentModifierMask == [.command, .option] })
    }

    @Test func `with the question open, a terminal enlarged or a gesture going on, nothing is picked`() async throws {
        let (scene, frames) = try await openScene([places[0], places[1]], Camera()), (a, b) = (frames[0], frames[1])
        func tryAll() {
            for title in ["Terminal à esquerda", "Terminal à direita", "Terminal acima", "Terminal abaixo"] { scene.focusNeighbor(title) }
        }
        scene.click(b.enlargeButton)
        tryAll()
        #expect(scene.canvas.enlarged === b && b.isFocused)
        // ⌘ and ⌥ are up, and the key the menu refused is still down.
        scene.arrow(.down, isRepeat: true)
        scene.shortcut("Desfazer")
        scene.key("z", isRepeat: true)
        try await scene.settle(scene.service.shells[1], b)
        #expect(scene.service.shells[1].typed == "·")
        // The desk between its left edge and the terminal.
        let beside = CGPoint(x: 24, y: 400)
        scene.click(at: beside)
        #expect(scene.window.firstResponder === scene.canvas)
        tryAll()
        for key in ["\t", "\r"] { scene.key(key) }
        scene.arrow(.left)
        scene.release(scene.drag(beside, by: 200, 100))
        #expect(scene.canvas.enlarged === b && scene.selected.isEmpty && scene.count == nil)
        scene.esc()

        let point = scene.drag(scene.header(b), by: 50, 0)
        tryAll()
        #expect(b.isFocused && !a.isFocused)
        scene.esc()
        scene.release(point)

        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.select(a, b)
        scene.click(a.closeButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.selected.isEmpty)
        tryAll()
        scene.click(scene.header(b), .shift)
        #expect(scene.selected.isEmpty && scene.canvas.dialog != nil)
        #expect(scene.service.shells.map(\.typed) == ["", "·"])
    }

    @Test func `one larger than the desk shows its corner, and without terminals nothing happens`() async throws {
        let large = CGRect(x: 2000, y: 300, width: 3000, height: 2000)
        let (scene, frames) = try await openScene([large, places[0]], Camera())
        scene.focusNeighbor("Terminal à direita")
        #expect(frames[0].isFocused && scene.canvas.camera == Camera(origin: CGPoint(x: 1904, y: 228)))

        let empty = Scene()
        await empty.controller.start()
        empty.canvas.window?.makeFirstResponder(empty.canvas)
        for direction in Direction.allCases { empty.arrow(direction) }
        for key in ["\t", "\r", "\u{1B}"] { empty.key(key) }
        empty.focusNeighbor("Terminal à direita")
        empty.window.closeTerminal(nil)
        #expect(empty.canvas.camera == Camera() && empty.notice == nil && empty.announcements.isEmpty)
    }

    enum Departure: CaseIterable { case closeButton, shortcut, exit, enlarged, confirmed, underTheQuestion }

    @Test(arguments: Departure.allCases)
    func `when the terminal in use leaves, the canvas gets the keyboard, and Tab picks another`(departure: Departure) async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b, c) = (frames[0], frames[1], frames[2])
        let shells = scene.service.shells
        scene.click(a.surface)
        #expect(a.isFocused)
        switch departure {
        case .closeButton: scene.click(a.closeButton)
        case .shortcut: scene.window.closeTerminal(nil)
        case .exit: shells[0].exit()
        case .enlarged:
            scene.click(a.enlargeButton)
            #expect(scene.canvas.enlarged === a)
            shells[0].exit()
        case .confirmed, .underTheQuestion:
            let asked = departure == .confirmed ? 0 : 1
            shells[asked].inForeground = .program(name: "npm", agent: nil)
            scene.click(frames[asked].closeButton)
            try #require(await waitUntil { scene.canvas.dialog != nil })
            let dialog = try #require(scene.canvas.dialog)
            if departure == .confirmed {
                scene.click(dialog.confirmButton)
            } else {
                shells[0].exit()
                try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
                // The question is about another one, and goes on with the keyboard.
                #expect(scene.canvas.dialog === dialog && scene.window.firstResponder === dialog.cancelButton)
                scene.esc()
                #expect(scene.canvas.dialog == nil)
            }
        }
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.window.firstResponder === scene.canvas && scene.selected.isEmpty && !b.isFocused && !c.isFocused)
        scene.key("\t", code: 48)
        #expect(scene.selected == [c.id])
        scene.arrow(.up)
        #expect(scene.selected == [b.id])
        scene.key("\r", code: 36)
        #expect(scene.canvas.enlarged === b && b.isFocused)
        #expect(shells[1].typed.isEmpty && shells[2].typed.isEmpty)
    }

    @Test func `another terminal that leaves does not take the keyboard from the one in use`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, c) = (frames[0], frames[2])
        #expect(c.isFocused)
        scene.click(a.closeButton)
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(c.isFocused)
        scene.service.shells[1].exit()
        try #require(await waitUntil { scene.canvas.frameViews == [c] })
        #expect(c.isFocused && scene.selected.isEmpty)
        // When the service goes down, it gets the keyboard back with the others.
        scene.service.crash()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 && scene.canvas.frameViews != [c] })
        #expect(scene.canvas.frameViews[0].id == c.id && scene.canvas.frameViews[0].isFocused)
    }

    enum CanvasUse: CaseIterable { case oneSelected, group, anotherSelected, nothingSelected, enlarged }

    @Test(arguments: CanvasUse.allCases, [true, false])
    func `with the keyboard in the canvas, a cancelled question gives it back there with the same selection`(
        use: CanvasUse, byEsc: Bool
    ) async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b, c) = (frames[0], frames[1], frames[2])
        let shells = scene.service.shells
        shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.click(at: Scene.empty)
        switch use {
        case .oneSelected: scene.select(a)
        case .group: scene.select(a, b)
        case .anotherSelected: scene.select(b)
        case .nothingSelected: break
        case .enlarged:
            scene.click(a.enlargeButton)
            scene.click(at: CGPoint(x: 24, y: 400))
        }
        let selected = scene.selected
        #expect(scene.window.firstResponder === scene.canvas)
        if use == .oneSelected || use == .enlarged { scene.window.closeTerminal(nil) } else { scene.click(a.closeButton) }
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.selected.isEmpty && scene.box == nil && a.isOutlined != (use == .enlarged))
        if byEsc {
            scene.esc()
            // Held down, it is still the Esc of the question.
            scene.key("\u{1B}", code: 53, isRepeat: true)
        } else {
            scene.click(try #require(scene.canvas.dialog?.cancelButton))
        }
        #expect(scene.canvas.dialog == nil && scene.selected == selected && scene.window.firstResponder === scene.canvas)
        #expect(a.isOutlined == selected.contains(a.id) && (scene.box != nil) == (use == .group))
        scene.key("x")
        scene.key("\r", code: 36)
        #expect(scene.canvas.enlarged === (use == .oneSelected || use == .enlarged ? a : use == .anotherSelected ? b : nil))
        for (shell, frameView) in zip(shells, [a, b, c]) { try await scene.settle(shell, frameView) }
        #expect(shells.allSatisfy { $0.typed == "·" && !$0.terminated })
    }

    @Test(arguments: [true, false])
    func `the one that closes with the question leaves the selection, and the rest of it stays`(confirmed: Bool) async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b, c) = (frames[0], frames[1], frames[2])
        scene.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.select(a, b)
        scene.click(a.closeButton)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        if confirmed { scene.click(try #require(scene.canvas.dialog?.confirmButton)) } else { scene.service.shells[0].exit() }
        try #require(await waitUntil { scene.canvas.frameViews == [c, b] })
        #expect(scene.canvas.dialog == nil && scene.selected == [b.id] && scene.window.firstResponder === scene.canvas)
        #expect(scene.savedFrames == [trio[2], trio[1]])
    }

    @Test func `no key of the canvas reaches a program`() async throws {
        let (scene, frames) = try await openScene([trio[0], trio[1]], camera(1)), (a, b) = (frames[0], frames[1])
        let shells = scene.service.shells
        scene.select(a, b)
        scene.type("rm x")
        scene.window.closeTerminal(nil)
        #expect(scene.canvas.enlarged == nil && scene.canvas.dialog == nil && scene.selected == [a.id, b.id])

        scene.select(a)
        scene.key("\r", code: 36)
        #expect(scene.canvas.enlarged === a && a.isFocused)
        for _ in 0..<10 { scene.key("\r", code: 36, isRepeat: true) }
        try await scene.settle(shells[0], a)
        try await scene.settle(shells[1], b)
        #expect(shells.map(\.typed) == ["·", "·"])
        scene.key("\r", code: 36)
        #expect(await waitUntil { shells[0].typed == "·\r" })
        scene.click(scene.canvas.exitButton)

        scene.select(a)
        scene.esc()
        #expect(scene.selected.isEmpty && !a.isOutlined)

        shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.select(a)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.selected.isEmpty && a.isOutlined && !shells[0].terminated)
        scene.esc()
        #expect(scene.selected == [a.id] && scene.window.firstResponder === scene.canvas && !shells[0].terminated)

        scene.select(a, b)
        scene.click(b.surface)
        scene.key("ok")
        #expect(scene.selected.isEmpty && b.isFocused)
        #expect(await waitUntil { shells[1].typed == "·ok" })
        try await scene.settle(shells[0], a)
        #expect(shells[0].typed == "·\r·")
    }

    @Test func `VoiceOver hears the name in the header`() async throws {
        let (scene, frames) = try await openScene([trio[0], trio[1]], camera(1))
        scene.service.shells[0].inForeground = .program(name: "claude", agent: .claudeCode)
        scene.service.shells[0].emit("x")
        try #require(await waitUntil { frames[0].name.text == "Claude Code" })
        scene.select(frames[1])
        scene.arrow(.left)
        #expect(scene.selected == [frames[0].id] && scene.announcements.last == "Claude Code, ~")
    }

    @Test func `what VoiceOver hears has no control characters`() async throws {
        let (scene, frames) = try await openScene([trio[0], trio[1]], camera(1))
        scene.service.shells[0].folder = "/private/tmp/um\u{1B}[31m\ndois"
        scene.service.shells[0].emit("x")
        try #require(await waitUntil { frames[0].state.folder.hasSuffix("dois") })
        scene.select(frames[1])
        scene.arrow(.left)
        #expect(scene.selected == [frames[0].id] && scene.announcements.last == "zsh, ~/um[31mdois")
    }

    @Test(arguments: [
        ("\u{7F}", NSEvent.ModifierFlags(), UInt16(51)),
        (String(UnicodeScalar(NSDeleteFunctionKey)!), NSEvent.ModifierFlags.function, UInt16(117)),
    ])
    func `Delete closes selected terminals and respects running programs and focused input`(
        key: String, modifiers: NSEvent.ModifierFlags, code: UInt16
    ) async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b, c) = (frames[0], frames[1], frames[2])
        let shells = scene.service.shells

        // Inside a focused terminal, Delete goes to the shell and never closes the frame.
        #expect(c.isFocused)
        scene.key(key, modifiers, code: code)
        try await scene.settle(shells[2], c)
        #expect(scene.canvas.frameViews == [a, b, c] && scene.canvas.dialog == nil && !shells[2].terminated)

        // Selected idle terminal closes immediately, while modifiers and repeats do nothing.
        scene.select(c)
        scene.key(key, modifiers.union(.command), code: code)
        scene.key(key, modifiers, code: code, isRepeat: true)
        #expect(scene.canvas.frameViews == [a, b, c])
        scene.key(key, modifiers, code: code)
        try #require(await waitUntil { scene.canvas.frameViews == [a, b] })
        #expect(scene.canvas.dialog == nil && shells[2].terminated)

        // Multiple selection with one idle and one running terminal closes the idle one and asks about the running one.
        shells[1].inForeground = .program(name: "npm", agent: nil)
        scene.select(a, b)
        scene.key(key, modifiers, code: code)
        try #require(await waitUntil { scene.canvas.frameViews == [b] && scene.canvas.dialog != nil })
        #expect(shells[0].terminated && !shells[1].terminated)
        scene.esc()
        #expect(scene.canvas.dialog == nil && scene.selected == [b.id] && !shells[1].terminated)

        // Confirming closes the running terminal too.
        scene.key(key, modifiers, code: code)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.click(try #require(scene.canvas.dialog?.confirmButton))
        try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(shells[1].terminated)
    }
}
