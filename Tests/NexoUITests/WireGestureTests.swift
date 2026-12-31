import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

private let scales: [CGFloat] = [0.42, 1, 1.56]

/// B to the right of A, and C under A.
private let trio = [
    CGRect(x: 100, y: 200, width: 180, height: 120), CGRect(x: 340, y: 200, width: 180, height: 120),
    CGRect(x: 100, y: 400, width: 180, height: 120),
]

/// Puts the first terminal at (200, 130) of the canvas.
private func camera(_ scale: CGFloat) -> Camera {
    Camera(origin: CGPoint(x: trio[0].minX - 200 / scale, y: trio[0].minY - 130 / scale), scale: scale)
}

@MainActor
private final class Drops {
    private(set) var pairs: [[UUID]] = []
    init(_ scene: Scene) { scene.canvas.wiring.onDrop = { [unowned self] in pairs.append([$0, $1]) } }
}

@MainActor
private extension Scene {
    var wiring: WireInteraction { canvas.wiring }

    /// Says what is in each terminal, as the service would.
    func setParties(_ roles: [(TerminalFrameView, WireParty.Role)]) {
        wiring.parties = Dictionary(uniqueKeysWithValues: roles.map {
            ($0.id.value, WireParty(terminal: $0.id.value, project: Scene.project, role: $1))
        })
    }

    /// The middle of the port of this terminal, which is as tall as those of `trio`.
    func port(_ frameView: TerminalFrameView) -> CGPoint { shown(frameView.frame.maxX, frameView.frame.midY) }

    func middle(_ frameView: TerminalFrameView) -> CGPoint { shown(frameView.frame.midX, frameView.frame.midY) }

    func move(to point: CGPoint) { canvas.pointerMoved(pointer(.mouseMoved, point)) }

    /// Presses the port and goes there, without releasing.
    func pull(_ frameView: TerminalFrameView, to end: CGPoint) {
        let start = port(frameView)
        press(start)
        mouse(.leftMouseDragged, (start.x + end.x) / 2, (start.y + end.y) / 2)
        mouse(.leftMouseDragged, end.x, end.y)
    }

    /// The middle of each port that shows.
    var ports: [CGPoint] { wiring.overlay.ports }

    /// Puts this terminal, in front of the others, below what covers this point of the canvas.
    func put(_ frameView: TerminalFrameView, below point: CGPoint) {
        let middle = canvas.camera.toDocument(point)
        canvas.place([frameView.id: CGRect(x: middle.x - 100, y: middle.y - 50, width: 200, height: 100)])
    }

    var showsNothing: Bool { wiring.overlay.line == nil && wiring.overlay.target == nil }
}

