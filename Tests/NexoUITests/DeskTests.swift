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

    /// What is around the text of the terminals, and the desk behind them.
    private func bars(_ scene: Scene) -> [NSView] {
        [scene.canvas] + scene.canvas.frameViews.flatMap { frameView in
            frameView.subviews.filter { $0 !== frameView.surface }.flatMap(all)
        }
    }

    private func colors(_ frameView: TerminalFrameView) -> Set<UInt32> {
        Set((frameView.look.edge?.gradient.stops ?? []).map {
            UInt32($0.color.color.r) << 16 | UInt32($0.color.color.g) << 8 | UInt32($0.color.color.b)
        })
    }

    @Test func `with 30 terminals there is a single shadow, with its path`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let client = NexoClient(channel: try scene.service.connect()) { _ in }
        defer { client.close() }
        let places = (0..<30).map { CGRect(x: 10 + $0 % 6 * 170, y: 70 + $0 / 6 * 150, width: 160, height: 140) }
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
        let behind = try await scene.open(at: 20, 80), inUse = try await scene.open(at: 570, 80)
        #expect(inUse.isFocused && inUse.isOutlined && !inUse.hasRing && !behind.isOutlined)
        behind.isSelected = true
        #expect(behind.hasRing && behind.isOutlined && shadows(scene).count == 1)
        behind.isSelected = false
        #expect(!behind.isOutlined)
        // Enlarged, there is nothing to tell it apart from.
        inUse.isEnlarged = true
        #expect(!inUse.isOutlined && shadows(scene).isEmpty)
    }

    @Test(arguments: Theme.allCases)
    func `the edge has more than one color only in the terminal in use, from half of its size on`(theme: Theme) async throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        let behind = try await scene.open(at: 20, 80), inUse = try await scene.open(at: 570, 80)
        #expect(colors(inUse).count > 1 && colors(behind).count == 1)
        scene.pinch(to: 0.5, at: .zero)
        #expect(colors(inUse).count > 1)
        scene.pinch(to: 0.42, at: .zero)
        #expect(colors(inUse).count == 1 && colors(behind).count == 1 && colors(inUse) != colors(behind))
        scene.pinch(to: 1.56, at: .zero)
        #expect(colors(inUse).count > 1)
    }

    @Test func `moving the canvas and writing in a terminal draw neither the desk nor the bars again`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 20, 80)
        try await scene.open(at: 570, 80)
        scene.service.shells[0].emit("ready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        scene.window.layoutIfNeeded()
        func drawnAgain(after change: () async throws -> Void) async throws -> [String] {
            bars(scene).forEach { $0.needsDisplay = false }
            try await change()
            scene.window.layoutIfNeeded()
            return bars(scene).filter(\.needsDisplay).map { "\(type(of: $0))" }
        }
        let moved = try await drawnAgain { scene.scroll(-7, 3) }
        #expect(moved == [])
        let written = try await drawnAgain {
            scene.service.shells[0].emit("\r\nmore")
            #expect(await waitUntil { frameView.text.contains("more") })
        }
        #expect(written == [])
        // Something that does ask for it.
        let recolored = try await drawnAgain { scene.window.appearance = NSAppearance(named: .darkAqua) }
        #expect(!recolored.isEmpty)
    }
}
