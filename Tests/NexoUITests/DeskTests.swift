import AppKit
import NexoCanvas
import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

/// How the pieces look on the desk, and how little it costs to show them.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct DeskTests {
    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    private func all(_ layer: CALayer) -> [CALayer] { [layer] + (layer.sublayers ?? []).flatMap(all) }

    private func shadows(_ scene: Scene) -> [CALayer] {
        scene.canvas.frameViews.compactMap(\.layer).flatMap(all).filter { $0.shadowOpacity > 0 }
    }

    private func corners(_ scene: Scene) -> [DeskCorner] { all(scene.canvas).compactMap { $0 as? DeskCorner } }

    /// What is around the text of the terminals, the desk behind them, and what is beside it.
    private func bars(_ scene: Scene) -> [NSView] {
        let canvas = scene.canvas
        let beside: [NSView] = [canvas.toolbar, canvas.createButton, canvas.spacesButton, canvas.searchButton]
        return [canvas] + corners(scene) + beside.flatMap(all) + canvas.frameViews.flatMap { frameView in
            frameView.subviews.filter { $0 !== frameView.surface }.flatMap(all)
        }
    }

    /// Without repeating any.
    private func colors(_ frameView: TerminalFrameView) -> [AlphaColor] {
        (frameView.look.edge?.gradient.stops ?? []).map(\.color).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    @Test func `with 30 terminals there is a single shadow, with its path`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let client = NexoClient(channel: try scene.service.connect()) { _ in }
        defer { client.close() }
        let places = (0..<30).map { CGRect(x: 100 + $0 % 6 * 165, y: 76 + $0 / 6 * 136, width: 160, height: 132) }
        var nodes: [CanvasNode] = []
        for place in places {
            let id = TerminalID()
            _ = try await client.request(
                .open(id: id, project: Scene.project, folder: Scene.home, expectedBranch: nil, grid: Grid(columns: 15, rows: 2)),
                as: TerminalState.self
            )
            nodes.append(CanvasNode(terminal: id.value, frame: place))
        }
        let reopened = try await scene.reopen(with: CanvasDocument(id: Scene.project, nodes: nodes))
        reopened.window.layoutIfNeeded()
        try #require(reopened.canvas.frameViews.count == 30)
        for index in [0, 7] {
            let frameView = try #require(reopened.canvas.frameView(TerminalID(nodes[index].id)))
            reopened.click(frameView.surface)
            try #require(frameView.isFocused)
            #expect(shadows(reopened).count == 1)
            #expect(shadows(reopened).first === frameView.layer && frameView.layer?.shadowPath != nil)
        }
        // The path follows the scale of the canvas.
        reopened.pinch(to: 0.42, at: .zero)
        #expect(shadows(reopened).count == 1 && shadows(reopened).allSatisfy { $0.shadowPath != nil })
    }

    @Test func `the light is of the one in use, and the ring of the chosen ones`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let behind = try await scene.open(at: 100, 76), inUse = try await scene.open(at: 560, 420)
        #expect(inUse.isFocused && inUse.isOutlined && !inUse.hasRing && !behind.isOutlined)
        behind.isSelected = true
        #expect(behind.hasRing && behind.isOutlined && shadows(scene).count == 1)
        behind.isSelected = false
        #expect(!behind.isOutlined)
        // Enlarged, there is nothing to tell it apart from.
        inUse.isEnlarged = true
        #expect(!inUse.isOutlined && shadows(scene).isEmpty)
    }

    @Test func `the wide desk takes the place of the rail while a terminal is enlarged`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let terminal = try await scene.open(at: 150, 180), canvas = scene.canvas
        let originalDesk = canvas.desk
        func drawsRail() throws -> Bool {
            let image = try scene.screenshot()
            // At the left edge of the rail, outside even the widened desk.
            return !image.color(14, 350).isClose(image.color(8, 350))
        }
        try #require(try drawsRail())
        scene.click(terminal.enlargeButton)
        try #require(canvas.enlarged === terminal && canvas.toolbar.isHidden)
        #expect(canvas.desk == CGRect(x: 16, y: 68, width: 1088, height: 696))
        #expect(try !drawsRail())
        scene.click(canvas.exitButton)
        #expect(canvas.desk == originalDesk && !canvas.toolbar.isHidden)
        #expect(try drawsRail())
    }

    @Test(arguments: Theme.allCases)
    func `the edge has more than one color from half of its size on, and the one in use another`(theme: Theme) async throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        let behind = try await scene.open(at: 100, 76), inUse = try await scene.open(at: 560, 420)
        #expect(colors(inUse).count > 1 && colors(behind).count > 1 && colors(inUse) != colors(behind))
        scene.pinch(to: 0.5, at: .zero)
        #expect(colors(inUse).count > 1 && colors(behind).count > 1)
        scene.pinch(to: 0.42, at: .zero)
        #expect(colors(inUse).count == 1 && colors(behind).count == 1 && colors(inUse) != colors(behind))
        scene.pinch(to: 1.56, at: .zero)
        #expect(colors(inUse).count > 1 && colors(behind).count > 1)
    }

    @Test func `moving the canvas and writing in a terminal draw neither the desk nor the bars again`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 76)
        try await scene.open(at: 560, 420)
        scene.service.shells[0].emit("ready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        scene.window.layoutIfNeeded()
        // Moving an ancestor flags the layer of every view under it, drawn again or not, so what counts is `draw(_:)`.
        func drawnAgain(after change: () async throws -> Void) async throws -> [String] {
            let views = bars(scene).filter { !$0.isHidden && !$0.bounds.isEmpty }
            CATransaction.flush()
            let spy = DrawSpy(views)
            defer { spy.restore() }
            try await change()
            scene.window.layoutIfNeeded()
            CATransaction.flush()
            return views.filter { spy.drawn.contains(ObjectIdentifier($0)) }.map { "\(type(of: $0))" }
        }
        let moved = try await drawnAgain { scene.scroll(-7, 3) }
        #expect(moved == [])
        let written = try await drawnAgain {
            scene.service.shells[0].emit("\r\nmore")
            #expect(await waitUntil { frameView.text.contains("more") })
        }
        #expect(written == [])
        let hovered = try await drawnAgain {
            let map = scene.canvas.toolbar.mapButton
            map.mouseEntered(with: scene.pointer(.mouseEntered, scene.center(map)))
        }
        #expect(scene.canvas.toolbar.mapButton.isHovered)
        #expect(!hovered.isEmpty)
        #expect(!hovered.contains("CanvasView") && !hovered.contains("DeskCorner"))
        // Something that does ask for it.
        let recolored = try await drawnAgain { scene.window.appearance = NSAppearance(named: .darkAqua) }
        #expect(!recolored.isEmpty)
    }

    @Test func `what the camera brings to the edge of the desk ends there, also in the round corners`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 76)
        let desk = scene.canvas.desk
        // Just out of each round corner, and out of each side.
        let outside = [
            CGPoint(x: desk.minX + 3, y: desk.minY + 3), CGPoint(x: desk.maxX - 4, y: desk.minY + 3),
            CGPoint(x: desk.minX + 3, y: desk.maxY - 4), CGPoint(x: desk.maxX - 4, y: desk.maxY - 4),
            CGPoint(x: desk.minX - 5, y: desk.midY), CGPoint(x: desk.midX, y: desk.minY - 5),
            CGPoint(x: desk.maxX + 5, y: desk.midY), CGPoint(x: desk.midX, y: desk.maxY + 5),
        ]
        scene.canvas.place([frameView.elementID: CGRect(x: 5_000, y: 5_000, width: 540, height: 342)])
        let before = try scene.screenshot(), inside = CGPoint(x: desk.midX, y: desk.minY + 20)
        // Over all of it, with its header on the upper edge.
        let start = scene.canvas.camera.toDocument(CGPoint(x: -100, y: desk.minY - 20))
        scene.canvas.place([frameView.elementID: CGRect(origin: start, size: CGSize(width: 1_320, height: 900))])
        let after = try scene.screenshot()
        for point in outside {
            #expect(after.color(Int(point.x), Int(point.y)).isClose(before.color(Int(point.x), Int(point.y))), "\(point)")
        }
        #expect(!after.color(Int(inside.x), Int(inside.y)).isClose(before.color(Int(inside.x), Int(inside.y))))
        #expect(corners(scene).count == 4)
    }

    @Test func `every shadow of the window has its path, and nothing on the canvas has a mask`() async throws {
        let scene = Scene()
        await scene.controller.start()
        try await scene.open(at: 560, 420)
        scene.click(at: Scene.icon)
        try #require(scene.canvas.createMenu != nil)
        scene.window.layoutIfNeeded()
        let layer = try #require(scene.canvas.layer), layers = all(layer), shadows = layers.filter { $0.shadowOpacity > 0 }
        #expect(!shadows.isEmpty && shadows.allSatisfy { $0.shadowPath != nil })
        #expect(layers.allSatisfy { $0.mask == nil })
        let filtered = layers.filter { $0.backgroundFilters?.isEmpty == false || $0.filters?.isEmpty == false }
        #expect(filtered.isEmpty)
    }
}

