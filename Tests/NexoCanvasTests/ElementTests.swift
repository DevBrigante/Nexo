import CoreGraphics
import Foundation
import NexoTestSupport
import Testing
@testable import NexoCanvas

extension ArrangeGesture {
    /// With the same smallest size for all of them.
    init(_ kind: Kind, frames: [UUID: CGRect], from start: CGPoint, minimum: CGSize, slack: CGFloat, snapDistance: CGFloat) {
        self.init(
            kind, frames: frames, from: start, minimums: frames.mapValues { _ in minimum }, slack: slack,
            snapDistance: snapDistance
        )
    }
}

/// Exists only here: a type of element that is not a terminal, and that the app knows nothing about.
private let card = CanvasElement(kind: .other("test-card"), minimumSize: CGSize(width: 60, height: 40))
private let window = CGSize(width: 1120, height: 780)
private let visible = CGRect(x: 0, y: 62, width: 1120, height: 718)

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 200, _ height: CGFloat = 120) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

/// What is not a terminal does all that a terminal does on the canvas.
@MainActor
@Suite struct ElementTests {
    private let terminal = UUID(), note = UUID(), stranger = UUID()

    /// From left to right: a terminal, a card and something that this build cannot show, which is in front.
    private func model(_ area: CanvasArea? = nil) -> CanvasModel {
        let model = CanvasModel(document: CanvasDocument(
            id: UUID(),
            nodes: [
                CanvasNode(terminal: terminal, frame: rect(100, 200, 300, 200)),
                CanvasNode(id: note, kind: card.kind, frame: rect(500, 260), area: area?.id),
                CanvasNode(id: stranger, kind: .other("from-the-future"), frame: rect(900, 200)),
            ],
            areas: [area].compactMap(\.self)
        ), elements: [card])
        model.setCamera(Camera(), viewport: window)
        return model
    }

    @Test func `the model knows the terminal and the types it was made with`() {
        let nodes = model().document.nodes
        #expect(nodes.map { model().element(of: $0) } == [.terminal, card, nil])
        #expect(nodes.map { CanvasModel(document: CanvasDocument(id: UUID())).element(of: $0) } == [.terminal, nil, nil])
    }

    @Test func `it is selected and comes to the front along with the terminals`() {
        let m = model()
        m.select([terminal, note, stranger])
        #expect(m.selection == [terminal, note])
        m.bringToFront(m.selection)
        #expect(m.document.nodes.map(\.id) == [stranger, terminal, note])
    }

    @Test func `the keys go through it, and the one in front may be it`() {
        let m = model()
        #expect(m.neighbor(of: terminal, to: .right, viewport: window) == note)
        #expect(m.neighbor(of: note, to: .left, viewport: window) == terminal)
        #expect(m.neighbor(of: note, to: .right, viewport: window) == nil)
        #expect(m.next(after: terminal, forward: true, viewport: window) == note)
        #expect(m.next(after: note, forward: true, viewport: window) == terminal)
        #expect(m.next(after: nil, forward: true, viewport: window) == note && m.frontElement(in: nil) == note)
        m.bringToFront(terminal)
        #expect(m.next(after: nil, forward: true, viewport: window) == terminal && m.frontElement(in: nil) == terminal)
    }

    @Test func `a mixed group aligns, is distributed, and every step can be undone and redone`() {
        let m = model(), third = UUID()
        m.add(third, as: card, at: rect(1000, 300))
        let before = m.document.nodes
        m.select([terminal, note, third])
        #expect(m.arrange(.alignTop)?.after == [note: rect(500, 200), third: rect(1000, 200)])
        #expect(m.arrange(.distribute)?.after == [note: rect(600, 200)])
        let after = m.document.nodes
        #expect(m.undo()?.kind == .distribute && m.undo()?.kind == .align && m.document.nodes == before)
        #expect(m.redo()?.kind == .align && m.redo()?.kind == .distribute && m.document.nodes == after)
    }

    @Test func `once it is gone, nothing is left about it, and what this build cannot show stays`() {
        let m = model()
        m.select([terminal, note])
        _ = m.apply([terminal: rect(120, 200, 300, 200), note: rect(520, 260)], as: .move)
        #expect(m.remove(note) && !m.remove(note) && !m.remove(stranger))
        #expect(m.selection == [terminal] && m.document.nodes.map(\.id) == [terminal, stranger])
        #expect(m.undo()?.after == [terminal: rect(100, 200, 300, 200)] && !m.canUndo)
    }

    @Test func `it is of the area it was drawn in, which is where it was after it is gone`() {
        let area = CanvasArea(folder: "/wt/filtros", branch: "feat/filtros", frame: rect(5000, 5000)), m = model(area)
        #expect(!m.isEmpty(area.id) && m.bounds(of: area.id) == rect(500, 260) && m.frontElement(in: area.id) == note)
        #expect(m.destination(from: CGPoint(x: 510, y: 270)) == area.id)
        m.remove(note)
        #expect(m.isEmpty(area.id) && m.bounds(of: area.id)?.origin == CGPoint(x: 500, y: 260))
    }

    /// The service only knows of terminals.
    @Test func `it stays when no terminal comes back`() {
        let m = model()
        m.select([terminal, note])
        m.reconcile(alive: [], visibleArea: visible)
        #expect(m.document.nodes.map(\.id) == [note, stranger] && m.selection == [note])
    }