private func isClose(_ a: CGPoint?, _ b: CGPoint) -> Bool { a.map { hypot($0.x - b.x, $0.y - b.y) < 0.001 } ?? false }
private func areClose(_ a: [CGPoint], _ b: [CGPoint]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { isClose($0, $1) } }

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WireGestureTests {
    /// What the app does until something carries the questions.
    @Test func `without anything to carry the questions there is no port, and the edge only resizes`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1))
        let a = frames[0], port = scene.port(a)
        scene.move(to: port)
        #expect(scene.ports.isEmpty && scene.wiring.source(at: port) == nil)
        #expect(a.accessibilityCustomActions()?.isEmpty != false)
        #expect(NexoApp.menu().item(withTitle: "Terminal")?.submenu?.item(withTitle: "Conectar a outro terminal…") == nil)
        scene.dragAndDrop(port, by: 40, 0)
        #expect(a.frame.width == 220)
    }

    @Test(arguments: scales)
    func `the port comes with the pointer, only where an agent may ask`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale)), (a, b, c) = (frames[0], frames[1], frames[2])
        scene.setParties([(a, .onlyAsks), (b, .notLinked), (c, .plainShell)])
        #expect(scene.ports.isEmpty)
        scene.move(to: scene.middle(a))
        #expect(areClose(scene.ports, [scene.port(a)]) && scene.showsNothing)
        for other in [b, c] {
            scene.move(to: scene.middle(other))
            #expect(scene.ports.isEmpty && scene.wiring.source(at: scene.port(other)) == nil)
        }
        // Outside the frame it still takes the press.
        let outside = CGPoint(x: scene.port(a).x + 8, y: scene.port(a).y)
        scene.move(to: outside)
        #expect(areClose(scene.ports, [scene.port(a)]) && scene.wiring.source(at: outside) === a)
        scene.move(to: scene.shown(310, 390))
        #expect(scene.ports.isEmpty)
    }

    @Test(arguments: scales)
    func `the terminal with the keyboard shows its port too, wherever the pointer is`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale)), (a, b, c) = (frames[0], frames[1], frames[2])
        scene.setParties([(a, .asksAndAnswers), (b, .plainShell), (c, .asksAndAnswers)])
        #expect(c.isFocused && areClose(scene.ports, [scene.port(c)]) && scene.wiring.source(at: scene.port(c)) === c)
        scene.move(to: scene.middle(a))
        #expect(areClose(scene.ports, [scene.port(a), scene.port(c)]))
        scene.move(to: scene.middle(c))
        #expect(areClose(scene.ports, [scene.port(c)]))
        scene.move(to: scene.shown(310, 390))
        a.takeKeyboard()
        #expect(a.isFocused && areClose(scene.ports, [scene.port(a)]))
        // Only the one it leaves from, while the person pulls.
        scene.pull(c, to: scene.shown(310, 360))
        #expect(areClose(scene.ports, [scene.port(c)]))
        scene.esc()
        scene.release(scene.shown(310, 360))
        // One that cannot ask has none, and neither has the canvas.
        b.takeKeyboard()
        #expect(b.isFocused && scene.ports.isEmpty)
        a.takeKeyboard()
        #expect(areClose(scene.ports, [scene.port(a)]))
        scene.window.makeFirstResponder(scene.canvas)
        #expect(!a.isFocused && scene.ports.isEmpty)
    }

    @Test(arguments: scales)
    func `pulling it shows where it goes, and only a terminal it may go to stands out`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale)), (a, b, c) = (frames[0], frames[1], frames[2])
        let drops = Drops(scene), before = try Data(contentsOf: scene.json)
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers), (c, .onlyAsks)])

        let free = scene.shown(310, 360)
        scene.pull(a, to: free)
        #expect(isClose(scene.wiring.overlay.line?.start, scene.port(a)) && isClose(scene.wiring.overlay.line?.end, free))
        #expect(scene.wiring.overlay.line?.isJoined == false && scene.wiring.overlay.target == nil && scene.canvas.isBusy)

        var point = scene.middle(c)
        scene.mouse(.leftMouseDragged, point.x, point.y)
        #expect(scene.wiring.overlay.target == nil && isClose(scene.wiring.overlay.line?.end, point))

        point = scene.middle(b)
        scene.mouse(.leftMouseDragged, point.x, point.y)
        #expect(scene.wiring.overlay.target?.area == scene.shownFrame(b))
        #expect(isClose(scene.wiring.overlay.line?.end, scene.shown(340, 260)) && scene.wiring.overlay.line?.isJoined == true)
        #expect(drops.pairs.isEmpty)
        scene.release(point)
        #expect(drops.pairs == [[a.id.value, b.id.value]] && scene.showsNothing && !scene.canvas.isBusy)
        // Nothing of the canvas changed, and no program heard of it.
        #expect(frames.map(\.frame) == trio && scene.savedFrames == trio && scene.notice == nil)
        #expect(try Data(contentsOf: scene.json) == before && scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `on the empty canvas, by Esc or with another app in front it leaves nothing`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b) = (frames[0], frames[1])
        let drops = Drops(scene)
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers)])
        let free = scene.shown(310, 360), target = scene.middle(b)
        scene.pull(a, to: free)
        scene.release(free)
        #expect(scene.showsNothing && drops.pairs.isEmpty)
        for byEsc in [true, false] {
            scene.pull(a, to: target)
            #expect(scene.wiring.overlay.target != nil)
            if byEsc { scene.esc() } else { scene.leaveFront() }
            #expect(scene.showsNothing)
            // The rest of the press is for nobody.
            scene.mouse(.leftMouseDragged, target.x + 4, target.y)
            #expect(scene.showsNothing)
            scene.release(target)
            #expect(drops.pairs.isEmpty && !scene.canvas.isBusy)
            scene.comeToFront()
        }
        #expect(frames.map(\.frame) == trio && scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `on a bar, a notice or a panel it leaves nothing, also with a terminal below`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b) = (frames[0], frames[1])
        let drops = Drops(scene)
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers)])
        scene.canvas.show(notice: .reconnecting)
        try #require(scene.controller.openMapPanel())
        scene.window.layoutIfNeeded()
        let covers: [(name: String, view: NSView)] = [
            ("toolbar", scene.canvas.toolbar), ("projects", scene.canvas.workspaceStrip), ("zoom", scene.canvas.zoomControls),
            ("notice", try #require(scene.canvas.notice)), ("map", try #require(scene.canvas.mapPanel)),
        ]
        for cover in covers {
            let point = scene.center(cover.view)
            scene.put(b, below: point)
            try #require(scene.shownFrame(b).contains(point), "\(cover.name)")
            scene.pull(a, to: point)
            #expect(isClose(scene.wiring.overlay.line?.end, point) && scene.wiring.overlay.target == nil, "\(cover.name)")
            scene.release(point)
            #expect(drops.pairs.isEmpty && scene.showsNothing && !scene.canvas.isBusy, "\(cover.name)")
            // Also when the last movement was over a terminal that would take it.
            scene.canvas.place([b.id: trio[1]])
            scene.pull(a, to: scene.middle(b))
            try #require(scene.wiring.overlay.target != nil, "\(cover.name)")
            scene.release(point)
            #expect(drops.pairs.isEmpty && scene.showsNothing && !scene.canvas.isBusy, "\(cover.name)")
        }
        // The same terminal takes it where nothing is over it.
        scene.canvas.place([b.id: trio[1]])
        scene.pull(a, to: scene.middle(b))
        #expect(scene.wiring.overlay.target != nil)
        scene.release(scene.middle(b))
        #expect(drops.pairs == [[a.id.value, b.id.value]])
        // And when the last movement was out of it.
        scene.pull(a, to: scene.shown(310, 360))
        #expect(scene.wiring.overlay.target == nil)
        scene.release(scene.middle(b))
        #expect(drops.pairs == [[a.id.value, b.id.value], [a.id.value, b.id.value]])
    }

    /// Whoever listens says why.
    @Test func `what cannot be joined is still told, and so is a click on the port`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b, c) = (frames[0], frames[1], frames[2])
        let drops = Drops(scene)
        scene.setParties([(a, .asksAndAnswers), (b, .notLinked), (c, .plainShell)])
        for target in [b, c, a] {
            scene.pull(a, to: scene.middle(target))
            #expect(scene.wiring.overlay.target == nil)
            scene.release(scene.middle(target))
        }
        scene.click(at: scene.port(a))
        #expect(drops.pairs == [b, c, a, a].map { [a.id.value, $0.id.value] })
    }

    @Test func `two terminals with a wire are not joined again, and without its agent the gesture leaves`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b) = (frames[0], frames[1])
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers)])
        #expect(scene.wiring.targets(from: a.id.value) == [b.id.value])
        scene.wiring.wires = [CanvasWire(
            source: b.id.value, target: a.id.value, curve: WireCurve(from: b.frame, to: a.frame)
        )]
        #expect(scene.wiring.targets(from: a.id.value).isEmpty)
        scene.wiring.wires = []
        scene.pull(a, to: scene.middle(b))
        #expect(scene.wiring.overlay.target != nil)
        scene.setParties([(a, .plainShell), (b, .asksAndAnswers)])
        #expect(scene.showsNothing)
        scene.release(scene.middle(b))
        #expect(!scene.canvas.isBusy)
    }

    @Test func `it leaves with the terminal it came from, when that one closes`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b) = (frames[0], frames[1])
        let drops = Drops(scene), point = scene.middle(b)
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers)])
        scene.pull(a, to: point)
        #expect(scene.wiring.overlay.target != nil)
        scene.service.shells[0].exit()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.showsNothing)
        // The rest of the press is for nobody.
        scene.mouse(.leftMouseDragged, point.x + 4, point.y)
        #expect(scene.showsNothing)
        scene.release(point)
        #expect(drops.pairs.isEmpty && b.frame == trio[1] && !scene.canvas.isBusy)
    }

    @Test func `without the terminal below it, it goes on, and there is nobody to join`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b, c) = (frames[0], frames[1], frames[2])
        let drops = Drops(scene), point = scene.middle(b)
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers), (c, .asksAndAnswers)])
        scene.pull(a, to: point)
        #expect(scene.wiring.overlay.target != nil)
        scene.service.shells[1].exit()
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.wiring.overlay.target == nil && scene.wiring.overlay.line?.isJoined == false)
        #expect(isClose(scene.wiring.overlay.line?.end, point) && scene.canvas.isBusy)
        scene.release(point)
        #expect(drops.pairs.isEmpty && scene.showsNothing && !scene.canvas.isBusy)
        // Nothing of that gesture is left for the next one.
        scene.pull(a, to: scene.middle(c))
        scene.release(scene.middle(c))
        #expect(drops.pairs == [[a.id.value, c.id.value]])
    }

    @Test(arguments: scales)
    func `it goes along with a terminal that takes another size in the middle of it`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale)), (a, b) = (frames[0], frames[1])
        let drops = Drops(scene), point = scene.middle(b)
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers)])
        scene.pull(a, to: point)
        scene.canvas.place([a.id: CGRect(x: 100, y: 200, width: 200, height: 160)])
        #expect(areClose(scene.ports, [scene.shown(300, 280)]) && isClose(scene.wiring.overlay.line?.start, scene.shown(300, 280)))
        #expect(scene.wiring.overlay.target?.area == scene.shownFrame(b))
        scene.canvas.place([b.id: CGRect(x: 320, y: 180, width: 240, height: 200)])
        #expect(scene.wiring.overlay.target?.area == scene.shownFrame(b))
        #expect(isClose(scene.wiring.overlay.line?.end, scene.shown(320, 280)) && scene.wiring.overlay.line?.isJoined == true)
        // No longer below the pointer.
        scene.canvas.place([b.id: CGRect(x: 320, y: 180, width: 80, height: 200)])
        #expect(scene.wiring.overlay.target == nil && isClose(scene.wiring.overlay.line?.end, point))
        scene.canvas.place([b.id: CGRect(x: 320, y: 180, width: 240, height: 200)])
        scene.release(point)
        #expect(drops.pairs == [[a.id.value, b.id.value]] && scene.showsNothing && !scene.canvas.isBusy)
    }

    /// Two that touch: the port is under the one in front.
    @Test func `a port behind another terminal takes nothing`() async throws {
        let places = [CGRect(x: 100, y: 200, width: 180, height: 120), CGRect(x: 260, y: 200, width: 180, height: 120)]
        let (scene, frames) = try await openScene(places, camera(1)), (a, b) = (frames[0], frames[1])
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers)])
        scene.move(to: scene.shown(150, 260))
        // The one that shows is of the terminal with the keyboard.
        #expect(b.isFocused && areClose(scene.ports, [scene.port(b)]) && scene.wiring.source(at: scene.port(a)) == nil)
        scene.window.makeFirstResponder(scene.canvas)
        #expect(scene.ports.isEmpty)
        scene.move(to: scene.shown(400, 260))
        #expect(areClose(scene.ports, [scene.port(b)]))
    }

    @Test(arguments: scales)
    func `above and below the port the edge resizes, and the header moves`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale)), a = frames[0]
        let drops = Drops(scene)
        scene.setParties([(a, .asksAndAnswers), (frames[1], .asksAndAnswers)])
        let edge = CGPoint(x: scene.port(a).x + 2, y: scene.port(a).y + 14)
        scene.dragAndDrop(edge, by: 20, 0)
        #expect(a.frame == CGRect(x: 100, y: 200, width: 200, height: 120))
        scene.dragAndDrop(scene.header(a), by: 0, 30, .command)
        #expect(a.frame.origin == CGPoint(x: 100, y: 230) && drops.pairs.isEmpty)
    }

    // MARK: Keyboard and VoiceOver

    @Test func `the keyboard goes from one possible terminal to the next, and Return joins them`() async throws {
        let (scene, frames) = try await openScene([trio[2], trio[1], trio[0]], camera(1))
        let (c, b, a) = (frames[0], frames[1], frames[2]), drops = Drops(scene)
        let menu = try #require(NexoApp.menu(connectsTerminals: true).item(withTitle: "Terminal")?.submenu)
        let item = try #require(menu.item(withTitle: "Conectar a outro terminal…"))
        #expect(!scene.window.validateMenuItem(item))
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers), (c, .asksAndAnswers)])
        #expect(a.isFocused && scene.window.validateMenuItem(item))
        func start() { _ = scene.window.tryToPerform(item.action!, with: item) }

        // C is nearer than B.
        start()
        #expect(scene.wiring.isChoosing && scene.canvas.isBusy && !scene.canvas.takesCommands && !a.isFocused)
        #expect(scene.wiring.overlay.target?.area == scene.shownFrame(c) && scene.announcements.last == c.spokenName)
        scene.key("\t", code: 48)
        #expect(scene.wiring.overlay.target?.area == scene.shownFrame(b) && scene.announcements.last == b.spokenName)
        scene.key(Direction.right.key, [.function, .numericPad])
        #expect(scene.wiring.overlay.target?.area == scene.shownFrame(c))
        scene.key("\u{19}", .shift, code: 48)
        #expect(scene.wiring.overlay.target?.area == scene.shownFrame(b))
        #expect(drops.pairs.isEmpty)
        scene.key("\r", code: 36)
        #expect(drops.pairs == [[a.id.value, b.id.value]] && !scene.wiring.isChoosing && scene.showsNothing)

        // Esc gives the keyboard back to the terminal it was in.
        scene.click(at: scene.middle(a))
        start()
        #expect(scene.wiring.isChoosing)
        scene.esc()
        #expect(!scene.wiring.isChoosing && scene.showsNothing && a.isFocused && drops.pairs.count == 1)
        // And so does a click anywhere, which goes on as any other.
        start()
        scene.click(at: scene.middle(b))
        #expect(!scene.wiring.isChoosing && b.isFocused && !scene.canvas.isBusy)
        #expect(scene.service.shells.allSatisfy { $0.typed.isEmpty })
    }

    @Test func `VoiceOver has one action for each terminal it may be joined to`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1)), (a, b, c) = (frames[0], frames[1], frames[2])
        let drops = Drops(scene)
        scene.setParties([(a, .onlyAsks), (b, .asksAndAnswers), (c, .plainShell)])
        let actions = try #require(a.accessibilityCustomActions())
        #expect(actions.map(\.name) == ["Conectar a \(b.spokenName)"])
        #expect(b.accessibilityCustomActions()?.isEmpty == true && c.accessibilityCustomActions()?.isEmpty == true)
        #expect(actions.first?.handler?() == true && drops.pairs == [[a.id.value, b.id.value]])
        // Of before the agent left.
        scene.setParties([(a, .onlyAsks), (b, .plainShell)])
        #expect(actions.first?.handler?() == false && drops.pairs.count == 1)
    }
}
