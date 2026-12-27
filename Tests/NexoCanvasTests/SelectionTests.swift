import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

@MainActor
private func model(_ frames: [CGRect], _ camera: Camera = Camera()) -> (CanvasModel, [UUID]) {
    let nodes = frames.map { CanvasNode(terminal: UUID(), frame: $0) }
    let model = CanvasModel(document: CanvasDocument(id: UUID(), nodes: nodes))
    model.setCamera(camera, viewport: window)
    return (model, nodes.map(\.terminal))
}

private let window = CGSize(width: 1120, height: 780)

private extension CanvasModel {
    func frames(_ terminals: [UUID]) -> [CGRect] {
        terminals.compactMap { terminal in document.nodes.first { $0.terminal == terminal }?.frame }
    }
}

@MainActor
@Suite struct SelectionInTheModelTests {
    private let frames = (0..<3).map { CGRect(x: CGFloat($0) * 600, y: 0, width: 540, height: 342) }

    @Test func `it has only open terminals, and changes nothing in the file`() {
        let (m, ids) = model(frames), before = m.document
        m.select([ids[0], ids[2], UUID()])
        #expect(m.selection == [ids[0], ids[2]] && m.document == before && !m.canUndo)
        m.remove(ids[0])
        #expect(m.selection == [ids[2]])
        m.load(before)
        #expect(m.selection.isEmpty)
        m.select(Set(ids))
        m.reconcile(alive: [(ids[1], frames[1].size)], visibleArea: CGRect(origin: .zero, size: window))
        #expect(m.selection == [ids[1]])
        m.load(CanvasDocument(id: UUID()))
        #expect(m.selection.isEmpty)
    }

    @Test func `the group comes to the front in the order it had`() {
        let (m, ids) = model(frames + [CGRect(x: 0, y: 600, width: 540, height: 342)])
        let changed = m.bringToFront([ids[2], ids[0]]), again = m.bringToFront([ids[0], ids[2]])
        #expect(changed && !again)
        #expect(m.document.nodes.map(\.terminal) == [ids[1], ids[3], ids[0], ids[2]])
    }
}

@MainActor
@Suite struct ArrangementTests {
    private let frames = [
        CGRect(x: 100, y: 300, width: 400, height: 300), CGRect(x: 600, y: 200, width: 340, height: 250),
        CGRect(x: 1200, y: 400, width: 500, height: 300),
    ]

    @Test func `aligning and distributing move only what they have to, one step each`() {
        let (m, ids) = model(frames)
        #expect(m.arrange(.alignTop) == nil && m.arrange(.distribute) == nil)
        m.select(Set(ids))
        #expect(m.arrange(.alignTop)?.kind == .align)
        #expect(m.frames(ids).map(\.origin) == [100, 600, 1200].map { CGPoint(x: $0, y: 200) })
        #expect(m.arrange(.alignTop) == nil)
        let change = m.arrange(.distribute)
        #expect(change?.kind == .distribute && change.map { Array($0.after.keys) } == [ids[1]])
        #expect(m.frames(ids).map(\.minX) == [100, 680, 1200])
        #expect(m.arrange(.distribute) == nil)
        #expect(m.frames(ids).map(\.size) == frames.map(\.size) && m.selection == Set(ids))
        #expect(m.undo()?.kind == .distribute && m.undo()?.kind == .align && !m.canUndo)
        #expect(m.frames(ids) == frames)
    }

    @Test func `overlapping terminals get even negative gaps`() {
        let widths: [CGFloat] = [400, 340, 500]
        let (m, ids) = model(zip([100, 150, 300] as [CGFloat], widths).map { CGRect(x: $0, y: 200, width: $1, height: 300) })
        m.select(Set(ids))
        _ = m.arrange(.distribute)
        #expect(m.frames(ids).map(\.minX) == [100, 230, 300])
    }

    @Test func `it goes along the side where the middles are farther apart, across when they are the same`() {
        // The middles: 250, 260 and 270 across, and 100, 250 and 900 down.
        let (m, ids) = model([
            CGRect(x: 50, y: 0, width: 400, height: 200), CGRect(x: 60, y: 150, width: 400, height: 200),
            CGRect(x: 70, y: 800, width: 400, height: 200),
        ])
        m.select(Set(ids))
        _ = m.arrange(.distribute)
        #expect(m.frames(ids).map(\.origin) == [CGPoint(x: 50, y: 0), CGPoint(x: 60, y: 400), CGPoint(x: 70, y: 800)])

        let (tied, tiedIDs) = model([
            CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 150, y: 150, width: 100, height: 100),
            CGRect(x: 400, y: 400, width: 100, height: 100),
        ])
        tied.select(Set(tiedIDs))
        _ = tied.arrange(.distribute)
        #expect(tied.frames(tiedIDs)[1].origin == CGPoint(x: 200, y: 150))
    }

    @Test(arguments: [0, 0.4]) func `no gap is more than a point away from another`(fraction: CGFloat) {
        for count in 4...7 {
            for spare in 0..<count {
                let frames = (0..<count).map { i in
                    CGRect(x: i == count - 1 ? CGFloat(count * 400 + spare) + fraction : CGFloat(i) * 390, y: 0, width: 340 + fraction, height: 200)
                }
                let (m, ids) = model(frames)
                m.select(Set(ids))
                _ = m.arrange(.distribute)
                let placed = m.frames(ids), gaps = zip(placed, placed.dropFirst()).map { $1.minX - $0.maxX }
                #expect(placed.first == frames.first && placed.last == frames.last)
                #expect((gaps.max() ?? 0) - (gaps.min() ?? 0) <= 1.000_001, "\(gaps)")
            }
        }
    }
}

