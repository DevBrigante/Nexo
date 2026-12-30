import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

/// Of the default window, below the strip at the top.
private let screen = CGRect(x: 0, y: 62, width: 1120, height: 718)
private let defaultSize = CGSize(width: 540, height: 342)

private func terminalRect(_ x: CGFloat, _ y: CGFloat) -> CGRect {
    CGRect(origin: CGPoint(x: x, y: y), size: defaultSize)
}

@MainActor
private func model(_ frames: [CGRect] = []) -> CanvasModel {
    CanvasModel(document: CanvasDocument(id: UUID(), nodes: frames.map { CanvasNode(terminal: UUID(), frame: $0) }))
}

@MainActor
@Suite struct CanvasModelTests {
    @Test func previewMatchesExactStrokeWithoutJumpingToAMinimum() {
        var drawing = AreaDrawing(from: CGPoint(x: 500, y: 400), slack: 4)
        func area(_ x: CGFloat, _ y: CGFloat) -> CGRect? {
            drawing.move(to: CGPoint(x: x, y: y), visibleArea: screen)
            return drawing.area
        }
        #expect(area(504, 400) == nil && area(497, 402) == nil)
        #expect(drawing.finalArea(minimum: CanvasElement.terminal.minimumSize, visibleArea: screen) == nil)
        #expect(area(505, 400) == CGRect(x: 500, y: 400, width: 5, height: 0))
        #expect(area(900, 700) == CGRect(x: 500, y: 400, width: 400, height: 300))
        #expect(area(100, 100) == CGRect(x: 100, y: 100, width: 400, height: 300))
        // Back to the start, it is still a drawing; an axis with no offset grows right/down.
        #expect(area(500, 400) == CGRect(x: 500, y: 400, width: 0, height: 0))
        #expect(drawing.finalArea(minimum: CanvasElement.terminal.minimumSize, visibleArea: screen) == CGRect(x: 500, y: 400, width: 120, height: 110))
        #expect(area(499, 399) == CGRect(x: 499, y: 399, width: 1, height: 1))
        #expect(drawing.finalArea(minimum: CanvasElement.terminal.minimumSize, visibleArea: screen) == CGRect(x: 380, y: 290, width: 120, height: 110))
        #expect(area(-50, 5000) == CGRect(x: 0, y: 400, width: 500, height: 380))
    }

    @Test func `an element comes back where it was, between the same ones`() throws {
        let model = model([terminalRect(0, 0), terminalRect(600, 0), terminalRect(0, 400)])
        let before = model.document.nodes
        for node in before {
            let place = try #require(model.place(of: node.id))
            model.remove(node.id)
            #expect(model.place(of: node.id) == nil)
            model.restore(place.node, above: place.below)
            #expect(model.document.nodes == before)
            // Twice is the same as once.
            model.restore(place.node, above: nil)
            #expect(model.document.nodes == before)
        }
        // The one it was in front of is gone too, and it goes behind.
        let last = try #require(model.place(of: before[2].id))
        model.remove(before[2].id)
        model.remove(before[1].id)
        model.restore(last.node, above: last.below)
        #expect(model.document.nodes == [before[2], before[0]])
    }

    @Test func `elements without a place get one each, over nothing`() {
        let model = model([terminalRect(0, 0), terminalRect(600, 300)])
        let places = model.placesForLost(
            7, size: CGSize(width: 200, height: 150), gap: 20, inRow: 3, visibleArea: screen
        )
        #expect(places.count == 7 && places.allSatisfy { $0.size == CGSize(width: 200, height: 150) })
        for (i, place) in places.enumerated() {
            #expect(!places[(i + 1)...].contains { $0.intersects(place) })
            #expect(!model.document.nodes.contains { $0.frame.intersects(place) })
        }
        #expect(model.placesForLost(0, size: defaultSize, gap: 20, inRow: 3, visibleArea: screen).isEmpty)
    }

