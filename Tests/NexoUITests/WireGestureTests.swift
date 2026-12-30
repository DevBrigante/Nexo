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

    var showsNothing: Bool { wiring.overlay.line == nil && wiring.overlay.target == nil }
}

private func isClose(_ a: CGPoint?, _ b: CGPoint) -> Bool { a.map { hypot($0.x - b.x, $0.y - b.y) < 0.001 } ?? false }

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WireGestureTests {
    /// What the app does until something carries the questions.
    @Test func `without anything to carry the questions there is no port, and the edge only resizes`() async throws {
        let (scene, frames) = try await openScene(trio, camera(1))
        let a = frames[0], port = scene.port(a)
        scene.move(to: port)
        #expect(scene.wiring.overlay.port == nil && scene.wiring.source(at: port) == nil)
        #expect(a.accessibilityCustomActions()?.isEmpty != false)
        #expect(NexoApp.menu().item(withTitle: "Terminal")?.submenu?.item(withTitle: "Conectar a outro terminal…") == nil)
        scene.dragAndDrop(port, by: 40, 0)
        #expect(a.frame.width == 220)
    }

    @Test(arguments: scales)
    func `the port comes with the pointer, only where an agent may ask`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(trio, camera(scale)), (a, b, c) = (frames[0], frames[1], frames[2])
        scene.setParties([(a, .onlyAsks), (b, .notLinked), (c, .plainShell)])
        #expect(scene.wiring.overlay.port == nil)
        scene.move(to: scene.middle(a))
        #expect(isClose(scene.wiring.overlay.port, scene.port(a)) && scene.showsNothing)
        for other in [b, c] {
            scene.move(to: scene.middle(other))
            #expect(scene.wiring.overlay.port == nil && scene.wiring.source(at: scene.port(other)) == nil)
        }
        // Outside the frame it still takes the press.
        let outside = CGPoint(x: scene.port(a).x + 8, y: scene.port(a).y)
        scene.move(to: outside)
        #expect(scene.wiring.overlay.port != nil && scene.wiring.source(at: outside) === a)
        scene.move(to: scene.shown(310, 390))
        #expect(scene.wiring.overlay.port == nil)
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

    @Test func `it goes with the wire that exists, and away with its terminal`() async throws {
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

    /// Two that touch: the port is under the one in front.
    @Test func `a port behind another terminal takes nothing`() async throws {
        let places = [CGRect(x: 100, y: 200, width: 180, height: 120), CGRect(x: 260, y: 200, width: 180, height: 120)]
        let (scene, frames) = try await openScene(places, camera(1)), (a, b) = (frames[0], frames[1])
        scene.setParties([(a, .asksAndAnswers), (b, .asksAndAnswers)])
        scene.move(to: scene.shown(150, 260))
        #expect(scene.wiring.overlay.port == nil && scene.wiring.source(at: scene.port(a)) == nil)
        scene.move(to: scene.shown(400, 260))
        #expect(isClose(scene.wiring.overlay.port, scene.port(b)))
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
