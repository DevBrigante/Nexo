import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

private let screen = CGRect(x: 0, y: 0, width: 1120, height: 780)

private func terminalRect(_ x: CGFloat, _ y: CGFloat) -> CGRect {
    CGRect(origin: CGPoint(x: x, y: y), size: CanvasMetrics.newTerminal)
}

@MainActor
private func model(_ frames: [CGRect] = []) -> CanvasModel {
    CanvasModel(document: CanvasDocument(id: UUID(), nodes: frames.map { CanvasNode(terminal: UUID(), frame: $0) }))
}

@MainActor
@Suite struct CanvasModelTests {
    @Test(arguments: [
        (CGPoint(x: 560, y: 300), CGPoint(x: 290, y: 283)),
        (CGPoint(x: 30, y: 770), CGPoint(x: 0, y: 438)),
        (CGPoint(x: 560, y: 65), CGPoint(x: 290, y: 62)),
    ])
    func newTerminalFollowsThePointer(pointer: CGPoint, origin: CGPoint) {
        #expect(CanvasModel.newTerminalFrame(pointer: pointer, visibleArea: screen) == terminalRect(origin.x, origin.y))
    }

    @Test func smallAreaFavorsTheTopLeftCorner() {
        let area = CGRect(x: 10, y: 0, width: 300, height: 200)
        let frame = CanvasModel.newTerminalFrame(pointer: CGPoint(x: 200, y: 150), visibleArea: area)
        #expect(frame == terminalRect(10, 62))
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
        let noChange = m.reconcile(alive: ids.reversed(), visibleArea: screen)
        #expect(!noChange)
        let changed = m.reconcile(alive: [ids[1]], visibleArea: screen)
        #expect(changed)
        #expect(m.document.nodes == [CanvasNode(terminal: ids[1], frame: terminalRect(560, 62))])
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
        #expect(CanvasModel.freeSpot(among: [terminalRect(0, 62)], visibleArea: area) == terminalRect(560, 62))
    }

    @Test func noGapWhenOnlyThatFits() {
        let area = CGRect(x: 0, y: 0, width: 1090, height: 500)
        #expect(CanvasModel.freeSpot(among: [terminalRect(0, 62)], visibleArea: area) == terminalRect(540, 62))
    }

    @Test func onlyTheFooterGoesPastTheBottomEdge() {
        let frame = CanvasModel.freeSpot(among: [terminalRect(100, 100)], visibleArea: screen)
        let overlap = frame.intersection(terminalRect(100, 100))
        #expect(overlap.isEmpty)
        #expect(frame.minY == 442)
        #expect(frame.minX >= 0 && frame.maxX <= screen.maxX)
        #expect(frame.maxY <= screen.maxY + CanvasMetrics.footer)
    }

    @Test func severalNewOnesDoNotOverlapWhileThereIsRoom() {
        let m = model()
        let area = CGRect(x: 0, y: 0, width: 1200, height: 900)
        m.reconcile(alive: (0..<4).map { _ in UUID() }, visibleArea: area)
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
        m.reconcile(alive: m.document.nodes.map(\.terminal) + (0..<4).map { _ in UUID() }, visibleArea: area)
        // Three positions fit (up to y 102); the fourth one uses the start again.
        #expect(m.document.nodes.dropFirst().map(\.frame) == [
            terminalRect(20, 62), terminalRect(40, 82), terminalRect(60, 102), terminalRect(20, 62),
        ])
    }
}
