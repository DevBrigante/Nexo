import CoreGraphics
import Foundation
import Testing
@testable import NexoCanvas

private let window = CGSize(width: 1120, height: 780)

private func isClose(_ a: CGFloat, _ b: CGFloat, _ slack: CGFloat = 0.001) -> Bool { abs(a - b) <= slack }

@Suite struct CameraTests {
    @Test(arguments: [0.1, 0.42, 1, 1.55, 3] as [CGFloat])
    func zoomKeepsThePointUnderThePointer(scale: CGFloat) {
        let pointer = CGPoint(x: 600, y: 400)
        let start = Camera(origin: CGPoint(x: -50, y: 30), scale: 0.8)
        // (600, 400) at 80% from (-50, 30).
        let under = CGRect(x: 700, y: 530, width: 0, height: 0)
        for camera in [start.zoomed(to: scale, at: pointer), start.zoomed(by: scale / 0.8, at: pointer)] {
            #expect(isClose(camera.scale, scale))
            #expect(isClose(camera.toView(under).minX, 600) && isClose(camera.toView(under).minY, 400))
        }
    }

    @Test func zoomFromTheOriginTo42() {
        let camera = Camera().zoomed(to: 0.42, at: CGPoint(x: 600, y: 400))
        #expect(isClose(camera.origin.x, -828.6, 0.1) && isClose(camera.origin.y, -552.4, 0.1))
    }

    @Test func scaleStopsAtTheLimitsAndThereNothingMoves() {
        let point = CGPoint(x: 100, y: 100)
        let smallest = Camera().zoomed(by: 0.001, at: point), largest = Camera().zoomed(by: 1000, at: point)
        #expect(smallest.scale == 0.1 && largest.scale == 3)
        let other = CGPoint(x: 900, y: 500)
        #expect(smallest.zoomed(by: 0.8, at: other) == smallest)
        #expect(largest.zoomed(by: 1.25, at: other) == largest)
        // A pinch may ask for less than nothing.
        #expect(Camera().zoomed(by: -1, at: point).scale == 0.1)
    }

    @Test func invalidNumbersNeverStay() {
        let camera = Camera(origin: CGPoint(x: CGFloat.nan, y: CGFloat.infinity), scale: .nan)
        #expect(camera.origin == CGPoint(x: 0, y: 1_000_000) && camera.scale == 1)
    }

    @Test func movementIsInViewPoints() {
        let camera = Camera(origin: CGPoint(x: 10, y: 20), scale: 0.5).panned(by: CGSize(width: 120, height: -80))
        #expect(camera == Camera(origin: CGPoint(x: -230, y: 180), scale: 0.5))
    }

    @Test func convertsThereAndBack() {
        let camera = Camera(origin: CGPoint(x: -50, y: -30), scale: 0.42)
        #expect(camera.toDocument(CGPoint(x: 42, y: 84)) == CGPoint(x: 50, y: 170))
        let rect = CGRect(x: 100, y: 200, width: 540, height: 342)
        let back = camera.toDocument(camera.toView(rect))
        #expect(isClose(back.minX, 100) && isClose(back.minY, 200) && isClose(back.width, 540) && isClose(back.height, 342))
    }

    @Test func fittingCentersAndNeverPassesTheRealSize() {
        let area = CGRect(x: 20, y: 62, width: 1080, height: 656)
        let content = CGRect(x: 100, y: 100, width: 2540, height: 1642)
        let four = Camera.fitting(content, in: area)
        #expect(isClose(four.scale, 0.3995, 0.0001))
        let shown = four.toView(content)
        #expect(isClose(shown.midX, 560) && isClose(shown.midY, 390) && area.insetBy(dx: -0.001, dy: -0.001).contains(shown))
        #expect(Camera.fitting(CGRect(x: 0, y: 0, width: 540, height: 342), in: area).scale == 1)
        #expect(Camera.fitting(CGRect(x: 0, y: 0, width: 20_540, height: 342), in: area).scale == 0.1)
    }

    @Test func alignedMovesLessThanAPixel() {
        let camera = Camera(origin: CGPoint(x: 10.3, y: -7.77), scale: 0.42), aligned = camera.aligned(toPixelsPerPoint: 2)
        for (a, b) in [(camera.origin.x, aligned.origin.x), (camera.origin.y, aligned.origin.y)] {
            #expect(abs(a - b) * 0.42 * 2 <= 0.5)
            #expect(isClose((b * 0.42 * 2).rounded(), b * 0.42 * 2))
        }
    }
}

