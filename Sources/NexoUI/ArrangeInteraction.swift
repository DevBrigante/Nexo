import AppKit
import NexoCanvas

/// Has the gesture that moves, resizes or selects elements, and what the canvas shows of it and of the selection.
/// `CanvasView` hands it the events.
///
/// Only the views change during the gesture. The document changes at the release, through `onArrange` and `onSelect`.
@MainActor
final class ArrangeInteraction {
    var onArrange: ((ArrangeGesture.Kind, [UUID: CGRect]) -> Void)?
    var onSelect: ((Set<UUID>) -> Void)?

    /// Under the bars of the canvas.
    let overlay: ArrangeOverlayView
    /// Over them, so that they can always be read.
    let sizeTag, countTag: TagView
    let bar: SelectionBar
    /// Whether there is something to carry what the terminals of a group say.
    var offersGroups = false
    private unowned let canvas: CanvasView
    /// Where the notice and the map last saw the bar.
    private var shownBar: CGRect?
    private var gesture: Gesture?
    /// The one of the model. A lasso shows another until the release.
    private var selection: Set<UUID> = []

    private enum Gesture {
        /// `clicked` gets the keyboard if this ends as a click. `nil` when the press already did all a click does.
        case arranging(ArrangeGesture, clicked: ElementFrameView?)
        /// `base` stays selected besides what it touches.
        case lasso(Lasso, base: Set<UUID>, adding: Bool, onEmptyArea: Bool)
        /// A click that puts an element in the selection or takes it out. A drag does nothing.
        case toggling(UUID, from: CGPoint, isClick: Bool)
    }

    init(canvas: CanvasView) {
        self.canvas = canvas
        overlay = ArrangeOverlayView(theme: canvas.theme)
        sizeTag = TagView(theme: canvas.theme)
        countTag = TagView(theme: canvas.theme)
        bar = SelectionBar(theme: canvas.theme)
    }

    func apply(_ theme: Theme) {
        overlay.apply(theme)
        sizeTag.apply(theme)
        countTag.apply(theme)
        bar.apply(theme)
    }

    /// `refresh` comes next.
    func show(selection: Set<UUID>, canUndo: Bool) {
        self.selection = selection
        bar.show(count: selection.count, canUndo: canUndo, canGroup: offersGroups && selectedTerminals.count > 1)
        placeBar()
    }