    @Test func finalAreaAppliesMinimumOnlyOnReleaseAndStaysInView() {
        let min = CanvasElement.terminal.minimumSize
        #expect(min == CGSize(width: 120, height: 110))
        for (start, end, preview, final) in [
            (CGPoint(x: 600, y: 400), CGPoint(x: 760, y: 520), CGRect(x: 600, y: 400, width: 160, height: 120), CGRect(x: 600, y: 400, width: 160, height: 120)),
            (CGPoint(x: 100, y: 100), CGPoint(x: 230, y: 700), CGRect(x: 100, y: 100, width: 130, height: 600), CGRect(x: 100, y: 100, width: 130, height: 600)),
            (CGPoint(x: 100, y: 200), CGPoint(x: 900, y: 315), CGRect(x: 100, y: 200, width: 800, height: 115), CGRect(x: 100, y: 200, width: 800, height: 115)),
            (CGPoint(x: 10, y: 70), CGPoint(x: 1110, y: 770), CGRect(x: 10, y: 70, width: 1100, height: 700), CGRect(x: 10, y: 70, width: 1100, height: 700)),
            (CGPoint(x: 600, y: 400), CGPoint(x: 610, y: 410), CGRect(x: 600, y: 400, width: 10, height: 10), CGRect(x: 600, y: 400, width: 120, height: 110)),
            (CGPoint(x: 600, y: 400), CGPoint(x: 590, y: 390), CGRect(x: 590, y: 390, width: 10, height: 10), CGRect(x: 480, y: 290, width: 120, height: 110)),
            (CGPoint(x: 600, y: 400), CGPoint(x: 900, y: 430), CGRect(x: 600, y: 400, width: 300, height: 30), CGRect(x: 600, y: 400, width: 300, height: 110)),
            (CGPoint(x: 900, y: 700), CGPoint(x: 1300, y: 900), CGRect(x: 900, y: 700, width: 220, height: 80), CGRect(x: 900, y: 670, width: 220, height: 110)),
            (CGPoint(x: 1100, y: 770), CGPoint(x: 1110, y: 779), CGRect(x: 1100, y: 770, width: 10, height: 9), CGRect(x: 1000, y: 670, width: 120, height: 110)),
            (CGPoint(x: 10, y: 70), CGPoint(x: 0, y: 60), CGRect(x: 0, y: 62, width: 10, height: 8), CGRect(x: 0, y: 62, width: 120, height: 110)),
            (CGPoint(x: 100, y: 10), CGPoint(x: 600, y: 500), CGRect(x: 100, y: 62, width: 500, height: 438), CGRect(x: 100, y: 62, width: 500, height: 438)),
        ] {
            var drawing = AreaDrawing(from: start, slack: 4)
            drawing.move(to: end, visibleArea: screen)
            #expect(drawing.area == preview)
            #expect(drawing.finalArea(minimum: min, visibleArea: screen) == final)
        }
    }

    @Test func protectedPlacesSurviveChangesToOtherTerminalsAndTheirWorktree() throws {
        let area = CanvasArea(folder: "/tmp/topic", branch: "topic", frame: screen)
        let kept = CanvasNode(terminal: UUID(), frame: screen, area: area.id)
        let canvas = CanvasModel(document: CanvasDocument(id: UUID(), nodes: [kept], areas: [area]))
        let fresh = UUID(), drawn = UUID(), stroke = terminalRect(30, 90)
        canvas.reconcile(alive: [(fresh, defaultSize)], visibleArea: screen, settingAside: [kept.id])
        let placed = try #require(canvas.document.nodes.first)
        #expect(!placed.frame.intersects(kept.frame))
        #expect(!canvas.removeArea(area.id))
        #expect(!canvas.remove(kept.id))
        canvas.add(drawn, at: stroke)
        #expect(canvas.apply([fresh: terminalRect(300, 300)], as: .move) != nil)
        #expect(canvas.remove(fresh))
        #expect(canvas.savedDocument.areas == [area])
        #expect(canvas.savedDocument.nodes == [kept, CanvasNode(terminal: drawn, frame: stroke)])
        canvas.reconcile(alive: [(drawn, defaultSize), (kept.id, defaultSize)], visibleArea: screen)
        #expect(canvas.document.nodes == [kept, CanvasNode(terminal: drawn, frame: stroke)])
    }

    @Test func addDoesNotDuplicate() {
        let m = model()
        let terminal = UUID()
        m.add(terminal, at: terminalRect(0, 62))
        m.add(terminal, at: terminalRect(100, 100))
        #expect(m.document.nodes == [CanvasNode(terminal: terminal, frame: terminalRect(0, 62))])
    }

