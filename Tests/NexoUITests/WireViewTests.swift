import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

/// The two terminals of the design.
private let pair = [CGRect(x: 52, y: 102, width: 482, height: 405), CGRect(x: 637, y: 147, width: 428, height: 299)]
private let scales: [CGFloat] = [0.42, 1, 1.56]

/// Keeps the middle of the wire at the middle of the canvas.
private func camera(_ scale: CGFloat) -> Camera {
    Camera(origin: CGPoint(x: 582 - 560 / scale, y: 281 - 390 / scale), scale: scale)
}

@MainActor
private extension Scene {
    @discardableResult
    func showWire(
        from source: TerminalFrameView, to target: TerminalFrameView, both: Bool = false, look: WireDisplay.Look = .active
    ) throws -> WireView {
        let wire = CanvasWire(
            id: canvas.wireViews.first?.display.wire.id ?? UUID(), source: source.id.value, target: target.id.value,
            goesBothWays: both, curve: WireCurve(from: source.frame, to: target.frame)
        )
        canvas.show(wires: [WireDisplay(wire: wire, sourceName: "Claude Code", targetName: "Codex", look: look)])
        return try #require(canvas.wireViews.first)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WireViewTests {
    @Test func `it hangs from one terminal to the other, as in the design`() async throws {
        let (scene, frames) = try await openScene(pair, Camera())
        let view = try scene.showWire(from: frames[0], to: frames[1])
        #expect(!view.isHidden && view.path?.start == CGPoint(x: 534, y: 225) && view.path?.end == CGPoint(x: 637, y: 269))
        #expect(view.path?.control == CGPoint(x: 579, y: 315))
        // With the camera at the origin the desk clips the line without moving the sign.
        let sign = try #require(view.path?.middle)
        #expect(scene.canvas.convert(sign, from: view.superview) == CGPoint(x: 582.25, y: 281))
        for theme in [NSAppearance.Name.aqua, .darkAqua] {
            scene.window.appearance = NSAppearance(named: theme)
            try scene.showWire(from: frames[0], to: frames[1])
            let active = try scene.screenshot(pixelsPerPoint: 2), tokens = Tokens.of(scene.canvas.theme)
            // Inside the sign, beside the arrow.
            #expect(active.color(2 * 571, 2 * 281).isClose(tokens.wire))
            #expect(active.has(tokens.wire, in: CGRect(x: 2 * 544, y: 2 * 235, width: 2 * 12, height: 2 * 20)))
            // Sample only the curve segments between the end circles and the middle sign, so the solid ends do not skew the dashes.
            func painted(_ image: NSBitmapImageRep, _ color: ColorValue) -> Int {
                let boxes = [(2 * 546..<2 * 562, 2 * 242..<2 * 275), (2 * 603..<2 * 623, 2 * 274..<2 * 290)]
                return boxes.reduce(0) { total, box in
                    total + box.0.reduce(0) { count, x in
                        count + box.1.count { image.color(x, $0).isClose(color) }
                    }
                }
            }
            // The dashes are measured by the whole line of the same color, which comes before them.
            var whole = painted(active, tokens.wire)
            // Dashes of 2 with 7 in between and round ends (~41% painted on the pure curve).
            for (look, color, isDashed) in [
                (.draft, tokens.wire, true), (.paused, tokens.wirePaused, false), (.idle, tokens.wirePaused, true),
            ] as [(WireDisplay.Look, ColorValue, Bool)] {
                try scene.showWire(from: frames[0], to: frames[1], look: look)
                let image = try scene.screenshot(pixelsPerPoint: 2), count = painted(image, color)
                let middle = image.color(2 * 571, 2 * 281), measured = "\(look) \(theme.rawValue): \(count) of \(whole), sign \(middle)"
                #expect(middle.isClose(color), "\(measured)")
                #expect(isDashed ? count < whole * 65 / 100 && count > whole * 2 / 10 : count > whole * 9 / 10, "\(measured)")
                if !isDashed { whole = count }
            }
        }
    }

    @Test(arguments: scales)
    func `a click near the line opens it, and one beside it is for the canvas`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(pair, camera(scale))
        let view = try scene.showWire(from: frames[0], to: frames[1]), path = try #require(view.path)
        var opened: [UUID] = []
        scene.canvas.onWireClick = { opened.append($0) }
        // The line goes down here, so beside it is to the left.
        let onLine = path.point(at: 0.3)
        let line = scene.shown(onLine.x, onLine.y)
        for distance in [0, 5] as [CGFloat] { scene.click(at: CGPoint(x: line.x - distance, y: line.y)) }
        #expect(opened == [view.display.wire.id, view.display.wire.id])
        scene.click(at: scene.shown(path.middle.x, path.middle.y + 10))
        #expect(opened.count == 3)
        // Above the straight line between the ends there is only canvas.
        let empty = scene.shown(585, 200)
        scene.click(at: empty)
        #expect(opened.count == 3 && scene.window.firstResponder === scene.canvas)
        // Where it touches the frame, the edge still resizes.
        let edge = scene.shown(path.end.x, path.end.y)
        #expect(scene.canvas.arrange.target(at: CGPoint(x: edge.x - 1, y: edge.y))?.frameView === frames[1])
        #expect(frames.map(\.frame) == pair)
    }