    /// From left to right.
    var selectedTerminals: [UUID] {
        canvas.elementViews.filter { selection.contains($0.elementID) && $0.element == .terminal }
            .sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }.map(\.elementID)
    }

    /// Beside the card of the map when there is room, and otherwise the card leaves it free.
    func placeBar() {
        typealias B = Metrics.SelectionBar
        let map = canvas.mapPanel?.frame(fitting: canvas.bounds)
        bar.place(
            in: canvas.openDesk, bottomInset: canvas.isNarrow ? B.narrowBottomInset : B.bottomInset,
            endingBefore: map.map { $0.minX - B.mapGap }
        )
    }

    // MARK: Target

    /// What a press takes, and how.
    struct Target {
        /// `nil` for a point of the box around the group.
        let frameView: ElementFrameView?
        let kind: ArrangeGesture.Kind
        /// Whether it takes all the selected ones.
        let isGroup: Bool
    }

    /// `nil` where a press is not to move or resize. The points of the group come first, and then the element in front,
    /// also in the strip around its frame.
    func target(at point: CGPoint) -> Target? {
        guard canvas.canArrange(at: point) else { return nil }
        if let handle = groupHandle(at: point) { return Target(frameView: nil, kind: .resize(handle), isGroup: true) }
        for frameView in canvas.elementViews.reversed() {
            let area = canvas.shownFrame(of: frameView), header = frameView.headerHeight * canvas.camera.scale
            if let handle = handle(of: area, header: header, at: point) {
                return Target(frameView: frameView, kind: .resize(handle), isGroup: false)
            }
            guard area.contains(point) else { continue }
            guard point.y < area.minY + header else { return nil }
            let isGroup = selection.count > 1 && selection.contains(frameView.elementID)
            return Target(frameView: frameView, kind: .move, isGroup: isGroup)
        }
        return nil
    }

    /// The element that a click with ⇧ here is about: by one of its bars.
    func selectable(at point: CGPoint) -> ElementFrameView? {
        guard canvas.canArrange(at: point) else { return nil }
        if case .resize = target(at: point)?.kind { return nil }
        return canvas.frameView(barAt: point)
    }

    private func groupHandle(at point: CGPoint) -> ResizeHandle? {
        guard let box = groupBox else { return nil }
        func distance(_ handle: ResizeHandle) -> CGFloat {
            let middle = ArrangeOverlayView.center(of: handle, in: box)
            return max(abs(point.x - middle.x), abs(point.y - middle.y))
        }
        guard let nearest = ResizeHandle.allCases.min(by: { distance($0) < distance($1) }) else { return nil }
        return distance(nearest) <= Metrics.Selection.handleTarget / 2 ? nearest : nil
    }

    /// Around the selected ones, on the canvas. `nil` with less than two.
    private var groupBox: CGRect? {
        guard selection.count > 1 else { return nil }
        let frames = canvas.elementViews.filter { selection.contains($0.elementID) }.map(\.frame)
        let distance = Metrics.Selection.boxDistance
        return canvas.shown(frames.reduce(CGRect.null) { $0.union($1) }).insetBy(dx: -distance, dy: -distance)
    }

    private func handle(of area: CGRect, header: CGFloat, at point: CGPoint) -> ResizeHandle? {
        typealias A = Metrics.Arrange
        // Beyond the desk is the title bar.
        let outside = canvas.desk.contains(point) ? A.edgeOutside : 0
        let inside = min(A.edgeInside, header * A.edgeShareOfHeader)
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
        let taken = canvas.elementViews.filter { target.isGroup ? selection.contains($0.elementID) : $0 === target.frameView }
        let scale = canvas.camera.scale
        let arranging = ArrangeGesture(
            target.kind, frames: Dictionary(uniqueKeysWithValues: taken.map { ($0.elementID, $0.frame) }),
            from: canvas.camera.toDocument(point),
            minimums: Dictionary(uniqueKeysWithValues: taken.map { ($0.elementID, $0.element.minimumSize) }),
            slack: CanvasMetrics.clickSlack / scale, snapDistance: CanvasMetrics.snapDistance / scale
        )
        gesture = .arranging(arranging, clicked: target.isGroup ? target.frameView : nil)
    }

    /// With ⇧, on one of the bars.
    func pressToSelect(_ frameView: ElementFrameView, at point: CGPoint) {
        gesture = .toggling(frameView.elementID, from: point, isClick: true)
    }

    /// On the grid. `adding` keeps what is selected.
    func pressGrid(at point: CGPoint, adding: Bool, onEmptyArea: Bool = false) {
        let lasso = Lasso(from: canvas.camera.toDocument(point), slack: CanvasMetrics.clickSlack / canvas.camera.scale)
        gesture = .lasso(lasso, base: adding ? selectionOrFocused : [], adding: adding, onEmptyArea: onEmptyArea)
    }

    /// With nothing selected, ⇧ starts from the element in use.
    private var selectionOrFocused: Set<UUID> {
        selection.isEmpty ? Set(canvas.elementViews.filter(\.isFocused).map(\.elementID)) : selection
    }

    func drag(to point: CGPoint, snapping: Bool) {
        switch gesture {
        case .arranging(var arranging, let clicked):
            let others = canvas.elementViews.filter { arranging.original[$0.elementID] == nil }.map(\.frame)
            arranging.move(
                to: canvas.camera.toDocument(point),
                others: others.filter { canvas.camera.shows($0, in: canvas.desk) }, snapping: snapping
            )
            gesture = .arranging(arranging, clicked: clicked)
            if let result = arranging.result { canvas.place(result.frames) }
        case .lasso(var lasso, let base, let adding, let onEmptyArea):
            lasso.move(to: canvas.camera.toDocument(point))
            gesture = .lasso(lasso, base: base, adding: adding, onEmptyArea: onEmptyArea)
            refresh()
        case .toggling(let id, let start, let isClick):
            gesture = .toggling(id, from: start, isClick: isClick && !CanvasMetrics.isDrag(from: start, to: point))
        case nil:
            break
        }
    }

    /// Whoever listens to `onArrange` puts the views where the document says.
    func release() {
        let ended = gesture, lassoed = lassoed
        gesture = nil
        refresh()
        switch ended {
        case .arranging(let arranging, let clicked):
            if let result = arranging.result {
                onArrange?(arranging.kind, result.frames)
            } else {
                clicked?.onClick?()
            }
        case .lasso(_, _, let adding, let onEmptyArea):
            // With ⇧, a click changes nothing, and neither does a lasso around nothing.
            // On an empty worktree area, a click already selected it; only a real drag replaces that selection.
            if let selected = lassoed ?? (adding || onEmptyArea ? nil : []), !adding || !selected.isEmpty { onSelect?(selected) }
        case .toggling(let id, _, isClick: true):
            let isOnlyInUse = selection.isEmpty && selectionOrFocused == [id]
            onSelect?(isOnlyInUse ? [id] : selectionOrFocused.symmetricDifference([id]))
        case .toggling, nil:
            break
        }
    }

    /// Puts everything back as it was. Returns what was being done to the frames, or `nil` if there was nothing yet.
    @discardableResult
    func cancel() -> ArrangeGesture.Kind? {
        let arranging = arranging
        gesture = nil
        refresh()
        guard let arranging else { return nil }
        canvas.place(arranging.original)
        return arranging.kind
    }

    /// Whether every element of the gesture is still there. Without a gesture there is none to miss.
    var hasItsElements: Bool {
        switch gesture {
        case .arranging(let arranging, _): arranging.original.keys.allSatisfy { canvas.elementView($0) != nil }
        case .toggling(let id, _, _): canvas.elementView(id) != nil
        case .lasso, nil: true
        }
    }

    /// `nil` when nothing is moving or being resized. A press that is still a click does not count.
    private var arranging: ArrangeGesture? {
        guard case .arranging(let arranging, _) = gesture, arranging.result != nil else { return nil }
        return arranging
    }

    /// What the lasso would leave selected if released now. `nil` when there is none, or it is still a click.
    private var lassoed: Set<UUID>? {
        guard case .lasso(let lasso, let base, _, _) = gesture, lasso.area != nil else { return nil }
        // The element in use comes along with another one, and not by itself.
        guard canvas.elementViews.contains(where: { lasso.touches($0.frame) }) else { return base.intersection(selection) }
        let taken = canvas.elementViews.filter { lasso.touches($0.frame) || base.contains($0.elementID) }
        return Set(taken.map(\.elementID))
    }

    // MARK: What shows

    /// In the document, while something moves.
    private(set) var previousPlaces: [CGRect] = [] {
        didSet { if previousPlaces != oldValue { canvas.needsDisplay = true } }
    }

    /// After any change to the gesture, to the selection or to where the frames are on the canvas.
    func refresh() {
        let lassoed = lassoed
        for view in canvas.elementViews { view.isSelected = (lassoed ?? selection).contains(view.elementID) }
        overlay.groupBox = lassoed == nil ? groupBox : nil
        bar.isHidden = lassoed != nil || selection.count < 2
        if shownBar != (bar.isHidden ? nil : bar.frame) { canvas.placePanelAndNotice() }
        shownBar = bar.isHidden ? nil : bar.frame
        showLasso(taking: lassoed ?? [])
        showArranging()
    }

    private func showLasso(taking elements: Set<UUID>) {
        overlay.lasso = nil
        countTag.isHidden = true
        guard case .lasso(let lasso, _, _, _) = gesture, let area = lasso.area.map(canvas.shown) else { return }
        overlay.lasso = area
        guard !elements.isEmpty else { return }
        let areTerminals = elements.allSatisfy { canvas.elementView($0)?.element == .terminal }
        countTag.show(ElementCount.text(elements.count, areTerminals: areTerminals), as: .count, below: area, in: canvas.desk)
    }

    private func showArranging() {
        overlay.handle = nil
        sizeTag.isHidden = true
        guard let arranging, let result = arranging.result else {
            overlay.guides = []
            previousPlaces = []
            return
        }
        overlay.guides = result.guides.map(shown)
        switch arranging.kind {
        case .move:
            previousPlaces = Array(arranging.original.values)
        case .resize(let handle):
            previousPlaces = []
            let box = result.frames.values.reduce(CGRect.null) { $0.union($1) }, area = canvas.shown(box)
            // The points of the group are always there.
            if arranging.original.count == 1 { overlay.handle = ArrangeOverlayView.center(of: handle, in: area) }
            let measure = "\(Int(box.width.rounded())) × \(Int(box.height.rounded()))"
            sizeTag.show(result.isAtMinimum ? "Mínimo · \(measure)" : measure, as: .size, below: area, in: canvas.desk)
        }
    }

    /// The point a press here would take. `nil` when the pointer is nowhere.
    func pointerMoved(to point: CGPoint?) {
        guard arranging == nil, lassoed == nil else { return }
        overlay.handle = point.flatMap(target).flatMap { target in
            guard case .resize(let handle) = target.kind, let frameView = target.frameView else { return nil }
            return ArrangeOverlayView.center(of: handle, in: canvas.shownFrame(of: frameView))
        }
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
        if lassoed != nil { return .arrow }
        switch arranging?.kind {
        case .move: return .closedHand
        case .resize(let handle): return Self.cursors[handle]
        case nil: return nil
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
