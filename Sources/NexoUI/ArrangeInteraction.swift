import AppKit
import NexoCanvas
import NexoProtocol

/// Has the gesture that moves or resizes a terminal, and what the canvas shows meanwhile. `CanvasView` hands it the events.
///
/// Only the views change during the gesture. The document changes at the release, through `onArrange`.
@MainActor
final class ArrangeInteraction {
    var onArrange: ((ArrangeGesture.Kind, [TerminalID: CGRect]) -> Void)?

    /// Under the bars of the canvas.
    let overlay: ArrangeOverlayView
    /// Over them, so that it can always be read.
    let sizeTag: SizeTagView
    private unowned let canvas: CanvasView
    private var gesture: ArrangeGesture?

    init(canvas: CanvasView) {
        self.canvas = canvas
        overlay = ArrangeOverlayView(theme: canvas.theme)
        sizeTag = SizeTagView(theme: canvas.theme)
        sizeTag.isHidden = true
    }

    func apply(_ theme: Theme) {
        overlay.apply(theme)
        sizeTag.apply(theme)
    }

    // MARK: Target

    /// What a press takes, and how.
    struct Target {
        let frameView: TerminalFrameView
        let kind: ArrangeGesture.Kind
    }

    /// `nil` where a press is not to move or resize. The terminal in front has it, also in the strip around its frame.
    func target(at point: CGPoint) -> Target? {
        guard canvas.canArrange(at: point) else { return nil }
        for frameView in canvas.frameViews.reversed() {
            let area = canvas.shownFrame(of: frameView)
            if let handle = handle(of: area, at: point) { return Target(frameView: frameView, kind: .resize(handle)) }
            guard area.contains(point) else { continue }
            let isHeader = point.y < area.minY + headerHeight
            return isHeader ? Target(frameView: frameView, kind: .move) : nil
        }
        return nil
    }

    private var headerHeight: CGFloat { Metrics.TerminalFrame.header * canvas.camera.scale }

    private func handle(of area: CGRect, at point: CGPoint) -> ResizeHandle? {
        typealias A = Metrics.Arrange
        // Outside a frame, the strip at the top is still the title bar.
        let outside = point.y < CanvasMetrics.topInset ? 0 : A.edgeOutside
        let inside = min(A.edgeInside, headerHeight * A.edgeShareOfHeader)
        guard area.insetBy(dx: -outside, dy: -outside).contains(point) else { return nil }
        /// -1 near the start of the side, 1 near its end.
        func end(_ value: CGFloat, _ start: CGFloat, _ end: CGFloat, within reach: CGFloat) -> Int {
            value < start + reach ? -1 : value >= end - reach ? 1 : 0
        }
        let x = end(point.x, area.minX, area.maxX, within: inside), y = end(point.y, area.minY, area.maxY, within: inside)
        guard x != 0 || y != 0 else { return nil }
        return ResizeHandle(
            x: x != 0 ? x : end(point.x, area.minX, area.maxX, within: A.corner),
            y: y != 0 ? y : end(point.y, area.minY, area.maxY, within: A.corner)
        )
    }

    // MARK: Gesture

    func press(_ target: Target, at point: CGPoint) {
        let scale = canvas.camera.scale
        gesture = ArrangeGesture(
            target.kind, frames: [target.frameView.id.value: target.frameView.frame], from: canvas.camera.toDocument(point),
            minimum: CanvasMetrics.minTerminal, slack: CanvasMetrics.clickSlack / scale,
            snapDistance: CanvasMetrics.snapDistance / scale
        )
    }

    func drag(to point: CGPoint, snapping: Bool) {
        guard let gesture else { return }
        let others = canvas.frameViews.filter { gesture.original[$0.id.value] == nil }.map(\.frame)
        self.gesture?.move(
            to: canvas.camera.toDocument(point), others: others.filter { canvas.camera.shows($0, in: canvas.bounds.size) },
            snapping: snapping
        )
        guard let result = self.gesture?.result else { return }
        canvas.place(byID(result.frames))
        showResult()
    }

    /// Whoever listens to `onArrange` puts the views where the document says.
    func release() {
        guard let ended = end(), let result = ended.result else { return }
        onArrange?(ended.kind, byID(result.frames))
    }