/// Notes which of `views` get `draw(_:)` called, until `restore()`.
@MainActor
private final class DrawSpy {
    private(set) var drawn: Set<ObjectIdentifier> = []
    private var originals: [(Method, IMP, IMP)] = []

    init(_ views: [NSView]) {
        let selector = #selector(NSView.draw(_:))
        let watched = Set(views.map(ObjectIdentifier.init))
        let base = class_getInstanceMethod(NSView.self, selector)
        var seen: Set<OpaquePointer> = []
        for view in views {
            // A class without its own `draw(_:)` shares the method of the one above it, so each method only once.
            // That of `NSView` is left alone: every view without one, in other suites too, goes through it.
            guard let method = class_getInstanceMethod(type(of: view), selector), method != base,
                seen.insert(method).inserted
            else { continue }
            typealias Draw = @convention(c) (NSView, Selector, NSRect) -> Void
            let original = method_getImplementation(method)
            let call = unsafeBitCast(original, to: Draw.self)
            let spy: @convention(block) (NSView, NSRect) -> Void = { [weak self] view, rect in
                // Other suites draw through the same method, and those watched only draw on the main thread.
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        if watched.contains(ObjectIdentifier(view)) { self?.drawn.insert(ObjectIdentifier(view)) }
                    }
                }
                call(view, selector, rect)
            }
            let replacement = imp_implementationWithBlock(spy)
            originals.append((method, original, replacement))
            method_setImplementation(method, replacement)
        }
    }

    func restore() {
        for (method, original, replacement) in originals {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
        originals = []
    }
}
