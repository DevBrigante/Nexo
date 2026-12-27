import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

private let scales: [CGFloat] = [0.42, 1, 1.56]
private let a = UUID(), b = UUID()

/// One press and one step, both in screen points at this scale, as the window does it.
private func arrange(
    _ kind: ArrangeGesture.Kind, _ frames: [UUID: CGRect], by delta: CGVector, scale: CGFloat = 1, others: [CGRect] = [],
    snapping: Bool = true
) -> ArrangeGesture.Result? {
    let camera = Camera(origin: CGPoint(x: -37.3, y: 91.7), scale: scale), start = CGPoint(x: 311, y: 207)
    var gesture = ArrangeGesture(
        kind, frames: frames, from: camera.toDocument(start), minimum: CanvasElement.terminal.minimumSize,
        slack: CanvasMetrics.clickSlack / scale, snapDistance: CanvasMetrics.snapDistance / scale
    )
    gesture.move(
        to: camera.toDocument(CGPoint(x: start.x + delta.dx, y: start.y + delta.dy)), others: others, snapping: snapping
    )
    return gesture.result
}

@Suite struct ArrangeGestureTests {
    @Test(arguments: scales)
    func `up to 4 points of the screen is a click, and past them the frame follows in whole points`(scale: CGFloat) {
        let frame = CGRect(x: 100, y: 200, width: 540, height: 342)
        for still in [CGVector(dx: 3, dy: 0), CGVector(dx: 4, dy: 0), CGVector(dx: 0, dy: -4)] {
            #expect(arrange(.move, [a: frame], by: still, scale: scale) == nil)
        }
        let moved = arrange(.move, [a: frame], by: CGVector(dx: 200 * scale, dy: 100 * scale), scale: scale)
        #expect(moved?.frames == [a: CGRect(x: 300, y: 300, width: 540, height: 342)])
        #expect(moved?.guides == [] && moved?.isAtMinimum == false)
        let uneven = arrange(.move, [a: frame], by: CGVector(dx: 33.3, dy: -17.7), scale: scale)?.frames[a]
        #expect(uneven.map { $0.minX == $0.minX.rounded() && $0.minY == $0.minY.rounded() } == true)
    }

    @Test func `after it started, going back to the start is still the same gesture`() {
        let frame = CGRect(x: 100, y: 200, width: 540, height: 342)
        var gesture = ArrangeGesture(.move, frames: [a: frame], from: .zero, minimum: .zero, slack: 4, snapDistance: 6)
        gesture.move(to: CGPoint(x: 50, y: 50), others: [], snapping: true)
        gesture.move(to: CGPoint(x: 1, y: 0), others: [], snapping: true)
        #expect(gesture.result?.frames == [a: frame.offsetBy(dx: 1, dy: 0)])
        gesture.move(to: .zero, others: [], snapping: true)
        #expect(gesture.result?.frames == gesture.original)
    }