    /// Puts everything back as it was. Returns what was being done, or `nil` if it was still a click.
    @discardableResult
    func cancel() -> ArrangeGesture.Kind? {
        guard let ended = end(), ended.result != nil else { return nil }
        canvas.place(byID(ended.original))
        return ended.kind
    }

    /// Whether every terminal of the gesture is still there. Without a gesture there is none to miss.
    var hasItsTerminals: Bool {
        gesture?.original.keys.allSatisfy { canvas.frameView(TerminalID($0)) != nil } ?? true
    }

    private func end() -> ArrangeGesture? {
        defer {
            gesture = nil
            showResult()
        }
        return gesture
    }

    private func byID(_ frames: [UUID: CGRect]) -> [TerminalID: CGRect] {
        Dictionary(uniqueKeysWithValues: frames.map { (TerminalID($0.key), $0.value) })
    }

    // MARK: What shows

    /// In the document, while something moves.
    private(set) var previousPlaces: [CGRect] = [] {
        didSet { if previousPlaces != oldValue { canvas.needsDisplay = true } }
    }

    private func showResult() {
        let box = gesture?.result?.frames.values.reduce(CGRect.null) { $0.union($1) }
        overlay.guides = gesture?.result?.guides.map(shown) ?? []
        if case .move = gesture?.kind, box != nil {
            previousPlaces = gesture.map { Array($0.original.values) } ?? []
        } else {
            previousPlaces = []
        }
        guard let box, let gesture, case .resize(let handle) = gesture.kind else {
            overlay.handle = nil
            sizeTag.isHidden = true
            return
        }
        let area = canvas.shown(box)
        overlay.handle = center(of: handle, in: area)
        sizeTag.show(box.size, isMinimum: gesture.result?.isAtMinimum == true, below: area, in: canvas.bounds)
    }

    /// The point a press here would take. `nil` when the pointer is nowhere.
    func pointerMoved(to point: CGPoint?) {
        guard gesture?.result == nil else { return }
        overlay.handle = point.flatMap(target).flatMap { target in
            guard case .resize(let handle) = target.kind else { return nil }
            return center(of: handle, in: canvas.shownFrame(of: target.frameView))
        }
    }

    private func center(of handle: ResizeHandle, in area: CGRect) -> CGPoint {
        CGPoint(
            x: area.midX + area.width / 2 * CGFloat(handle.edges.x), y: area.midY + area.height / 2 * CGFloat(handle.edges.y)
        )
    }

    /// The two ends of the line, on the canvas.
    private func shown(_ guide: AlignmentGuide) -> ArrangeOverlayView.Line {
        let length = guide.span.upperBound - guide.span.lowerBound, overhang = Metrics.Arrange.guideOverhang
        switch guide.axis {
        case .vertical:
            let line = canvas.shown(CGRect(x: guide.position, y: guide.span.lowerBound, width: 0, height: length))
            return .init(start: CGPoint(x: line.minX, y: line.minY - overhang), end: CGPoint(x: line.minX, y: line.maxY + overhang))
        case .horizontal:
            let line = canvas.shown(CGRect(x: guide.span.lowerBound, y: guide.position, width: length, height: 0))
            return .init(start: CGPoint(x: line.minX - overhang, y: line.minY), end: CGPoint(x: line.maxX + overhang, y: line.minY))
        }
    }

    // MARK: Cursor

    /// Of the gesture, wherever the pointer goes. `nil` while there is none, or it is still a click.
    var cursorInUse: NSCursor? {
        guard let gesture, gesture.result != nil else { return nil }
        switch gesture.kind {
        case .move: return .closedHand
        case .resize(let handle): return Self.cursors[handle]
        }
    }

    /// `nil` when a press here does not resize.
    func cursor(at point: CGPoint) -> NSCursor? {
        guard case .resize(let handle) = target(at: point)?.kind else { return nil }
        return Self.cursors[handle]
    }

    /// Each call to macOS makes another cursor, and the canvas compares them.
    static let cursors: [ResizeHandle: NSCursor] = {
        let positions: [ResizeHandle: NSCursor.FrameResizePosition] = [
            .topLeft: .topLeft, .top: .top, .topRight: .topRight, .right: .right,
            .bottomRight: .bottomRight, .bottom: .bottom, .bottomLeft: .bottomLeft, .left: .left,
        ]
        return positions.mapValues { .frameResize(position: $0, directions: .all) }
    }()
}
