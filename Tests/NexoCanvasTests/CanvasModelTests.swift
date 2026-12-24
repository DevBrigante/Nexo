import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

private let screen = CGRect(x: 0, y: 0, width: 1120, height: 780)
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
        var drawing = AreaDrawing(from: CGPoint(x: 500, y: 400))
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
            var drawing = AreaDrawing(from: start)
            drawing.move(to: end, visibleArea: screen)
            #expect(drawing.area == preview)
            #expect(drawing.finalArea(minimum: min, visibleArea: screen) == final)
        }
    }

    @Test func outOfViewIsShownWithItsOwnSize() {
        let small = CGRect(x: 1400, y: 900, width: 120, height: 110), large = CGRect(x: 1400, y: 900, width: 900, height: 500)
        for frame in [small, large] {
            let shown = model([frame]).framesInView(screen)
            #expect(shown.map(\.size) == [frame.size])
            #expect(shown.allSatisfy(screen.contains))
        }
    }

    @Test func addDoesNotDuplicate() {
        let m = model()
        let terminal = UUID()
        m.add(terminal, at: terminalRect(0, 62))
        m.add(terminal, at: terminalRect(100, 100))
        #expect(m.document.nodes == [CanvasNode(terminal: terminal, frame: terminalRect(0, 62))])
    }

    @Test func drawingOrderRemovalAndClearing() {
        let m = model([terminalRect(0, 62), terminalRect(20, 82), terminalRect(40, 102)])
        let ids = m.document.nodes.map(\.terminal)
        let alreadyInFront = m.bringToFront(ids[2])
        let unknown = m.bringToFront(UUID())
        let changed = m.bringToFront(ids[0])
        #expect(!alreadyInFront && !unknown && changed)
        #expect(m.document.nodes.map(\.terminal) == [ids[1], ids[2], ids[0]])
        let removed = m.remove(ids[2])
        let removedAgain = m.remove(ids[2])
        #expect(removed && !removedAgain)
        #expect(m.document.nodes.map(\.terminal) == [ids[1], ids[0]])
        m.removeAll()
        #expect(m.document.nodes.isEmpty)
    }

    @Test func reconcileRemovesTheDeadAndKeepsTheLiving() {
        let m = model([terminalRect(0, 62), terminalRect(560, 62)])
        let ids = m.document.nodes.map(\.terminal)
        let noChange = m.reconcile(alive: ids.reversed().map { ($0, defaultSize) }, visibleArea: screen)
        #expect(!noChange)
        let changed = m.reconcile(alive: [(ids[1], defaultSize)], visibleArea: screen)
        #expect(changed)
        #expect(m.document.nodes == [CanvasNode(terminal: ids[1], frame: terminalRect(560, 62))])
    }

    @Test func reconcileUsesEachTerminalsOwnSizeWhenUnsaved() {
        let m = model()
        let big = UUID(), small = UUID()
        let bigSize = CGSize(width: 900, height: 500), smallSize = CGSize(width: 120, height: 110)
        #expect(m.reconcile(alive: [(big, bigSize), (small, smallSize)], visibleArea: screen))
        #expect(m.document.nodes.map(\.frame.size) == [bigSize, smallSize])
    }

    @Test func outOfViewIsShownInViewWithoutChangingTheDocument() {
        let m = model([terminalRect(1400, 900), terminalRect(100, 100), terminalRect(1500, 950), terminalRect(290, 464)])
        let before = m.document
        let shown = m.framesInView(screen)
        #expect(m.document == before)
        // With only the footer out, it stays.
        #expect(shown[1] == terminalRect(100, 100) && shown[3] == terminalRect(290, 464))
        #expect(screen.contains(shown[0]) && screen.contains(shown[2]) && Set(shown.map(\.minX)).count == 4)
        #expect(m.framesInView(CGRect(x: 0, y: 0, width: 2100, height: 1300)) == before.nodes.map(\.frame))
    }

    @Test func movedIntoViewStaysPutUntilItsOwnPlaceShows() {
        let m = model([terminalRect(1400, 900), terminalRect(100, 100)])
        let ids = m.document.nodes.map(\.terminal)
        let current = [ids[0]: terminalRect(300, 200), ids[1]: terminalRect(100, 100)]
        #expect(m.framesInView(screen, showing: current) == [terminalRect(300, 200), terminalRect(100, 100)])
        let narrow = m.framesInView(CGRect(x: 0, y: 0, width: 700, height: 780), showing: current)
        #expect(narrow[0].maxX <= 700 && narrow[1] == terminalRect(100, 100))
        let large = CGRect(x: 0, y: 0, width: 2100, height: 1300)
        #expect(m.framesInView(large, showing: current) == m.document.nodes.map(\.frame))
    }

    @Test func freeSpotLeavesAGap() {
        let area = CGRect(x: 0, y: 0, width: 1200, height: 800)
        #expect(CanvasModel.freeSpot(of: defaultSize, among: [terminalRect(0, 62)], visibleArea: area) == terminalRect(560, 62))
    }

    @Test func noGapWhenOnlyThatFits() {
        let area = CGRect(x: 0, y: 0, width: 1090, height: 500)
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
        let area = CGRect(x: 0, y: 0, width: 1200, height: 900)
        m.reconcile(alive: (0..<4).map { _ in (UUID(), defaultSize) }, visibleArea: area)
        let frames = m.document.nodes.map(\.frame)
        #expect(frames.count == 4)
        for (i, a) in frames.enumerated() {
            #expect(area.contains(a) && a.minY >= CanvasMetrics.topInset)
            for b in frames.dropFirst(i + 1) {
                #expect(a.intersection(b).isEmpty)
            }
        }
    }

    @Test func withoutRoomFallsIntoTheCascadeSkippingTaken() {
        let area = CGRect(x: 0, y: 0, width: 600, height: 450)
        let m = model([terminalRect(0, 62)])
        let alive = m.document.nodes.map { ($0.terminal, defaultSize) } + (0..<4).map { _ in (UUID(), defaultSize) }
        m.reconcile(alive: alive, visibleArea: area)
        // Three positions fit (up to y 102); the fourth one uses the start again.
        #expect(m.document.nodes.dropFirst().map(\.frame) == [
            terminalRect(20, 62), terminalRect(40, 82), terminalRect(60, 102), terminalRect(20, 62),
        ])
    }
}