    @Test func `frames stop at the limits of the layout file`() {
        let far = CGRect(x: 999_950, y: 200, width: 540, height: 342)
        #expect(arrange(.move, [a: far], by: CGVector(dx: 200, dy: 0))?.frames[a]?.minX == 1_000_000)
        #expect(arrange(.move, [a: far], by: CGVector(dx: -3_000_000, dy: 0))?.frames[a]?.minX == -1_000_000)
        // Shrinking from the left takes the start to the right, up to the limit.
        #expect(arrange(.resize(.left), [a: far], by: CGVector(dx: 100, dy: 0))?.frames[a] ==
            CGRect(x: 1_000_000, y: 200, width: 490, height: 342))
        let near = CGRect(x: 100, y: 200, width: 540, height: 342)
        #expect(arrange(.resize(.right), [a: near], by: CGVector(dx: 500_000, dy: 0))?.frames[a]?.width == 100_000)
        #expect(arrange(.resize(.left), [a: near], by: CGVector(dx: -500_000, dy: 0))?.frames[a] ==
            CGRect(x: 640 - 100_000, y: 200, width: 100_000, height: 342))
    }

    @Test(arguments: scales)
    func `each handle moves only its edges, 40 points out`(scale: CGFloat) {
        let frame = CGRect(x: 100, y: 200, width: 540, height: 342)
        // By hand: left 100, top 200, right 640 and bottom 542.
        let expected: [(ResizeHandle, CGFloat, CGFloat, CGRect)] = [
            (.topLeft, -40, -40, CGRect(x: 60, y: 160, width: 580, height: 382)),
            (.top, 0, -40, CGRect(x: 100, y: 160, width: 540, height: 382)),
            (.topRight, 40, -40, CGRect(x: 100, y: 160, width: 580, height: 382)),
            (.right, 40, 0, CGRect(x: 100, y: 200, width: 580, height: 342)),
            (.bottomRight, 40, 40, CGRect(x: 100, y: 200, width: 580, height: 382)),
            (.bottom, 0, 40, CGRect(x: 100, y: 200, width: 540, height: 382)),
            (.bottomLeft, -40, 40, CGRect(x: 60, y: 200, width: 580, height: 382)),
            (.left, -40, 0, CGRect(x: 60, y: 200, width: 580, height: 342)),
        ]
        #expect(Set(expected.map(\.0)) == Set(ResizeHandle.allCases))
        for (handle, dx, dy, area) in expected {
            let result = arrange(.resize(handle), [a: frame], by: CGVector(dx: dx * scale, dy: dy * scale), scale: scale)
            #expect(result?.frames == [a: area], "\(handle)")
            #expect(result?.isAtMinimum == false)
        }
        // A side ignores the pointer along itself.
        let sideways = arrange(.resize(.right), [a: frame], by: CGVector(dx: 40 * scale, dy: 90 * scale), scale: scale)
        #expect(sideways?.frames == [a: CGRect(x: 100, y: 200, width: 580, height: 342)])
    }

    @Test(arguments: scales)
    func `at the minimum the opposite side stays, and a smaller frame does not grow`(scale: CGFloat) {
        let minimum = CanvasElement.terminal.minimumSize
        let frame = CGRect(x: 100, y: 200, width: 540, height: 342)
        for handle in ResizeHandle.allCases {
            let edges = handle.edges
            let delta = CGVector(dx: CGFloat(-edges.x) * 500 * scale, dy: CGFloat(-edges.y) * 500 * scale)
            let result = arrange(.resize(handle), [a: frame], by: delta, scale: scale), area = result?.frames[a] ?? .zero
            #expect(result?.isAtMinimum == true)
            #expect(area.width == (edges.x == 0 ? 540 : minimum.width) && area.height == (edges.y == 0 ? 342 : minimum.height))
            if edges.x < 0 { #expect(area.maxX == 640) } else { #expect(area.minX == 100) }
            if edges.y < 0 { #expect(area.maxY == 542) } else { #expect(area.minY == 200) }
        }

        let small = CGRect(x: 100, y: 200, width: minimum.width - 39, height: minimum.height - 19)
        let inwards = arrange(.resize(.right), [a: small], by: CGVector(dx: -50 * scale, dy: 0), scale: scale)
        #expect(inwards?.frames == [a: small] && inwards?.isAtMinimum == true)
        let outwards = arrange(.resize(.right), [a: small], by: CGVector(dx: 20 * scale, dy: 0), scale: scale)
        #expect(outwards?.frames == [a: CGRect(x: 100, y: 200, width: small.width + 20, height: small.height)])
        #expect(outwards?.isAtMinimum == false)
        for handle in ResizeHandle.allCases {
            let fraction = CGRect(x: 100.3, y: 200.7, width: 100.4, height: 90.9), edges = handle.edges
            let delta = CGVector(dx: CGFloat(-edges.x) * 50, dy: CGFloat(-edges.y) * 50)
            #expect(arrange(.resize(handle), [a: fraction], by: delta)?.frames == [a: fraction], "\(handle)")
        }
    }

    // MARK: Guides

    @Test(arguments: scales)
    func `an edge goes to the one of another up to 6 points of the screen away`(scale: CGFloat) {
        // The top starts 20 points of the screen below the one of the other.
        let other = CGRect(x: 800, y: 200, width: 540, height: 342)
        let frame = CGRect(x: 300, y: 200 + (20 / scale).rounded(), width: 400, height: 250)
        func dropped(_ distance: CGFloat, snapping: Bool = true) -> ArrangeGesture.Result? {
            let up = (200 + distance / scale - frame.minY) * scale
            return arrange(.move, [a: frame], by: CGVector(dx: 0, dy: up), scale: scale, others: [other], snapping: snapping)
        }
        for distance in [5, 6, -6] as [CGFloat] {
            let near = dropped(distance)
            #expect(near?.frames[a]?.origin == CGPoint(x: 300, y: 200))
            #expect(near?.guides == [AlignmentGuide(axis: .horizontal, position: 200, span: 300...1340)])
        }
        for (distance, snapping) in [(8, true), (6.5, true), (5, false)] as [(CGFloat, Bool)] {
            let free = dropped(distance, snapping: snapping)
            #expect(free?.guides == [])
            #expect(free?.frames[a]?.minY == (200 + distance / scale).rounded())
        }
    }

    @Test func `the nearest wins, and at the same distance an edge comes before a middle`() {
        let other = CGRect(x: 800, y: 200, width: 540, height: 342)
        let same = arrange(
            .move, [a: CGRect(x: 100, y: 220, width: 400, height: 342)], by: CGVector(dx: 0, dy: -17), others: [other]
        )
        #expect(same?.frames[a]?.minY == 200)
        #expect(same?.guides.count == 1 && [200, 542].contains(same?.guides.first?.position))
        // The middle of 100 points, at 371, is nearer than any edge.
        let middle = arrange(
            .move, [a: CGRect(x: 100, y: 300, width: 400, height: 100)], by: CGVector(dx: 0, dy: 18), others: [other]
        )
        #expect(middle?.frames[a]?.minY == 321)
        #expect(middle?.guides == [AlignmentGuide(axis: .horizontal, position: 371, span: 100...1340)])
        // Of two tops, 3 and 2 points away.
        let nearest = arrange(
            .move, [a: CGRect(x: 100, y: 223, width: 400, height: 250)], by: CGVector(dx: 0, dy: -20),
            others: [other, CGRect(x: 1400, y: 205, width: 100, height: 700)]
        )
        #expect(nearest?.frames[a]?.minY == 205)
    }

    @Test func `there is at most one line in each direction, along all the frames that meet it`() {
        let others = [CGRect(x: 100, y: 700, width: 400, height: 250), CGRect(x: 800, y: 200, width: 300, height: 300)]
        let result = arrange(
            .move, [a: CGRect(x: 120, y: 220, width: 350, height: 260)], by: CGVector(dx: -17, dy: -18), others: others
        )
        #expect(result?.frames == [a: CGRect(x: 100, y: 200, width: 350, height: 260)])
        #expect(result?.guides == [
            AlignmentGuide(axis: .vertical, position: 100, span: 200...950),
            AlignmentGuide(axis: .horizontal, position: 200, span: 100...1100),
        ])
    }

    @Test func `resizing aligns only the edge that moves, and never under the minimum`() {
        let frame = CGRect(x: 100, y: 200, width: 540, height: 342)
        // The left edges are 2 points apart, and stay so.
        let other = CGRect(x: 102, y: 700, width: 600, height: 300)
        let aligned = arrange(.resize(.right), [a: frame], by: CGVector(dx: 58, dy: 0), others: [other])
        #expect(aligned?.frames == [a: CGRect(x: 100, y: 200, width: 602, height: 342)])
        #expect(aligned?.guides == [AlignmentGuide(axis: .vertical, position: 702, span: 200...1000)])

        let minimum = CanvasElement.terminal.minimumSize.width
        let tooNear = CGRect(x: 100 + minimum - 2, y: 700, width: 600, height: 300)
        let refused = arrange(
            .resize(.right), [a: frame], by: CGVector(dx: minimum + 2 - 540, dy: 0), others: [tooNear]
        )
        #expect(refused?.frames[a]?.width == minimum + 2)
        #expect(refused?.guides == [] && refused?.isAtMinimum == false)
    }

    // MARK: More than one frame

    private let pair = [a: CGRect(x: 100, y: 200, width: 400, height: 300), b: CGRect(x: 700, y: 300, width: 500, height: 300)]

    @Test(arguments: scales)
    func `a group keeps its distances, and shrinks in proportion up to the first minimum`(scale: CGFloat) {
        let moved = arrange(.move, pair, by: CGVector(dx: 50 * scale, dy: 40 * scale), scale: scale)
        #expect(moved?.frames == pair.mapValues { $0.offsetBy(dx: 50, dy: 40) })
        let shrunk = arrange(.resize(.right), pair, by: CGVector(dx: -110 * scale, dy: 0), scale: scale)
        #expect(shrunk?.frames == [
            a: CGRect(x: 100, y: 200, width: 360, height: 300), b: CGRect(x: 640, y: 300, width: 450, height: 300),
        ])
        let smallest = arrange(.resize(.right), pair, by: CGVector(dx: -800 * scale, dy: 0), scale: scale)
        #expect(smallest?.isAtMinimum == true)
        #expect(smallest?.frames == [
            a: CGRect(x: 100, y: 200, width: 120, height: 300), b: CGRect(x: 280, y: 300, width: 150, height: 300),
        ])
    }
}