    @Test func drawingOrderAndRemoval() {
        let m = model([terminalRect(0, 62), terminalRect(20, 82), terminalRect(40, 102)])
        let ids = m.document.nodes.map(\.id)
        let alreadyInFront = m.bringToFront(ids[2])
        let unknown = m.bringToFront(UUID())
        let changed = m.bringToFront(ids[0])
        #expect(!alreadyInFront && !unknown && changed)
        #expect(m.document.nodes.map(\.id) == [ids[1], ids[2], ids[0]])
        let removed = m.remove(ids[2])
        let removedAgain = m.remove(ids[2])
        #expect(removed && !removedAgain)
        #expect(m.document.nodes.map(\.id) == [ids[1], ids[0]])
    }

    @Test func reconcileRemovesTheDeadAndKeepsTheLiving() {
        let m = model([terminalRect(0, 62), terminalRect(560, 62)])
        let ids = m.document.nodes.map(\.id)
        let noChange = m.reconcile(alive: ids.reversed().map { ($0, defaultSize) }, visibleArea: screen)
        #expect(!noChange)
        let changed = m.reconcile(alive: [(ids[1], defaultSize)], visibleArea: screen)
        #expect(changed)
        #expect(m.document.nodes == [CanvasNode(terminal: ids[1], frame: terminalRect(560, 62))])
    }

    @Test func placesOfTerminalsThatMayStillComeBackWaitInTheFile() {
        let m = model([terminalRect(0, 62), terminalRect(600, 62)])
        let saved = m.document, ids = saved.nodes.map(\.id), new = UUID()
        let isChanged = m.reconcile(alive: [], visibleArea: screen, keepingPlaces: true)
        #expect(!isChanged && m.document.nodes.isEmpty && m.contentBounds() == nil)
        #expect(m.savedDocument == saved)
        m.add(new, at: terminalRect(20, 500))
        #expect(m.savedDocument.nodes.map(\.id) == ids + [new])

        // The first one is back, and the other did not close either.
        m.reconcile(alive: [(ids[0], defaultSize), (new, defaultSize)], visibleArea: screen, keepingPlaces: true)
        #expect(m.document.nodes.map(\.id) == [ids[0], new] && m.document.nodes[0].frame == terminalRect(0, 62))
        #expect(Set(m.savedDocument.nodes.map(\.id)) == Set(ids + [new]))
        // The service now knows all there is.
        m.reconcile(alive: [(ids[0], defaultSize), (new, defaultSize)], visibleArea: screen)
        #expect(m.savedDocument == m.document && m.document.nodes.map(\.id) == [ids[0], new])
    }

    /// The service only knows of terminals.
    @Test(arguments: [false, true])
    func reconcileLeavesWhatIsNotATerminal(keepingPlaces: Bool) {
        let note = CanvasNode(id: UUID(), kind: .other("note"), frame: terminalRect(600, 62)), terminal = UUID()
        let m = CanvasModel(document: CanvasDocument(id: UUID(), nodes: [
            note, CanvasNode(terminal: terminal, frame: terminalRect(0, 62)),
        ]))
        let isChanged = m.reconcile(alive: [], visibleArea: screen, keepingPlaces: keepingPlaces)
        #expect(isChanged == !keepingPlaces && m.savedDocument.nodes.map(\.id) == (keepingPlaces ? [note.id, terminal] : [note.id]))
        #expect(m.document.nodes == [note] && m.contentBounds() == note.frame)
        // Neither does the end of a terminal, nor the keys that go from one to another.
        let isRemoved = m.remove(note.id)
        #expect(!isRemoved && m.document.nodes == [note])
        #expect(m.next(after: nil, forward: true, viewport: screen.size) == nil)
        m.select([note.id])
        #expect(m.selection.isEmpty)
    }

    @Test func aPlaceThatWaitsGoesAwayWithItsTerminal() {
        let m = model([terminalRect(0, 62), terminalRect(600, 62)])
        let ids = m.document.nodes.map(\.id)
        m.reconcile(alive: [], visibleArea: screen, keepingPlaces: true)
        let removed = m.remove(ids[0]), removedAgain = m.remove(ids[0])
        #expect(removed && !removedAgain)
        #expect(m.savedDocument.nodes == [CanvasNode(terminal: ids[1], frame: terminalRect(600, 62))])
    }