@MainActor
@Suite struct CameraInTheModelTests {
    private func model(_ frames: [CGRect], _ camera: SavedCamera? = nil) -> CanvasModel {
        CanvasModel(document: CanvasDocument(
            id: UUID(), nodes: frames.map { CanvasNode(terminal: UUID(), frame: $0) }, camera: camera
        ))
    }

    private func terminal(_ x: CGFloat, _ y: CGFloat) -> CGRect { CGRect(x: x, y: y, width: 540, height: 342) }

    @Test func reopensWhereItWasOrShowsAllInASmallerWindow() {
        let saved = SavedCamera(camera: Camera(scale: 0.42), viewport: window)
        let m = model([terminal(100, 100), terminal(2200, 200)], saved)
        #expect(m.reopeningCamera(in: window) == saved.camera)
        let small = m.reopeningCamera(in: CGSize(width: 800, height: 600))
        #expect((small.scale * 100).rounded() == 26)
        #expect(m.camera == saved.camera)
    }

    @Test func whatIsUnderTheRailOrTheHeaderIsNotInView() {
        #expect(CanvasMetrics.desk(in: window) == CGRect(x: 96, y: 72, width: window.width - 112, height: window.height - 88))
        // A narrow one has no rail, and the desk takes its place.
        #expect(CanvasMetrics.desk(in: CGSize(width: 900, height: 480)).minX == 96)
        #expect(CanvasMetrics.desk(in: CGSize(width: 899, height: 480)) == CGRect(x: 12, y: 60, width: 875, height: 408))
        #expect(CanvasMetrics.desk(in: .zero).size == .zero)
        let saved = SavedCamera(camera: Camera(), viewport: window), hidden = CGRect(x: -500, y: 100, width: 590, height: 342)
        let m = model([hidden, terminal(100, 100)], saved)
        #expect(m.reopeningCamera(in: window) == saved.camera)
        #expect(m.neighbor(of: nil, to: .right, viewport: window) == m.document.nodes.last?.id)
        let all = m.cameraShowingAll(in: window)?.toView(hidden.union(terminal(100, 100))) ?? .zero
        #expect(abs(all.minX - 120) < 0.01 && abs(all.maxX - window.width + 40) < 0.01 && all.minY > 96)
    }

    @Test func whatFitsANarrowWindowIsClearOfTheButtonThatCreates() {
        let narrow = CGSize(width: 640, height: 480), wide = terminal(100, 100)
        let shown = model([wide]).cameraShowingAll(in: narrow)?.toView(wide) ?? .zero
        #expect(abs(shown.minX - 84) < 0.01 && abs(shown.maxX - 604) < 0.01 && shown.minY > 84 && shown.maxY < 444)
    }

    /// As beside the sidebar.
    @Test func whatIsBroughtIntoViewGoesToWhereTheDeskIsNotCovered() throws {
        let start: CGFloat = 440, open = CanvasMetrics.desk(in: window, from: start)
        #expect(open == CGRect(x: 440, y: 72, width: 664, height: 692))
        #expect(CanvasMetrics.desk(in: window, from: 20) == CanvasMetrics.desk(in: window))
        #expect(CanvasMetrics.desk(in: window, from: 5000).width == 0)

        let covered = CGRect(x: 110, y: 140, width: 300, height: 200), other = CGRect(x: 800, y: 300, width: 200, height: 200)
        let m = model([covered, other], SavedCamera(camera: Camera(), viewport: window))
        let id = m.document.nodes[0].id
        // All of it is on the desk, and only without what covers it is it in view.
        #expect(m.cameraShowing(terminal: id, in: window) == m.camera && m.cameraShowing(areaIn: covered, in: window) == m.camera)
        for camera in [
            m.cameraShowing(terminal: id, in: window, from: start), m.cameraShowing(areaIn: covered, in: window, from: start),
            try #require(m.cameraShowingAll(in: window, from: start)),
        ] {
            #expect(open.contains(camera.toView(covered)))
        }
        let all = try #require(m.cameraShowingAll(in: window, from: start)).toView(covered.union(other))
        #expect(isClose(all.midX, open.midX) && isClose(all.midY, open.midY))

        // The keyboard starts with one that can be seen.
        let front = model([other, covered], SavedCamera(camera: Camera(), viewport: window)), nodes = front.document.nodes
        #expect(front.neighbor(of: nil, to: .left, viewport: window) == nodes[1].id)
        #expect(front.neighbor(of: nil, to: .left, viewport: window, from: start) == nodes[0].id)
        #expect(front.next(after: nil, forward: true, viewport: window, from: start) == nodes[0].id)
    }