@Suite struct LassoTests {
    @Test func `it takes what it touches, in any direction, and up to 4 points is a click`() {
        let frame = CGRect(x: 100, y: 200, width: 400, height: 300)
        func touches(from start: CGPoint, to end: CGPoint) -> Bool {
            var lasso = Lasso(from: start, slack: 4)
            lasso.move(to: end)
            return lasso.touches(frame)
        }
        #expect(touches(from: CGPoint(x: 50, y: 150), to: CGPoint(x: 101, y: 201)))
        #expect(touches(from: CGPoint(x: 600, y: 600), to: CGPoint(x: 499, y: 499)))
        // Only the edge, one with no height, and all of it inside.
        #expect(touches(from: CGPoint(x: 50, y: 150), to: CGPoint(x: 100, y: 200)))
        #expect(touches(from: CGPoint(x: 50, y: 300), to: CGPoint(x: 150, y: 300)))
        #expect(touches(from: CGPoint(x: 200, y: 300), to: CGPoint(x: 220, y: 320)))
        #expect(!touches(from: CGPoint(x: 50, y: 150), to: CGPoint(x: 99, y: 400)))
        #expect(!touches(from: CGPoint(x: 98, y: 300), to: CGPoint(x: 102, y: 300)))

        var lasso = Lasso(from: .zero, slack: 4)
        lasso.move(to: CGPoint(x: 0, y: 4))
        #expect(lasso.area == nil)
        lasso.move(to: CGPoint(x: -30, y: 40))
        #expect(lasso.area == CGRect(x: -30, y: 0, width: 30, height: 40))
        lasso.move(to: .zero)
        #expect(lasso.area == .zero)
    }
}

@MainActor
@Suite struct NavigationTests {
    /// The last one is in front, and only in part in view.
    private let frames = [
        CGRect(x: 100, y: 200, width: 400, height: 300), CGRect(x: 700, y: 510, width: 400, height: 300),
        CGRect(x: 1000, y: 200, width: 400, height: 300),
    ]

    @Test func `an arrow goes to the nearest that way, and being off to the side counts twice`() {
        let (m, ids) = model(frames), (a, b, c) = (ids[0], ids[1], ids[2])
        func neighbor(_ terminal: UUID?, _ direction: Direction) -> UUID? { m.neighbor(of: terminal, to: direction, viewport: window) }
        // To C it is 900, and to B, 600 + 2 × 310.
        #expect(neighbor(a, .right) == c)
        #expect(neighbor(a, .up) == nil && neighbor(a, .left) == nil)
        #expect(neighbor(a, .down) == b && neighbor(b, .left) == a)
        // From B to C it is 310 + 2 × 300, and to A, 310 + 2 × 600.
        #expect(neighbor(b, .up) == c && neighbor(c, .down) == b)
        for direction in Direction.allCases { #expect(neighbor(nil, direction) == c) }
    }

    @Test func `Tab goes by the top and then by the left, around, and reaches all`() {
        let (m, ids) = model(frames), (a, b, c) = (ids[0], ids[1], ids[2])
        func next(_ terminal: UUID?, forward: Bool = true) -> UUID? { m.next(after: terminal, forward: forward, viewport: window) }
        #expect([a, c, b].map { next($0) } == [c, b, a])
        #expect([a, c, b].map { next($0, forward: false) } == [b, a, c])

        // In the same place, and each one comes to the front when picked.
        let (stacked, stack) = model([CGRect](repeating: frames[0], count: 4))
        var reached: Set<UUID> = [], current: UUID?
        for _ in stack {
            current = stacked.next(after: current, forward: true, viewport: window)
            if let current {
                reached.insert(current)
                stacked.bringToFront(current)
            }
        }
        #expect(reached == Set(stack))
    }

    @Test func `with none picked, it starts at the one in front in view, or in front of all`() {
        let (m, ids) = model(frames, Camera(origin: CGPoint(x: -500, y: 0)))
        #expect(m.next(after: nil, forward: false, viewport: window) == ids[0])
        m.setCamera(Camera(origin: CGPoint(x: 9000, y: 0)), viewport: window)
        #expect(m.next(after: nil, forward: true, viewport: window) == ids[2])
        #expect(m.neighbor(of: UUID(), to: .left, viewport: window) == ids[2])
        m.load(CanvasDocument(id: UUID()))
        #expect(m.next(after: nil, forward: true, viewport: window) == nil)
        #expect(m.neighbor(of: nil, to: .up, viewport: window) == nil)
    }
}
