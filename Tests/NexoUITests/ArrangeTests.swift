import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let scales: [CGFloat] = [0.42, 1, 1.56]
private let place = CGRect(x: 100, y: 200, width: 540, height: 342)

/// Puts this point of the document at (200, 110) of the canvas, where the notice covers no edge of the first terminal.
private func camera(_ scale: CGFloat, showing point: CGPoint = place.origin) -> Camera {
    Camera(origin: CGPoint(x: point.x - 200 / scale, y: point.y - 110 / scale), scale: scale)
}

/// Terminals already open in these places, in this drawing order, with the keyboard in the last one.
@MainActor
func openScene(
    _ frames: [CGRect] = [place], _ camera: Camera = camera(1), notes: [CanvasNode] = [], home: String = Scene.home,
    service: TestService = TestService(), connect: (@Sendable () async throws -> Channel)? = nil
) async throws -> (Scene, [TerminalFrameView]) {
    let first = Scene(
        service: service, home: home, elementTypes: notes.isEmpty ? [] : [NoteFrameView.type, MarkdownFrameView.type]
    )
    await first.controller.start()
    for count in 1...frames.count {
        first.drawArea()
        try #require(await waitUntil { first.canvas.frameViews.count == count })
    }
    let ids = first.canvas.frameViews.map(\.id)
    first.controller.shutDown()
    try first.layoutFile.write(CanvasDocument(
        id: Scene.project, nodes: zip(ids, frames).map { CanvasNode(terminal: $0.value, frame: $1) } + notes,
        camera: SavedCamera(camera: camera, viewport: Metrics.window)
    ))
    let scene = await first.reopen(connect: connect)
    try #require(scene.canvas.camera == camera)
    for (i, shell) in service.shells.enumerated() {
        let frameView = try #require(scene.canvas.frameView(ids[i]))
        let grid = TerminalFrameView.grid(for: frames[i].size)
        shell.emit("ready")
        try #require(await waitUntil { frameView.text.contains("ready") && frameView.state.grid == grid })
    }
    return (scene, try ids.map { try #require(scene.canvas.frameView($0)) })
}

@MainActor
extension Scene {
    /// Whether the point that resizes shows here, up to the rounding of the scale.
    func showsHandle(at point: CGPoint) -> Bool {
        canvas.arrange.overlay.handle.map { hypot($0.x - point.x, $0.y - point.y) < 0.001 } ?? false
    }

    /// From the document to the canvas.
    func shown(_ x: CGFloat, _ y: CGFloat) -> CGPoint { canvas.camera.toView(CGRect(x: x, y: y, width: 0, height: 0)).origin }

    /// In the header, away from its edges and buttons.
    func header(_ frameView: TerminalFrameView) -> CGPoint {
        canvas.convert(CGPoint(x: frameView.bounds.width / 3, y: 17), from: frameView)
    }

    func corner(_ handle: ResizeHandle, of frameView: TerminalFrameView) -> CGPoint {
        let area = shownFrame(frameView), edges = handle.edges
        return CGPoint(
            x: area.midX + area.width / 2 * CGFloat(edges.x), y: area.midY + area.height / 2 * CGFloat(edges.y)
        )
    }

    /// Presses here and goes, in document points, without releasing. Returns where the pointer is.
    @discardableResult
    func drag(
        _ point: CGPoint, by x: CGFloat, _ y: CGFloat, steps: Int = 10, _ modifiers: NSEvent.ModifierFlags = []
    ) -> CGPoint {
        let scale = canvas.camera.scale
        var end = point
        mouse(.leftMouseDown, point.x, point.y)
        for step in 1...steps {
            let part = CGFloat(step) / CGFloat(steps) * scale
            end = CGPoint(x: point.x + x * part, y: point.y + y * part)
            mouse(.leftMouseDragged, end.x, end.y, modifiers)
        }
        return end
    }

    func dragAndDrop(_ point: CGPoint, by x: CGFloat, _ y: CGFloat, _ modifiers: NSEvent.ModifierFlags = []) {
        let end = drag(point, by: x, y, modifiers)
        mouse(.leftMouseUp, end.x, end.y, modifiers)
    }

    func press(_ point: CGPoint) { mouse(.leftMouseDown, point.x, point.y) }
    func release(_ point: CGPoint) { mouse(.leftMouseUp, point.x, point.y) }

    var notice: String? { canvas.notice?.text.text }
    var savedFrames: [CGRect]? {
        if case .current(let document) = layoutFile.read() { document.nodes.map(\.frame) } else { nil }
    }

    func menuItem(_ title: String) -> NSMenuItem { NexoApp.menu().item(withTitle: "Editar")!.submenu!.item(withTitle: title)! }
    func canDo(_ title: String) -> Bool { window.validateMenuItem(menuItem(title)) }

    /// As macOS does it: the menu first, and what it refuses goes to the window.
    func shortcut(_ title: String) {
        let item = menuItem(title)
        if window.validateMenuItem(item) { _ = window.tryToPerform(item.action!, with: item) }
        else if title == "Desfazer" { key("z", .command) }
        else { key("Z", [.command, .shift]) }
    }

    /// Everything sent to the service before this has arrived.
    func settle(_ shell: FakeProcess, _ frameView: TerminalFrameView) async throws {
        // What the engine says goes out in the next turn.
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        func marks() -> Int { shell.typed.count { $0 == "·" } }
        let before = marks()
        frameView.surface.onInput?(Data("·".utf8))
        try #require(await waitUntil { marks() == before + 1 })
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MoveTests {
    @Test(arguments: scales)
    func `the header moves the terminal, and the program hears nothing of it`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene([place], camera(scale))
        let a = frames[0], shell = scene.service.shells[0], grid = a.state.grid, before = try Data(contentsOf: scene.json)
        // Every way a program has of asking for the mouse, and for the focus.
        shell.emit("\u{1B}[?1003h\u{1B}[?1006h\u{1B}[?1004hmouse")
        try #require(await waitUntil { a.text.contains("mouse") })
        // The program may hear at once that it has the focus.
        try await scene.settle(shell, a)
        let heard = shell.typed
        #expect(a.isFocused)

        let header = scene.header(a)
        scene.press(header)
        scene.mouse(.leftMouseDragged, header.x + 3, header.y)
        #expect(a.frame == place && scene.canvas.arrange.previousPlaces.isEmpty)
        scene.release(CGPoint(x: header.x + 3, y: header.y))
        #expect(a.frame == place && scene.notice == nil && !scene.canDo("Desfazer"))
        #expect(try Data(contentsOf: scene.json) == before)

        let there = scene.drag(header, by: 200, 100)
        #expect(a.frame == CGRect(x: 300, y: 300, width: 540, height: 342))
        #expect(scene.canvas.arrange.previousPlaces == [place])
        #expect(try Data(contentsOf: scene.json) == before)
        scene.release(there)
        #expect(a.frame == CGRect(x: 300, y: 300, width: 540, height: 342))
        #expect(scene.canvas.arrange.previousPlaces.isEmpty)
        #expect(scene.savedFrames == [a.frame])
        // A second write would have taken the place of the copy.
        #expect(try Data(contentsOf: URL(filePath: scene.json.path + ".previous")) == before)
        #expect(scene.notice == "Terminal reposicionado pelo topo.")
        #expect(scene.canvas.notice?.button?.label.text == "Desfazer")
        #expect(scene.announcements == ["Terminal reposicionado pelo topo."])
        try scene.click(#require(scene.canvas.notice?.button))
        #expect(a.frame == place && scene.notice == "Movimento desfeito.")

        // There and back.
        let saved = try Data(contentsOf: scene.json), back = scene.header(a)
        scene.press(back)
        scene.mouse(.leftMouseDragged, back.x + 90, back.y + 40)
        scene.mouse(.leftMouseDragged, back.x, back.y)
        scene.release(back)
        #expect(a.frame == place && scene.notice == nil && !scene.canDo("Desfazer") && scene.canDo("Refazer"))
        #expect(try Data(contentsOf: scene.json) == saved)

        #expect(a.isFocused && a.state.grid == grid && shell.resizes == 0)
        try await scene.settle(shell, a)
        #expect(shell.typed == heard + "·")
        scene.doubleClick(scene.header(a))
        #expect(scene.canvas.enlarged === a)
        scene.esc()
        #expect(a.frame == place)
    }

    @Test func `it stops at the limit of the file, which can still be written and read`() async throws {
        let far = CGRect(x: 999_950, y: 200, width: 540, height: 342)
        for scale in scales {
            // As far to the right as a camera goes.
            let (scene, frames) = try await openScene([far], camera(scale, showing: far.origin))
            scene.dragAndDrop(scene.header(frames[0]), by: 200, 0)
            #expect(frames[0].frame == CGRect(x: 1_000_000, y: 200, width: 540, height: 342))
            #expect(scene.savedFrames == [frames[0].frame] && scene.notice == "Terminal reposicionado pelo topo.")
        }
    }

    @Test func `only the header moves, and what it brings to the front stays there`() async throws {
        let other = place.offsetBy(dx: 580, dy: 0)
        let (scene, frames) = try await openScene([place, other])
        let (a, b) = (frames[0], frames[1])
        #expect(b.isFocused)
        for point in [scene.center(a.folder), scene.center(a.surface)] {
            scene.dragAndDrop(point, by: 60, 30)
            #expect(a.frame == place && a.isFocused && scene.notice == nil)
        }
        scene.click(b.surface)
        scene.drag(scene.header(a), by: 50, 50)
        scene.esc()
        scene.release(.zero)
        #expect(a.frame == place && b.frame == other && a.isFocused && scene.canvas.frameViews == [b, a])
        #expect(scene.savedFrames == [other, place])
    }

    @Test func `on the desk the header moves the terminal, and beyond it, the window`() async throws {
        let (scene, frames) = try await openScene([place], Camera(origin: CGPoint(x: -100, y: 150)))
        let a = frames[0]
        #expect(scene.shownFrame(a).minY == 50)
        scene.dragAndDrop(CGPoint(x: 400, y: 90), by: 30, 5)
        #expect(a.frame == place.offsetBy(dx: 30, dy: 5) && scene.window.actions.isEmpty)
        // Neither the header nor the edges of the frame count where the desk ends.
        let area = scene.shownFrame(a)
        for x in [400, area.maxX - 2, area.maxX + 3] {
            scene.window.actions = []
            scene.dragAndDrop(CGPoint(x: x, y: 62), by: 30, 0)
            #expect(scene.window.actions == [.move], "\(x)")
        }
        #expect(a.frame == place.offsetBy(dx: 30, dy: 5))
        scene.window.actions = []
        scene.dragAndDrop(CGPoint(x: area.maxX + 3, y: 90), by: 30, 0)
        #expect(a.frame.width == 570 && scene.window.actions.isEmpty)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ResizeTests {
    @Test(arguments: scales)
    func `a corner resizes, and the program gets only the last size`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene([place], camera(scale))
        let a = frames[0], shell = scene.service.shells[0], grid = a.state.grid, text = a.text
        let end = scene.drag(scene.corner(.bottomRight, of: a), by: -112, 63)
        #expect(a.frame == CGRect(x: 100, y: 200, width: 428, height: 405))
        let tag = scene.canvas.arrange.sizeTag
        #expect(!tag.isHidden && tag.text.text == "428 × 405" && scene.canvas.bounds.contains(tag.frame))
        #expect(scene.showsHandle(at: scene.corner(.bottomRight, of: a)))
        try await scene.settle(shell, a)
        #expect(shell.resizes == 0 && a.columns == grid.columns && a.rows == grid.rows && a.text == text)

        scene.release(end)
        #expect(a.frame == CGRect(x: 100, y: 200, width: 428, height: 405) && scene.savedFrames == [a.frame])
        #expect(tag.isHidden)
        #expect(scene.notice == "Terminal redimensionado." && scene.canvas.notice?.button?.label.text == "Desfazer")
        let resized = TerminalFrameView.grid(for: a.frame.size)
        #expect(resized != grid)
        #expect(await waitUntil { a.state.grid == resized && a.columns == resized.columns && a.rows == resized.rows })
        #expect(shell.resizes == 1)
        scene.shortcut("Desfazer")
        #expect(await waitUntil { a.state.grid == grid })
        #expect(a.frame == place && shell.resizes == 2 && shell.typed == "·")
    }

    @Test(arguments: scales)
    func `each point moves its own edges, and the opposite ones stay`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene([place], camera(scale))
        let a = frames[0]
        for handle in ResizeHandle.allCases {
            let edges = handle.edges
            scene.dragAndDrop(scene.corner(handle, of: a), by: CGFloat(edges.x) * 40, CGFloat(edges.y) * 40)
            #expect(a.frame.minX == (edges.x < 0 ? 60 : 100) && a.frame.maxX == (edges.x > 0 ? 680 : 640), "\(handle)")
            #expect(a.frame.minY == (edges.y < 0 ? 160 : 200) && a.frame.maxY == (edges.y > 0 ? 582 : 542), "\(handle)")
            scene.shortcut("Desfazer")
            #expect(a.frame == place)
        }
    }

    @Test(arguments: scales)
    func `the edge takes 5 points outside, and leaves the X, the header and the text alone`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene([place], camera(scale))
        let a = frames[0], area = scene.shownFrame(a), inside = min(4, 34 * scale / 3)
        func kind(_ x: CGFloat, _ y: CGFloat) -> ArrangeGesture.Kind? { scene.canvas.arrange.target(at: CGPoint(x: x, y: y))?.kind }
        #expect(kind(area.maxX + 4, area.midY) == .resize(.right))
        #expect(kind(area.maxX + 7, area.midY) == nil)
        #expect(kind(area.minX + inside - 0.5, area.midY) == .resize(.left))
        #expect(kind(area.minX + inside + 0.5, area.midY) == nil)
        #expect(kind(area.midX, area.minY + inside - 0.5) == .resize(.top))
        #expect(kind(area.midX, area.minY + inside + 0.5) == .move)
        // A corner goes 12 points along each side.
        #expect(kind(area.maxX + 2, area.maxY - 11) == .resize(.bottomRight))
        #expect(kind(area.maxX + 2, area.maxY - 13) == .resize(.right))
        #expect(kind(area.minX + 11, area.maxY + 2) == .resize(.bottomLeft))

        scene.dragAndDrop(CGPoint(x: area.maxX + 4, y: area.midY), by: 40, 0)
        #expect(a.frame.width == 580)
        scene.shortcut("Desfazer")
        scene.dragAndDrop(CGPoint(x: area.maxX + 7, y: area.midY), by: 40, 0)
        #expect(a.frame == place)

        let shell = scene.service.shells[0]
        shell.emit("\u{1B}[H\u{1B}[2Jabcdef")
        try #require(await waitUntil { a.text.hasPrefix("abcdef") })
        // From the margin of the text.
        scene.dragAndDrop(scene.shown(100 + 13, 200 + 58), by: 28, 0)
        a.surface.screen.copy(self)
        #expect(scene.clipboard.text?.hasPrefix("abc") == true && a.frame == place)

        scene.click(a.closeButton)
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(shell.terminated && shell.resizes <= 2)
    }

    @Test(arguments: scales)
    func `it stops at the minimum, and a smaller terminal does not grow`(scale: CGFloat) async throws {
        let minimum = CanvasElement.terminal.minimumSize
        let (scene, frames) = try await openScene([place], camera(scale))
        let a = frames[0], tag = scene.canvas.arrange.sizeTag
        let end = scene.drag(scene.corner(.topLeft, of: a), by: 500, 500)
        #expect(a.frame == CGRect(x: 640 - minimum.width, y: 542 - minimum.height, width: minimum.width, height: minimum.height))
        #expect(tag.text.text == "Mínimo · \(Int(minimum.width)) × \(Int(minimum.height))")
        #expect(scene.canvas.bounds.contains(tag.frame))
        scene.release(end)
        #expect(scene.savedFrames == [a.frame])

        let small = CGRect(x: 100, y: 200, width: minimum.width - 39, height: minimum.height - 19)
        let (other, others) = try await openScene([small], camera(scale))
        let p = others[0], shell = other.service.shells[0], before = try Data(contentsOf: other.json), resizes = shell.resizes
        let inwards = other.drag(other.corner(.right, of: p), by: -50, 0)
        #expect(other.canvas.arrange.sizeTag.text.text == "Mínimo · \(Int(small.width)) × \(Int(small.height))")
        other.release(inwards)
        #expect(p.frame == small && other.notice == nil && !other.canDo("Desfazer"))
        #expect(try Data(contentsOf: other.json) == before)
        try await other.settle(shell, p)
        #expect(shell.resizes == resizes)
        other.dragAndDrop(other.corner(.right, of: p), by: 20, 0)
        #expect(p.frame == CGRect(x: 100, y: 200, width: small.width + 20, height: small.height))
    }

    @Test(arguments: [ResizeRelay.Answer.hold, .refuse])
    func `when the service takes its time or refuses, the frame stays with the old text`(answer: ResizeRelay.Answer) async throws {
        let relay = ResizeRelay(), service = TestService()
        let (scene, frames) = try await openScene(service: service) { try await relay.connect(to: service) }
        let a = frames[0], grid = a.state.grid, before = await relay.requests
        await relay.set(answer)
        scene.dragAndDrop(scene.corner(.bottomRight, of: a), by: -112, 63)
        try #require(await waitUntil { await relay.requests == before + 1 })
        service.shells[0].emit("after")
        try #require(await waitUntil { a.text.contains("after") })
        #expect(a.frame.size == CGSize(width: 428, height: 405) && a.state.grid == grid && a.columns == grid.columns)
        await relay.set(.pass)
        if answer == .hold { #expect(await waitUntil { a.state.grid == TerminalFrameView.grid(for: a.frame.size) }) }
        #expect(await relay.requests == before + 1)
    }

    @Test func `the size can always be read, even with the corner out of the window`() async throws {
        let (scene, frames) = try await openScene([CGRect(x: 100, y: 100, width: 1500, height: 900)], Camera())
        scene.drag(scene.corner(.left, of: frames[0]).applying(.init(translationX: 5, y: 0)), by: 0, 0, steps: 1)
        scene.release(.zero)
        for (handle, x, y) in [(ResizeHandle.top, 0, 90), (.top, 0, -300)] as [(ResizeHandle, CGFloat, CGFloat)] {
            let top = CGPoint(x: 300, y: scene.shownFrame(frames[0]).minY)
            let end = scene.drag(top, by: x, y)
            let tag = scene.canvas.arrange.sizeTag
            #expect(!tag.isHidden && scene.canvas.bounds.contains(tag.frame), "\(handle)")
            #expect(tag.text.frame.width >= tag.text.naturalWidth)
            scene.release(end)
        }
    }

    @Test(arguments: scales, [false, true])
    func `emoji and ideograms go through the eight points without losing text`(scale: CGFloat, isEditing: Bool) async throws {
        // 62 columns. The second row of the paragraph starts and ends with a wide character, and one column less cuts it.
        let rows = [
            "👩‍💻 deploy ✅ 🚀 e\u{301} 字字字字字字字字字字字字字字字字", "0123456789 漢漢漢漢漢漢aaaaaaaaa漢漢漢漢漢漢漢漢",
            String(repeating: "x", count: 62), "漢bb" + String(repeating: "漢", count: 29),
        ]
        let (scene, frames) = try await openScene([place], camera(scale))
        let a = frames[0], shell = scene.service.shells[0]
        try #require(a.columns == 62)
        func text(_ frameView: TerminalFrameView) -> [String] {
            frameView.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        /// Takes the frame to this size by this point, as far as it can.
        func resize(_ handle: ResizeHandle, to width: CGFloat, _ height: CGFloat) async throws {
            let edges = handle.edges
            let size = CGSize(width: edges.x == 0 ? 540 : width, height: edges.y == 0 ? 342 : height)
            scene.dragAndDrop(
                scene.corner(handle, of: a), by: (size.width - a.frame.width) * CGFloat(edges.x),
                (size.height - a.frame.height) * CGFloat(edges.y)
            )
            #expect(a.frame.size == size, "\(handle)")
            let grid = TerminalFrameView.grid(for: size)
            try #require(await waitUntil { a.state.grid == grid && a.columns == grid.columns && a.rows == grid.rows })
        }
        for handle in ResizeHandle.allCases {
            shell.emit((isEditing ? "\u{1B}[?2004h" : "") + "\u{1B}[H\u{1B}[2J\u{1B}[3J" + rows[..<3].joined(separator: "\r\n") + rows[3])
            try #require(await waitUntil { text(a) == rows })
            try await resize(handle, to: 528, 320)
            shell.emit("\r\n漢a")
            try #require(await waitUntil { text(a).last == "漢a" })
            // Each step is more than a click at every scale.
            for (width, height) in [(540, 342), (140, 130), (152, 160), (222, 190), (234, 230), (540, 342)] as [(CGFloat, CGFloat)] {
                try await resize(handle, to: width, height)
            }
            shell.emit("Z")
            // One column less cuts the line that someone edits, because the editor writes it again. All else stays.
            let isCut = isEditing && handle.edges.x != 0
            let expected = isCut ? [rows[0], rows[1], String(rows[2].dropLast()), String(rows[3].dropLast()), "漢aZ"] : rows + ["漢aZ"]
            #expect(await waitUntil { text(a) == expected }, "\(handle)")
            #expect(a.frame == place)
        }
        // The service has the same text.
        let shown = text(a), reopened = await scene.reopen()
        #expect(await waitUntil { reopened.canvas.frameViews.first.map(text) == shown })
    }

    @Test(.enabled(if: hasPTY)) func `a real shell keeps its process, and undo gives it its size back`() async throws {
        let (scene, frames) = try await openScene(service: TestService(realShell: ()))
        let a = frames[0], pid = a.state.pid
        // Apart from the macros, which would write what the shell printed in the log.
        func answers(_ size: String, _ mark: String) async -> Bool {
            scene.type("echo \"\(mark)<$(stty size) $$>\"")
            return await waitUntil { a.text.contains("\(mark)<\(size) \(pid)>") }
        }
        let before = await answers("13 62", "a")
        #expect(before)
        scene.dragAndDrop(scene.corner(.right, of: a), by: 80, 0)
        try #require(await waitUntil { a.columns == 72 })
        let resized = await answers("13 72", "b")
        #expect(resized)
        scene.shortcut("Desfazer")
        try #require(await waitUntil { a.columns == 62 })
        let undone = await answers("13 62", "c")
        #expect(undone)
        #expect(a.frame == place)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct GuideTests {
    @Test(arguments: scales)
    func `a near edge attracts, with one line, unless ⌘ is down`(scale: CGFloat) async throws {
        let start = CGRect(x: 300, y: 260, width: 400, height: 250), other = CGRect(x: 800, y: 200, width: 540, height: 342)
        // C is out of view, near where the top of A goes.
        let away = CGRect(x: 5000, y: 209, width: 540, height: 342)
        // Both are in view at every scale.
        let origin = CGPoint(x: 300 - 100 / scale, y: 200 - 150 / scale)
        let (scene, frames) = try await openScene([other, away, start], Camera(origin: origin, scale: scale))
        let a = frames[2], overlay = scene.canvas.arrange.overlay
        /// Leaves the top of A this far below the one of B, in points of the screen.
        func drop(_ distance: CGFloat, _ modifiers: NSEvent.ModifierFlags = []) -> [ArrangeOverlayView.Line] {
            let end = scene.drag(scene.header(a), by: 0, 200 + distance / scale - a.frame.minY, modifiers)
            let guides = overlay.guides
            scene.mouse(.leftMouseUp, end.x, end.y, modifiers)
            #expect(overlay.guides.isEmpty)
            return guides
        }
        let guides = drop(5)
        #expect(a.frame == CGRect(x: 300, y: 200, width: 400, height: 250))
        #expect(guides.count == 1)
        let line = try #require(guides.first), left = scene.shown(300, 200), right = scene.shown(1340, 200)
        #expect(abs(line.start.y - left.y) <= 1 && line.start.y == line.end.y)
        #expect(abs(line.start.x - (left.x - 24)) <= 1 && abs(line.end.x - (right.x + 24)) <= 1)
        for (distance, modifiers) in [(8, []), (5, .command)] as [(CGFloat, NSEvent.ModifierFlags)] {
            scene.shortcut("Desfazer")
            #expect(a.frame == start)
            #expect(drop(distance, modifiers).isEmpty)
            #expect(a.frame.minY == (200 + distance / scale).rounded())
        }
    }

    @Test func `⌘ counts from the next movement on`() async throws {
        let (scene, frames) = try await openScene([
            CGRect(x: 700, y: 200, width: 540, height: 342), CGRect(x: 100, y: 260, width: 400, height: 250),
        ])
        let a = frames[1]
        let end = scene.drag(scene.header(a), by: 0, -57)
        #expect(a.frame.minY == 200)
        scene.mouse(.leftMouseDragged, end.x, end.y, .command)
        #expect(a.frame.minY == 203 && scene.canvas.arrange.overlay.guides.isEmpty)
        scene.mouse(.leftMouseDragged, end.x, end.y)
        #expect(a.frame.minY == 200)
        scene.release(end)
    }

    @Test func `an attraction under the minimum does not count`() async throws {
        let minimum = CanvasElement.terminal.minimumSize.width
        let below = CGRect(x: 100 + minimum - 2, y: 700, width: 540, height: 342)
        let (scene, frames) = try await openScene([below, place], Camera(origin: CGPoint(x: 0, y: 100)))
        let e = frames[1]
        let end = scene.drag(scene.corner(.right, of: e), by: 100 + minimum + 2 - 640, 0)
        #expect(e.frame.width == minimum + 2 && scene.canvas.arrange.overlay.guides.isEmpty)
        scene.release(end)
    }

    @Test(arguments: scales)
    func `drawing has no attraction, and the terminal is born under the preview`(scale: CGFloat) async throws {
        let (scene, _) = try await openScene([place], camera(scale))
        // The other terminal starts at (200, 110) of the canvas, 3 points away from each of these two sides.
        scene.pickTool()
        scene.press(CGPoint(x: 203, y: 113))
        scene.mouse(.leftMouseDragged, 503, 413)
        let preview = try #require(scene.canvas.preview), shown = scene.canvas.convert(preview.bounds, from: preview)
        let area = preview.frame, slack = scale / 2 + 0.5
        #expect(area.minX == (100 + 3 / scale).rounded() && area.minY == (200 + 3 / scale).rounded())
        #expect(abs(shown.maxX - 503) <= slack && abs(shown.maxY - 413) <= slack && scene.canvas.arrange.overlay.guides.isEmpty)
        scene.release(CGPoint(x: 503, y: 413))
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        let born = try #require(scene.canvas.frameViews.last)
        #expect(born.frame == area && scene.shownFrame(born) == shown)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct UndoTests {
    @Test func `undo and redo go step by step, from the menu and from the notice`() async throws {
        let other = CGRect(x: 900, y: 700, width: 540, height: 342)
        let (scene, frames) = try await openScene([other, place], Camera(scale: 0.6))
        let (b, a) = (frames[0], frames[1]), shells = scene.service.shells, grid = a.state.grid, pids = frames.map(\.state.pid)
        let moved = CGRect(x: 300, y: 300, width: 540, height: 342), resized = CGRect(x: 300, y: 300, width: 600, height: 400)
        #expect(!scene.canDo("Desfazer") && !scene.canDo("Refazer"))
        scene.dragAndDrop(scene.header(a), by: 200, 100)
        scene.dragAndDrop(scene.corner(.bottomRight, of: a), by: 60, 58)
        #expect(a.frame == resized)
        try #require(await waitUntil { a.state.grid == TerminalFrameView.grid(for: resized.size) })

        scene.shortcut("Desfazer")
        #expect(a.frame == moved && scene.notice == "Tamanho desfeito." && scene.savedFrames == [other, moved])
        #expect(scene.canvas.notice?.button?.label.text == "Refazer")
        #expect(await waitUntil { a.state.grid == grid })
        scene.shortcut("Desfazer")
        #expect(a.frame == place && scene.notice == "Movimento desfeito." && !scene.canDo("Desfazer"))
        try scene.click(#require(scene.canvas.notice?.button))
        #expect(a.frame == moved && scene.notice == "Movimento refeito.")
        #expect(scene.canvas.notice?.button?.label.text == "Desfazer")
        scene.shortcut("Refazer")
        #expect(a.frame == resized && scene.notice == "Tamanho refeito.")
        scene.shortcut("Desfazer")

        scene.dragAndDrop(scene.header(b), by: -30, 0)
        #expect(!scene.canDo("Refazer"))
        let before = scene.controller.document
        scene.shortcut("Refazer")
        #expect(scene.controller.document == before && scene.canvas.frameViews == [a, b])
        scene.shortcut("Desfazer")
        #expect(b.frame == other && a.frame == moved && scene.canvas.frameViews == [a, b])
        #expect(frames.map(\.state.pid) == pids && shells.allSatisfy { $0.typed.isEmpty && !$0.terminated })
    }

    @Test func `a closed terminal does not come back, and the change before it is next`() async throws {
        let other = CGRect(x: 700, y: 200, width: 540, height: 342)
        let (scene, frames) = try await openScene([place, other], Camera())
        let (a, b) = (frames[0], frames[1])
        scene.dragAndDrop(scene.header(a), by: 0, 100)
        scene.dragAndDrop(scene.header(b), by: 0, 50)
        #expect(scene.notice != nil)
        scene.service.shells[1].exit()
        try #require(await waitUntil { scene.canvas.frameViews == [a] })
        // Its button would undo the change of another terminal.
        #expect(scene.notice == nil)
        scene.shortcut("Desfazer")
        #expect(a.frame == place && scene.canvas.frameViews == [a] && scene.service.shells.count == 2)
        #expect(!scene.canDo("Desfazer"))
    }

    @Test func `the camera follows what was undone out of view, and the history ends with the window`() async throws {
        let (scene, frames) = try await openScene([place], Camera(scale: 0.8)), a = frames[0]
        scene.dragAndDrop(scene.header(a), by: 200, 100)
        scene.scroll(-3000, 0)
        try #require(!scene.canvas.bounds.intersects(scene.shownFrame(a)))
        scene.shortcut("Desfazer")
        #expect(a.frame == place && scene.canvas.camera.scale == 0.8)
        #expect(scene.canvas.bounds.insetBy(dx: -1, dy: -1).contains(scene.shownFrame(a)))
        let camera = scene.canvas.camera
        scene.shortcut("Refazer")
        // Part of it is in view.
        #expect(scene.canvas.camera == camera)

        let saved = scene.savedFrames, reopened = await scene.reopen()
        #expect(!reopened.canDo("Desfazer") && !reopened.canDo("Refazer"))
        reopened.shortcut("Desfazer")
        reopened.shortcut("Refazer")
        #expect(reopened.canvas.frameViews.map(\.frame) == saved)
        reopened.key("a")
        #expect(await waitUntil { scene.service.shells[0].typed == "a" })
    }

    @Test func `the menu has both, with their shortcuts`() async throws {
        let (scene, _) = try await openScene()
        let undo = scene.menuItem("Desfazer"), redo = scene.menuItem("Refazer")
        #expect(undo.keyEquivalent == "z" && undo.keyEquivalentModifierMask == .command)
        #expect(redo.keyEquivalent == "z" && redo.keyEquivalentModifierMask == [.command, .shift])
        #expect(NexoApp.menu().item(withTitle: "Editar")!.submenu!.items.filter { !$0.isSeparatorItem }.map(\.title)
            == ["Desfazer", "Refazer", "Copiar", "Colar"])
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct CancelTests {
    enum End: CaseIterable { case escMoving, escResizing, otherApp, dialog, enlarged, exit }

    @Test(arguments: End.allCases, scales)
    func `what ends the gesture puts everything back, and the rest of the drag does nothing`(end: End, scale: CGFloat) async throws {
        let other = CGRect(x: 700, y: 260, width: 540, height: 342)
        let (scene, frames) = try await openScene([other, place], camera(scale))
        let (b, a) = (frames[0], frames[1]), shell = scene.service.shells[1], saved = scene.savedFrames
        let isResizing = end == .escResizing || end == .dialog
        let point = scene.drag(isResizing ? scene.corner(.bottomRight, of: a) : scene.header(a), by: 90, 60)
        #expect(a.frame != place)
        switch end {
        case .escMoving, .escResizing: scene.esc()
        case .otherApp: scene.leaveFront()
        case .dialog:
            shell.inForeground = .program(name: "npm", agent: nil)
            scene.window.closeTerminal(nil)
            try #require(await waitUntil { scene.canvas.dialog != nil })
        case .enlarged: _ = a.enlargeButton.accessibilityPerformPress()
        case .exit:
            shell.exit()
            try #require(await waitUntil { scene.canvas.frameViews == [b] })
        }
        #expect(scene.canvas.arrange.previousPlaces.isEmpty && scene.canvas.arrange.sizeTag.isHidden)
        #expect(scene.canvas.arrange.overlay.guides.isEmpty)
        let isEnlarged = end == .enlarged
        #expect(scene.canvas.enlarged === (isEnlarged ? a : nil))
        scene.mouse(.leftMouseDragged, point.x + 50, point.y + 50)
        // Still the same gesture: a second Esc is not for the program either.
        if end == .escMoving || end == .escResizing {
            scene.esc()
            scene.key("x")
        }
        scene.release(CGPoint(x: point.x + 50, y: point.y + 50))
        #expect(scene.notice == (end == .escResizing ? "Tamanho anterior restaurado." : nil))
        #expect(scene.canvas.notice?.button == nil)
        if end == .dialog || isEnlarged { scene.esc() }
        if end != .exit { #expect(a.frame == place) }
        #expect(b.frame == other)
        #expect(!scene.canDo("Desfazer"))
        #expect(scene.savedFrames == (end == .exit ? [other] : saved))
        if end != .exit {
            #expect(shell.typed.isEmpty)
            try await scene.settle(shell, a)
            // Going there and back asks for two of its own.
            #expect(isEnlarged || shell.resizes == 0)
            #expect(a.isFocused)
            scene.esc()
            #expect(await waitUntil { shell.typed == "·\u{1B}" })
        }
    }

    @Test func `another terminal that ends or opens does not interrupt, nor take the keyboard`() async throws {
        let other = CGRect(x: 700, y: 260, width: 400, height: 250)
        let (scene, frames) = try await openScene([other, place], Camera())
        let a = frames[1]
        scene.service.holdsOpening = true
        scene.drawArea(CGRect(x: 700, y: 80, width: 340, height: 200))
        await Task.yield()
        let point = scene.drag(scene.header(a), by: 50, 90)
        scene.service.shells[0].exit()
        scene.service.gate.signal()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 && scene.canvas.frameView(frames[0].id) == nil })
        #expect(a.isFocused && a.frame == place.offsetBy(dx: 50, dy: 90))
        // The file has the new one, and A where it was.
        #expect(scene.savedFrames?.contains(place) == true)
        scene.mouse(.leftMouseDragged, point.x + 10, point.y + 7)
        scene.release(CGPoint(x: point.x + 10, y: point.y + 7))
        #expect(a.frame == place.offsetBy(dx: 60, dy: 97) && a.isFocused)
        #expect(scene.savedFrames?.contains(a.frame) == true)
    }

    @Test func `no command works during the gesture, and no key reaches the program`() async throws {
        let (scene, frames) = try await openScene()
        let a = frames[0], shell = scene.service.shells[0]
        scene.dragAndDrop(scene.header(a), by: 20, 20)
        let camera = scene.canvas.camera, header = scene.header(a)
        scene.press(header)
        for hasMoved in [false, true] {
            if hasMoved { scene.mouse(.leftMouseDragged, header.x + 50, header.y + 50) }
            let during = a.frame
            #expect(!scene.canDo("Desfazer") && !scene.canDo("Refazer"))
            scene.shortcut("Desfazer")
            scene.shortcut("Refazer")
            scene.scroll(30, 30)
            scene.scroll(0, 30, at: scene.center(a.surface))
            scene.pinch(to: 2, at: CGPoint(x: 600, y: 400))
            _ = scene.canvas.zoomControls.zoomIn.accessibilityPerformPress()
            _ = scene.canvas.createButton.accessibilityPerformPress()
            scene.key("+", .command)
            scene.key(String(UnicodeScalar(NSRightArrowFunctionKey)!), [.command, .option, .function, .numericPad], code: 124)
            scene.key("x")
            scene.key("\r", code: 36)
            #expect(scene.canvas.camera == camera && a.frame == during && !scene.canvas.isToolActive && scene.canvas.createMenu == nil)
        }
        scene.mouse(.leftMouseDragged, header.x + 100, header.y)
        scene.release(CGPoint(x: header.x + 100, y: header.y))
        #expect(a.frame == place.offsetBy(dx: 120, dy: 20))
        // What was held down since then goes on out of the program.
        scene.key("\r", code: 36, isRepeat: true)
        scene.key("a")
        #expect(await waitUntil { shell.typed == "a" })
        #expect(scene.canDo("Desfazer"))
    }

    @Test func `with the question open or a terminal enlarged, there is no undo`() async throws {
        let (scene, frames) = try await openScene()
        let a = frames[0], shell = scene.service.shells[0]
        scene.dragAndDrop(scene.header(a), by: 20, 20)
        let moved = a.frame
        #expect(scene.notice != nil)
        shell.inForeground = .program(name: "npm", agent: nil)
        scene.window.closeTerminal(nil)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.notice == nil && !scene.canDo("Desfazer"))
        scene.shortcut("Desfazer")
        scene.dragAndDrop(scene.header(a), by: 50, 50)
        #expect(a.frame == moved)
        scene.esc()

        scene.shortcut("Desfazer")
        scene.shortcut("Refazer")
        #expect(scene.notice == "Movimento refeito.")
        scene.click(a.enlargeButton)
        #expect(scene.canvas.enlarged === a && scene.notice == nil && !scene.canDo("Desfazer"))
        let enlarged = a.frame
        scene.shortcut("Desfazer")
        scene.dragAndDrop(scene.header(a), by: 50, 50)
        scene.dragAndDrop(scene.corner(.right, of: a), by: 50, 0)
        #expect(a.frame == enlarged)
        scene.esc()
        #expect(a.frame == moved && scene.savedFrames == [moved] && shell.typed.isEmpty)
    }

    enum HeldKey: CaseIterable { case space, esc, letter }

    /// The key did its job on the canvas, and then a terminal got the keyboard.
    @Test(arguments: HeldKey.allCases)
    func `a key held since before the terminal had the keyboard does not reach it`(key: HeldKey) async throws {
        let (scene, frames) = try await openScene()
        let a = frames[0], shell = scene.service.shells[0]
        let (text, code): (String, UInt16) = switch key {
        case .space: (" ", 49)
        case .esc: ("\u{1B}", 53)
        case .letter: ("x", 7)
        }
        if key == .letter {
            scene.click(at: Scene.empty)
            #expect(!a.isFocused)
            scene.key(text, code: code)
            scene.click(at: scene.header(a))
        } else {
            shell.inForeground = .program(name: "npm", agent: nil)
            scene.window.closeTerminal(nil)
            try #require(await waitUntil { scene.canvas.dialog != nil })
            scene.key(text, code: code)
        }
        #expect(scene.canvas.dialog == nil && a.isFocused)
        for _ in 0..<10 { scene.key(text, code: code, isRepeat: true) }
        scene.key(text, code: code)
        scene.key(text, code: code, isRepeat: true)
        #expect(await waitUntil { shell.typed == text + text })
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct LayoutMessageTests {
    @Test func `it leaves after 5 seconds, or with the next gesture`() async throws {
        let (scene, frames) = try await openScene(), a = frames[0]
        let start = ContinuousClock.now
        scene.dragAndDrop(scene.header(a), by: 20, 20)
        #expect(scene.notice != nil)
        #expect(await waitUntil { scene.notice == nil })
        #expect(ContinuousClock.now - start >= .seconds(4.9))

        for isDrawing in [false, true] {
            scene.dragAndDrop(scene.header(a), by: 20, 20)
            #expect(scene.notice != nil)
            if isDrawing { scene.pickTool() }
            let point = isDrawing ? Scene.empty : scene.header(a)
            scene.press(point)
            #expect(scene.notice == nil)
            scene.release(point)
        }
    }

    @Test func `a new one stays its own 5 seconds, and its button works with the tool on`() async throws {
        let (scene, frames) = try await openScene(), a = frames[0]
        scene.controller.environment.noticeDuration = .milliseconds(400)
        scene.dragAndDrop(scene.header(a), by: 20, 20)
        scene.controller.environment.noticeDuration = .seconds(60)
        scene.shortcut("Desfazer")
        try await Task.sleep(for: .milliseconds(800))
        #expect(scene.notice == "Movimento desfeito.")
        // Its text is not the empty canvas, which would take the keyboard.
        let notice = try #require(scene.canvas.notice)
        scene.click(at: CGPoint(x: notice.frame.minX + 30, y: notice.frame.midY))
        #expect(a.isFocused && scene.canvas.notice === notice)
        scene.pickTool()
        try scene.click(#require(scene.canvas.notice?.button))
        #expect(a.frame == place.offsetBy(dx: 20, dy: 20) && scene.canvas.isToolActive && a.isFocused)
        #expect(scene.canvas.preview == nil)
    }

    @Test func `it never covers a failure to save, nor comes back after it`() async throws {
        let other = CGRect(x: 700, y: 400, width: 540, height: 342)
        let (scene, frames) = try await openScene([other, place], Camera(scale: 0.8)), a = frames[1]
        defer { chmod(scene.folder.path, 0o700) }
        chmod(scene.folder.path, 0o500)
        scene.dragAndDrop(scene.header(a), by: 200, 100)
        let moved = CGRect(x: 300, y: 300, width: 540, height: 342)
        #expect(a.frame == moved && scene.canvas.notice?.notice == .layoutNotSaved)
        #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")
        #expect(scene.announcements == [CanvasNotice.layoutNotSaved.text, "Terminal reposicionado pelo topo."])
        chmod(scene.folder.path, 0o700)
        try scene.click(#require(scene.canvas.notice?.button))
        #expect(scene.notice == nil && scene.savedFrames == [other, moved])
        scene.shortcut("Desfazer")
        #expect(a.frame == place && scene.savedFrames == [other, place])
    }

    /// The terminals come back where they were, so what was done to them can still be undone.
    @Test func `when the service goes down the gesture ends, and undoing neither brings nor doubles a terminal`() async throws {
        let (scene, frames) = try await openScene(), a = frames[0]
        scene.dragAndDrop(scene.header(a), by: 20, 20)
        let before = try Data(contentsOf: scene.json)
        let point = scene.drag(scene.header(a), by: 50, 50)
        scene.service.crash()
        try #require(await waitUntil { scene.canvas.frameViews.first.map { $0 !== a } == true })
        let back = scene.canvas.frameViews, moved = place.offsetBy(dx: 20, dy: 20)
        #expect(back.map(\.id) == [a.id] && back[0].frame == moved)
        scene.release(point)
        #expect(back[0].frame == moved)
        #expect(try Data(contentsOf: scene.json) == before)
        scene.shortcut("Desfazer")
        #expect(scene.canvas.frameViews == back && back[0].frame == place && scene.savedFrames == [place])
        #expect(!scene.canDo("Desfazer") && scene.canDo("Refazer"))
    }

    @Test(arguments: Theme.allCases)
    func `it has the color of the text, and fits the smallest window`(theme: Theme) throws {
        let scene = Scene(), tokens = Tokens.of(theme)
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        scene.window.setContentSize(Metrics.minWindow)
        let kinds: [LayoutChange.Kind] = [.move, .resize, .align, .distribute]
        let messages = kinds.flatMap { [LayoutMessage.done($0), .done($0, count: 20), .undone($0), .redone($0)] }
        for message in messages + [.resizeCancelled] {
            scene.canvas.show(notice: .layout(message))
            scene.window.layoutIfNeeded()
            let notice = try #require(scene.canvas.notice)
            #expect(notice.text.color == tokens.text.ns)
            #expect(scene.canvas.bounds.contains(notice.frame) && notice.text.frame.width >= notice.text.naturalWidth)
        }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ArrangeDrawingTests {
    /// No `await` comes between a movement and its cursor: the cursor belongs to the process, and other tests change it.
    private func cursor(_ scene: Scene, _ point: CGPoint) -> NSCursor {
        scene.window.sendEvent(scene.pointer(.mouseMoved, point))
        return NSCursor.current
    }

    @Test(arguments: scales)
    func `the cursor tells what a press would do`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene([place], camera(scale)), a = frames[0]
        let cursors = ArrangeInteraction.cursors, overlay = scene.canvas.arrange.overlay
        for handle in ResizeHandle.allCases {
            let point = scene.corner(handle, of: a)
            #expect(cursor(scene, point) == cursors[handle])
            #expect(scene.showsHandle(at: point))
        }
        scene.canvas.mouseExited(with: scene.pointer(.mouseExited, CGPoint(x: -5, y: 300)))
        #expect(overlay.handle == nil)
        _ = cursor(scene, scene.corner(.left, of: a))
        // The library sets the cursor on its own, and gets the same answer.
        #expect(a.surface.screen.pointerCursor(modifiers: []) == cursors[.left])
        #expect(cursor(scene, scene.center(a.surface)) == .iBeam && overlay.handle == nil)
        #expect(cursor(scene, scene.center(a.closeButton)) == .pointingHand)
        let header = scene.header(a)
        #expect(cursor(scene, header) == .arrow)
        scene.press(header)
        #expect(NSCursor.current == .arrow)
        scene.mouse(.leftMouseDragged, header.x + 60, header.y + 2)
        #expect(NSCursor.current == .closedHand)
        #expect(a.surface.screen.pointerCursor(modifiers: []) == .closedHand)
        scene.esc()
        #expect(NSCursor.current == .arrow)
        scene.release(header)

        let corner = scene.corner(.right, of: a)
        #expect(cursor(scene, corner) == cursors[.right])
        scene.press(corner)
        scene.mouse(.leftMouseDragged, corner.x - 30, corner.y + 90)
        #expect(NSCursor.current == cursors[.right] && scene.showsHandle(at: scene.corner(.right, of: a)))
        scene.esc()
        scene.release(corner)
        scene.pickTool()
        #expect(cursor(scene, corner) == Cursors.drawing && overlay.handle == nil)
    }

    @Test(arguments: Theme.allCases, scales)
    func `the lines, the point and the size have the colors of the theme, as thick at any scale`(
        theme: Theme, scale: CGFloat
    ) async throws {
        let other = CGRect(x: 660, y: 210, width: 400, height: 250)
        let (scene, frames) = try await openScene([other, place], camera(scale))
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let a = frames[1], tokens = Tokens.of(theme), blue = tokens.blue

        let point = scene.drag(scene.header(a), by: 10, 9)
        let line = try #require(scene.canvas.arrange.overlay.guides.first { $0.start.y == $0.end.y })
        let moving = try scene.screenshot(pixelsPerPoint: 2)
        // Before the frames start there is only the line, two pixels thick.
        let x = Int(line.start.x * 2) + 10, y = Int(line.start.y * 2)
        let painted = (y - 6...y + 6).filter { abs(Int(moving.color(x, $0).r) - Int(tokens.canvas.r)) > 40 }.count
        #expect((1...3).contains(painted), "\(painted)")
        // The dashes of the previous place are at the left of the frame, which moved 10 points.
        let left = scene.shown(100, 400)
        let column = (0..<40).map { moving.color(Int(left.x * 2), Int(left.y * 2) + $0) }
        #expect(Set(column.map { $0.isClose(column[0]) }).count == 2)
        scene.esc()
        scene.release(point)

        let corner = scene.corner(.bottomRight, of: a)
        scene.press(corner)
        scene.mouse(.leftMouseDragged, corner.x - 20, corner.y - 20)
        let resizing = try scene.screenshot(pixelsPerPoint: 2), handle = try #require(scene.canvas.arrange.overlay.handle)
        #expect(resizing.color(Int(handle.x * 2), Int(handle.y * 2)).isClose(tokens.toolbarBackground))
        #expect(resizing.color(Int(handle.x * 2) + 7, Int(handle.y * 2)).isClose(blue))
        let tag = scene.canvas.arrange.sizeTag
        #expect(tag.frame.height == 25 && abs(tag.frame.minY - scene.shownFrame(a).maxY - 14) <= 1)
        #expect(abs(tag.frame.maxX - scene.shownFrame(a).maxX - 4) <= 1)
        #expect(resizing.color(Int(tag.frame.minX * 2) + 8, Int(tag.frame.midY * 2)).isClose(tokens.primaryButtonBackground))
        #expect(resizing.has(tokens.primaryButtonText, in: CGRect(
            x: tag.frame.minX * 2, y: tag.frame.minY * 2, width: tag.frame.width * 2, height: tag.frame.height * 2
        )))
        scene.esc()
        scene.release(corner)
    }
}