@MainActor
@Suite struct LayoutHistoryTests {
    private let frames = [CGRect(x: 100, y: 200, width: 540, height: 342), CGRect(x: 800, y: 200, width: 540, height: 342)]

    private func model() -> (CanvasModel, UUID, UUID) {
        let nodes = frames.map { CanvasNode(terminal: UUID(), frame: $0) }
        return (CanvasModel(document: CanvasDocument(id: UUID(), nodes: nodes)), nodes[0].terminal, nodes[1].terminal)
    }

    @Test func `undo and redo bring back exactly the frames, and leave the others and the order alone`() {
        let (m, first, second) = model(), before = m.document
        #expect(!m.canUndo && !m.canRedo && m.undo() == nil && m.redo() == nil)
        let moved = frames[0].offsetBy(dx: 200, dy: 100)
        let change = m.apply([first: moved, second: frames[1]], as: .move)
        #expect(change?.kind == .move && change?.before == [first: frames[0]] && change?.after == [first: moved])
        let resized = CGRect(x: 300, y: 300, width: 600, height: 400)
        #expect(m.apply([first: resized], as: .resize) != nil)

        let undone = m.undo()
        #expect(undone?.kind == .resize && undone?.before == [first: resized] && undone?.after == [first: moved])
        #expect(m.undo()?.after == [first: frames[0]])
        #expect(m.document == before && !m.canUndo)
        #expect(m.redo()?.after == [first: moved])
        #expect(m.document.nodes.map(\.frame) == [moved, frames[1]])

        #expect(m.canRedo)
        #expect(m.apply([second: moved], as: .move) != nil)
        #expect(!m.canRedo && m.redo() == nil)
    }