    @Test func aProjectReopensWithItsCameraAlsoWithSomethingOverTheDesk() {
        let start: CGFloat = 440, saved = SavedCamera(camera: Camera(), viewport: window)
        let covered = CGRect(x: 110, y: 100, width: 300, height: 200), far = CGRect(x: 5000, y: 100, width: 300, height: 200)
        #expect(model([covered], saved).reopeningCamera(in: window, from: start) == saved.camera)
        // Without a camera all has to show, and then it is where nothing covers it.
        let shown = model([covered, far]).reopeningCamera(in: window, from: start).toView(covered.union(far))
        #expect(CanvasMetrics.desk(in: window, from: start).contains(shown))
    }

    @Test func aTerminalThatWasOutOfViewDoesNotCount() {
        let saved = SavedCamera(camera: Camera(), viewport: window)
        let m = model([terminal(100, 100), terminal(5000, 5000)], saved)
        #expect(m.reopeningCamera(in: CGSize(width: 800, height: 600)) == saved.camera)
    }

    @Test func withoutACameraEveryTerminalCounts() {
        #expect(model([terminal(100, 100), terminal(700, 100)]).reopeningCamera(in: window) == Camera())
        let far = model([terminal(100, 100), terminal(5000, 5000)]).reopeningCamera(in: window)
        let desk = CanvasMetrics.desk(in: window)
        #expect(far.shows(terminal(100, 100), in: desk) && far.shows(terminal(5000, 5000), in: desk))
        #expect(model([]).reopeningCamera(in: window) == Camera())
        #expect(model([]).cameraShowingAll(in: window) == nil)
    }

    @Test func aNewPlaceIsInWholePoints() {
        let m = model([])
        m.reconcile(alive: [(UUID(), CGSize(width: 540, height: 342))], visibleArea: CGRect(x: 10.4, y: -7.6, width: 900.3, height: 700.3))
        #expect(m.document.nodes.map(\.frame) == [terminal(11, -7)])
    }
}

@Suite struct AreaDrawingInTheDocumentTests {
    private func area(
        _ camera: Camera, from start: CGPoint, to end: CGPoint, visible: CGRect
    ) -> CGRect? {
        var drawing = AreaDrawing(from: camera.toDocument(start), slack: CanvasMetrics.clickSlack / camera.scale)
        drawing.move(to: camera.toDocument(end), visibleArea: camera.toDocument(visible))
        return drawing.finalArea(minimum: CanvasElement.terminal.minimumSize, visibleArea: camera.toDocument(visible))
    }

    @Test func followsTheScale() {
        let camera = Camera(scale: 0.42), visible = CGRect(x: 0, y: 62, width: 1120, height: 718)
        let start = CGPoint(x: 300, y: 300)
        #expect(area(camera, from: start, to: CGPoint(x: 496, y: 434), visible: visible)
            == CGRect(x: 714, y: 714, width: 467, height: 319))
        #expect(area(camera, from: start, to: CGPoint(x: 400, y: 360), visible: visible)
            == CGRect(x: 714, y: 714, width: 238, height: 143))
        // The minimum is of the document, not of the screen.
        #expect(area(camera, from: start, to: CGPoint(x: 340, y: 340), visible: visible)
            == CGRect(x: 714, y: 714, width: 140, height: 130))
        #expect(area(camera, from: start, to: CGPoint(x: 303, y: 300), visible: visible) == nil)
    }

    @Test func aMinimumThatDoesNotFitStartsAtTheVisibleCorner() {
        // Narrower than any window: there, even at 300%, the minimum fits.
        let camera = Camera(scale: 3), visible = CGRect(x: 0, y: 62, width: 330, height: 318)
        let start = CGPoint(x: 300, y: 300)
        #expect(area(camera, from: start, to: CGPoint(x: 320, y: 320), visible: visible)
            == CGRect(x: 0, y: 21, width: 140, height: 130))
        #expect(area(camera, from: start, to: CGPoint(x: 303, y: 300), visible: visible) == nil)
    }
}
