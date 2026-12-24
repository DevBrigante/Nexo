import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

/// Of the default window, below the strip at the top.
private let screen = CGRect(x: 0, y: 62, width: 1120, height: 718)

private func terminalRect(_ x: CGFloat, _ y: CGFloat) -> CGRect {
    CGRect(origin: CGPoint(x: x, y: y), size: CanvasMetrics.newTerminal)
}

@MainActor
private func model(_ frames: [CGRect] = []) -> CanvasModel {
    CanvasModel(document: CanvasDocument(id: UUID(), nodes: frames.map { CanvasNode(terminal: UUID(), frame: $0) }))
}

@MainActor
@Suite struct CanvasModelTests {
    @Test func areaGoesFromThePressToThePointer() {
        var drawing = AreaDrawing(from: CGPoint(x: 500, y: 400), minimum: CanvasMetrics.minTerminal, slack: 4)
        func area(_ x: CGFloat, _ y: CGFloat) -> CGRect? {
            drawing.move(to: CGPoint(x: x, y: y), visibleArea: screen)
            return drawing.area
        }
        #expect(area(504, 400) == nil && area(497, 402) == nil)
        #expect(area(900, 700) == CGRect(x: 500, y: 400, width: 400, height: 300))
        #expect(area(100, 100) == CGRect(x: 100, y: 100, width: 400, height: 300))
        // Back to the start, it is still a drawing.
        #expect(area(500, 400) == CGRect(x: 500, y: 400, width: 339, height: 199))
        #expect(area(499, 399) == CGRect(x: 161, y: 201, width: 339, height: 199))
        #expect(area(-50, 5000) == CGRect(x: 0, y: 400, width: 500, height: 380))
    }

    @Test func areaStaysInViewAndBelowTheToolbar() {
        for (start, end, area) in [
            (CGPoint(x: 1100, y: 770), CGPoint(x: 1110, y: 779), CGRect(x: 781, y: 581, width: 339, height: 199)),
            (CGPoint(x: 10, y: 70), CGPoint(x: 0, y: 60), CGRect(x: 0, y: 62, width: 339, height: 199)),
            (CGPoint(x: 100, y: 10), CGPoint(x: 600, y: 500), CGRect(x: 100, y: 62, width: 500, height: 438)),
        ] {
            var drawing = AreaDrawing(from: start, minimum: CanvasMetrics.minTerminal, slack: 4)
            drawing.move(to: end, visibleArea: screen)
            #expect(drawing.area == area)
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
        let noChange = m.reconcile(alive: ids.reversed(), visibleArea: screen)
        #expect(!noChange)
        let changed = m.reconcile(alive: [ids[1]], visibleArea: screen)
        #expect(changed)
        #expect(m.document.nodes == [CanvasNode(terminal: ids[1], frame: terminalRect(560, 62))])
    }

    @Test func freeSpotLeavesAGap() {
        let area = CGRect(x: 0, y: 62, width: 1200, height: 738)
        #expect(CanvasModel.freeSpot(among: [terminalRect(0, 62)], visibleArea: area) == terminalRect(560, 62))
    }

    @Test func noGapWhenOnlyThatFits() {
        let area = CGRect(x: 0, y: 62, width: 1090, height: 438)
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
        let area = CGRect(x: 0, y: 62, width: 1200, height: 838)
        m.reconcile(alive: (0..<4).map { _ in UUID() }, visibleArea: area)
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
        m.reconcile(alive: m.document.nodes.map(\.terminal) + (0..<4).map { _ in UUID() }, visibleArea: area)
        // Three positions fit (up to y 102); the fourth one uses the start again.
        #expect(m.document.nodes.dropFirst().map(\.frame) == [
            terminalRect(20, 62), terminalRect(40, 82), terminalRect(60, 102), terminalRect(20, 62),
        ])
    }
}