    @Test func `what changes nothing, is unknown or does not fit the file is not a step`() {
        let (m, first, _) = model(), before = m.document
        #expect(m.apply([first: frames[0]], as: .move) == nil)
        #expect(m.apply([first: .zero, UUID(): frames[0]], as: .move) == nil)
        for bad in [
            CGRect(x: CGFloat.nan, y: 0, width: 10, height: 10), CGRect(x: 1_000_001, y: 0, width: 10, height: 10),
            CGRect(x: 0, y: 0, width: 0, height: 10), CGRect(x: 0, y: 0, width: 10, height: 100_001),
        ] { #expect(m.apply([first: bad], as: .resize) == nil) }
        #expect(m.document == before && !m.canUndo)
    }

    @Test func `only the last 100 changes can be undone`() {
        let (m, first, _) = model()
        for i in 1...101 { #expect(m.apply([first: frames[0].offsetBy(dx: CGFloat(i), dy: 0)], as: .move) != nil) }
        var steps = 0
        while m.undo() != nil { steps += 1 }
        #expect(steps == 100)
        #expect(m.document.nodes[0].frame == frames[0].offsetBy(dx: 1, dy: 0))
    }

    @Test func `a closed terminal leaves the history, and the change before it is next`() {
        let (m, first, second) = model()
        _ = m.apply([first: frames[0].offsetBy(dx: 10, dy: 0)], as: .move)
        _ = m.apply([first: frames[0], second: frames[0]], as: .move)
        _ = m.apply([second: frames[1]], as: .move)
        _ = m.undo()
        m.remove(second)
        #expect(!m.canRedo)
        #expect(m.undo()?.after == [first: frames[0].offsetBy(dx: 10, dy: 0)])
        #expect(m.undo()?.after == [first: frames[0]])
        #expect(!m.canUndo && m.document.nodes.map(\.terminal) == [first])

        _ = m.apply([first: frames[1]], as: .move)
        m.load(CanvasDocument(id: UUID()))
        #expect(!m.canUndo)
    }

    /// After the service stops, some terminals may not come back.
    @Test func `a terminal that did not come back leaves the history, and undoing brings none`() {
        let (m, first, second) = model()
        _ = m.apply([first: frames[0].offsetBy(dx: 10, dy: 0), second: frames[1].offsetBy(dx: 10, dy: 0)], as: .move)
        _ = m.apply([second: frames[1]], as: .move)
        m.reconcile(alive: [(first, frames[0].size)], visibleArea: CGRect(x: 0, y: 0, width: 1120, height: 780))
        #expect(m.undo()?.after == [first: frames[0]])
        #expect(!m.canUndo && m.document.nodes == [CanvasNode(terminal: first, frame: frames[0])])
    }

    @Test func `the camera goes only as far as it takes to show a frame`() {
        let area = CGRect(x: 0, y: 62, width: 1120, height: 718)
        func revealing(_ frame: CGRect, scale: CGFloat = 1) -> Camera { Camera(scale: scale).revealing(frame, in: area) }
        #expect(revealing(CGRect(x: 100, y: 200, width: 400, height: 300)) == Camera())
        #expect(revealing(CGRect(x: 1000, y: 200, width: 400, height: 300)).origin == CGPoint(x: 280, y: 0))
        #expect(revealing(CGRect(x: -50, y: 900, width: 400, height: 300)).origin == CGPoint(x: -50, y: 420))
        #expect(revealing(CGRect(x: 500, y: 500, width: 3000, height: 2000)).origin == CGPoint(x: 500, y: 438))
        let far = revealing(CGRect(x: 4000, y: 200, width: 400, height: 300), scale: 0.5)
        #expect(far.scale == 0.5 && far.origin == CGPoint(x: 2160, y: 0))
    }
}