    @Test func whatWaitsKeepsItsPlaceInTheOrder() {
        let m = model((0..<5).map { terminalRect(CGFloat($0) * 20, 62) }), saved = m.document, ids = saved.nodes.map(\.id)
        func reconcile(_ alive: [Int], keepingPlaces: Bool = true) -> Bool {
            m.reconcile(alive: alive.map { (ids[$0], defaultSize) }, visibleArea: screen, keepingPlaces: keepingPlaces)
        }
        var isChanged = reconcile([0, 3])
        #expect(!isChanged && m.savedDocument == saved && m.document.nodes.map(\.id) == [ids[0], ids[3]])
        isChanged = reconcile([0, 1, 3])
        #expect(!isChanged && m.savedDocument == saved && m.document.nodes.map(\.id) == [ids[0], ids[1], ids[3]])

        // One goes away, and those in front of it stay where they were among the others.
        m.remove(ids[1])
        #expect(m.savedDocument.nodes.map(\.id) == [ids[0], ids[2], ids[3], ids[4]])
        m.remove(ids[0])
        m.remove(ids[3])
        #expect(m.savedDocument.nodes.map(\.id) == [ids[2], ids[4]] && m.document.nodes.isEmpty)
        isChanged = reconcile([2, 4], keepingPlaces: false)
        #expect(!isChanged && m.document.nodes.map(\.id) == [ids[2], ids[4]])
    }

    /// As a file from elsewhere may have it. The terminal has to be on the canvas.
    @Test func aLiveTerminalTakesThePlaceOfWhatHasItsId() {
        let id = UUID(), frame = terminalRect(600, 62)
        let m = CanvasModel(document: CanvasDocument(id: UUID(), nodes: [CanvasNode(id: id, kind: .other("note"), frame: frame)]))
        let isChanged = m.reconcile(alive: [(id, defaultSize)], visibleArea: screen)
        #expect(isChanged && m.document.nodes == [CanvasNode(terminal: id, frame: frame)])
    }

    @Test func reconcileUsesEachTerminalsOwnSizeWhenUnsaved() {
        let m = model()
        let big = UUID(), small = UUID()
        let bigSize = CGSize(width: 900, height: 500), smallSize = CGSize(width: 120, height: 110)
        #expect(m.reconcile(alive: [(big, bigSize), (small, smallSize)], visibleArea: screen))
        #expect(m.document.nodes.map(\.frame.size) == [bigSize, smallSize])
    }

    @Test func freeSpotLeavesAGap() {
        let area = CGRect(x: 0, y: 62, width: 1200, height: 738)
        #expect(CanvasModel.freeSpot(of: defaultSize, among: [terminalRect(0, 62)], visibleArea: area) == terminalRect(560, 62))
    }

    @Test func noGapWhenOnlyThatFits() {
        let area = CGRect(x: 0, y: 62, width: 1090, height: 438)
        #expect(CanvasModel.freeSpot(of: defaultSize, among: [terminalRect(0, 62)], visibleArea: area) == terminalRect(540, 62))
    }

    @Test func onlyTheFooterGoesPastTheBottomEdge() {
        let frame = CanvasModel.freeSpot(of: defaultSize, among: [terminalRect(100, 100)], visibleArea: screen)
        let overlap = frame.intersection(terminalRect(100, 100))
        #expect(overlap.isEmpty)
        #expect(frame.minY == 442)
        #expect(frame.minX >= 0 && frame.maxX <= screen.maxX)
        #expect(frame.maxY <= screen.maxY + CanvasMetrics.footer)
    }

    @Test func severalNewOnesDoNotOverlapWhileThereIsRoom() {
        let m = model()
        let area = CGRect(x: 0, y: 62, width: 1200, height: 838)
        m.reconcile(alive: (0..<4).map { _ in (UUID(), defaultSize) }, visibleArea: area)
        let frames = m.document.nodes.map(\.frame)
        #expect(frames.count == 4)
        for (i, a) in frames.enumerated() {
            #expect(area.contains(a))
            for b in frames.dropFirst(i + 1) {
                #expect(a.intersection(b).isEmpty)
            }
        }
    }

    @Test func withoutRoomFallsIntoTheCascadeSkippingTaken() {
        let area = CGRect(x: 0, y: 62, width: 600, height: 388)
        let m = model([terminalRect(0, 62)])
        let alive = m.document.nodes.map { ($0.id, defaultSize) } + (0..<4).map { _ in (UUID(), defaultSize) }
        m.reconcile(alive: alive, visibleArea: area)
        // Three positions fit (up to y 102); the fourth one uses the start again.
        #expect(m.document.nodes.dropFirst().map(\.frame) == [
            terminalRect(20, 62), terminalRect(40, 82), terminalRect(60, 102), terminalRect(20, 62),
        ])
    }
}