    @Test(arguments: scales)
    func `it goes along with the frames in the middle of a gesture, and back with them`(scale: CGFloat) async throws {
        let (scene, frames) = try await openScene(pair, camera(scale)), (a, b) = (frames[0], frames[1])
        let view = try scene.showWire(from: a, to: b), before = try #require(view.path)
        let header = scene.header(b)
        let end = scene.drag(header, by: 40, 30, .command)
        #expect(b.frame.origin == CGPoint(x: 677, y: 177))
        #expect(view.path?.start == before.start && view.path?.end == CGPoint(x: before.end.x + 40, y: before.end.y + 30))
        scene.esc()
        #expect(view.path == before)
        scene.release(end)
        // To the other side of the first one.
        scene.canvas.place([b.id.value: CGRect(x: -500, y: 147, width: 428, height: 299)])
        #expect(view.path?.start.x == 52 && view.path?.end.x == -72 && view.path?.heading == .left)
        scene.canvas.place([b.id.value: pair[1]])
        #expect(view.path == before)
    }

    @Test func `it is behind the frames, and away with one of them, with the project and with an enlarged terminal`() async throws {
        let (scene, frames) = try await openScene(pair, Camera()), (a, b) = (frames[0], frames[1])
        let view = try scene.showWire(from: a, to: b)
        var opened = 0
        scene.canvas.onWireClick = { _ in opened += 1 }
        scene.canvas.show(enlarged: a.elementID)
        #expect(view.superview?.isHidden == true)
        scene.canvas.show(enlarged: nil)
        #expect(view.superview?.isHidden == false && view.path?.start == CGPoint(x: 534, y: 225))
        // Both frames now cover the middle of the line.
        scene.canvas.place([b.id.value: CGRect(x: 300, y: 200, width: 428, height: 299)])
        let middle = try #require(view.path?.middle)
        scene.click(at: middle)
        #expect(opened == 0)
        scene.canvas.elementViews = [a]
        #expect(view.isHidden && view.path == nil)
        scene.canvas.clear()
        #expect(scene.canvas.wireViews.isEmpty)
    }

    @Test func `VoiceOver hears where it goes, and opens it`() async throws {
        let (scene, frames) = try await openScene(pair, Camera())
        let view = try scene.showWire(from: frames[0], to: frames[1])
        var opened = 0
        scene.canvas.onWireClick = { _ in opened += 1 }
        #expect(view.isAccessibilityElement() && view.accessibilityRole() == .button)
        #expect(view.accessibilityLabel() == "Cabo de Claude Code para Codex")
        #expect(view.accessibilityPerformPress() && opened == 1)
        #expect(try scene.showWire(from: frames[0], to: frames[1], both: true, look: .idle) === view)
        // The other way comes back unchecked.
        #expect(view.accessibilityLabel() == "Cabo de Claude Code para Codex, sem permissão" && view.style.sign == .arrow)
        #expect(try scene.showWire(from: frames[0], to: frames[1], both: true, look: .active) === view)
        #expect(view.accessibilityLabel() == "Cabo entre Claude Code e Codex" && view.style.sign == .bothWays)
    }

    @Test func `the port of a terminal is over the wire that leaves from there`() async throws {
        let (scene, frames) = try await openScene(pair, Camera()), (a, b) = (frames[0], frames[1])
        try scene.showWire(from: a, to: b)
        scene.canvas.wiring.parties = Dictionary(uniqueKeysWithValues: frames.map {
            ($0.id.value, WireParty(terminal: $0.id.value, project: Scene.project, role: .asksAndAnswers))
        })
        #expect(scene.canvas.wiring.source(at: CGPoint(x: 541, y: 244)) === a)
    }

    /// The only way to it without the pointer or VoiceOver.
    @Test func `the keyboard also gets to a terminal that already has a wire`() async throws {
        let (scene, frames) = try await openScene([pair[1], pair[0]], Camera()), (b, a) = (frames[0], frames[1])
        let view = try scene.showWire(from: a, to: b)
        var drops: [[UUID]] = []
        scene.canvas.wiring.onDrop = { drops.append([$0, $1]) }
        scene.canvas.wiring.parties = Dictionary(uniqueKeysWithValues: frames.map {
            ($0.id.value, WireParty(terminal: $0.id.value, project: Scene.project, role: .asksAndAnswers))
        })
        scene.canvas.wiring.wires = [view.display.wire]
        #expect(a.isFocused && scene.canvas.wiring.targets(from: a.id.value).isEmpty)
        scene.window.connectTerminal(nil)
        #expect(scene.canvas.wiring.isChoosing && scene.announcements.last == "\(b.spokenName), já conectado")
        scene.key("\r", code: 36)
        #expect(drops == [[a.id.value, b.id.value]])
    }
}