    @Test(arguments: [0.42, 1, 1.56] as [CGFloat]) func `the camera goes to it`(scale: CGFloat) {
        let m = model()
        m.setCamera(Camera(origin: CGPoint(x: -5000, y: 3000), scale: scale), viewport: window)
        #expect(m.cameraShowing(terminal: note, in: window).shows(rect(500, 260), in: CanvasMetrics.desk(in: window)))
        #expect(m.cameraShowing(terminal: stranger, in: window) == m.camera)
    }

    /// The format has no place of its own for it.
    @Test func `the file keeps it as any other kind, in the same version`() throws {
        let base = TestFolder.new(), m = model(), file = LayoutFile(base: base, id: m.document.id)
        defer { try? FileManager.default.removeItem(at: base) }
        m.add(UUID(), as: card, at: rect(40, 500))
        try file.write(m.savedDocument)
        #expect(file.read() == .current(m.document))
        #expect(m.document.version == CanvasDocument.currentVersion && m.document.nodes.last?.kind == .other("test-card"))
    }
}

@Suite struct ElementSizeTests {
    /// The same strokes as those of a terminal, whose smallest size is another.
    @Test(arguments: [0.42, 1, 1.56] as [CGFloat])
    func `a drawing gives the size of the stroke, and only the smallest size of the type limits it`(scale: CGFloat) {
        let camera = Camera(origin: CGPoint(x: -137, y: 291), scale: scale), start = CGPoint(x: 400, y: 300)
        func drawn(_ width: CGFloat, _ height: CGFloat, as element: CanvasElement) -> CGRect? {
            let area = camera.toDocument(visible)
            var drawing = AreaDrawing(from: camera.toDocument(start), slack: CanvasMetrics.clickSlack / scale)
            drawing.move(to: camera.toDocument(CGPoint(x: start.x + width * scale, y: start.y + height * scale)), visibleArea: area)
            return drawing.finalArea(minimum: element.minimumSize, visibleArea: area)
        }
        #expect(drawn(1, 1, as: card) == nil)
        let strokes: [(stroke: CGSize, size: CGSize)] = [
            (CGSize(width: 90, height: 70), CGSize(width: 90, height: 70)),
            (CGSize(width: 30, height: 70), CGSize(width: 60, height: 70)),
            (CGSize(width: 200, height: 20), CGSize(width: 200, height: 40)),
        ]
        for (stroke, size) in strokes {
            let area = drawn(stroke.width, stroke.height, as: card)
            // The two edges are rounded, each one under its end of the stroke.
            #expect(area.map { abs($0.width - size.width) <= 1 && abs($0.height - size.height) <= 1 } == true, "\(String(describing: area))")
            let corner = area.map { camera.toView($0).origin }
            #expect(corner.map { hypot($0.x - start.x, $0.y - start.y) <= 1.5 * scale } == true)
        }
        #expect(drawn(90, 70, as: .terminal)?.size == CanvasElement.terminal.minimumSize)
    }

    private func resize(_ frames: [UUID: CGRect], _ minimums: [UUID: CGSize], by delta: CGFloat) -> ArrangeGesture.Result? {
        var gesture = ArrangeGesture(
            .resize(.right), frames: frames, from: .zero, minimums: minimums, slack: 4, snapDistance: 6
        )
        gesture.move(to: CGPoint(x: delta, y: 0), others: [], snapping: false)
        return gesture.result
    }

    @Test func `alone, it stops at the smallest size of its type`() {
        let id = UUID()
        let small = resize([id: rect(0, 0)], [id: card.minimumSize], by: -500)
        #expect(small?.frames[id]?.width == 60 && small?.isAtMinimum == true)
        let terminal = resize([id: rect(0, 0)], [id: CanvasElement.terminal.minimumSize], by: -500)
        #expect(terminal?.frames[id]?.width == 140 && terminal?.isAtMinimum == true)
    }

    @Test func `in a mixed group, the first one that cannot get smaller stops all of them`() {
        let terminal = UUID(), note = UUID()
        let minimums = [terminal: CanvasElement.terminal.minimumSize, note: card.minimumSize]
        // The terminal may go to 140 of 280, which is half, and the card still has room at half of its 200.
        let byTerminal = resize([terminal: rect(0, 0, 280), note: rect(280, 0, 200)], minimums, by: -1000)
        #expect(byTerminal?.frames == [terminal: rect(0, 0, 140), note: rect(140, 0, 100)] && byTerminal?.isAtMinimum == true)
        // Now the card is the one that stops them: 60 of 80, and the terminal has 300 of 400.
        let byCard = resize([terminal: rect(0, 0, 400), note: rect(400, 0, 80)], minimums, by: -1000)
        #expect(byCard?.frames == [terminal: rect(0, 0, 300), note: rect(300, 0, 60)] && byCard?.isAtMinimum == true)
    }
}

@Suite struct ElementSearchTests {
    @Test func `with the same match, it comes after the terminals and before the projects`() {
        let id = UUID()
        let candidates = [
            SearchCandidate(target: .project(id), kind: .project, name: "Pedidos"),
            SearchCandidate(target: .element(id), kind: .element, name: "Pedidos"),
            SearchCandidate(target: .terminal(id), kind: .terminal, name: "Pedidos"),
        ]
        #expect(ProjectSearch.results(for: "ped", in: candidates).map(\.kind) == [.terminal, .element, .project])
    }
}
