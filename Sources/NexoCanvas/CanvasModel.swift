import CoreGraphics
import Foundation

/// Document geometry, in points.
public enum CanvasMetrics {
    /// Of the strip at the top of the canvas, in view points. No new terminal starts in it.
    public static let topInset: CGFloat = 62
    /// What stays free at each side when everything is shown, in view points. At the top and bottom it is `topInset`.
    public static let fitMargin: CGFloat = 20
    public static let footer: CGFloat = 26
    /// Up to this, in view points, a press that moves is still a click.
    public static let clickSlack: CGFloat = 4
    /// Up to this, in view points, the edges and the middles of the terminals attract each other.
    public static let snapDistance: CGFloat = 6
    /// The farthest a frame may start from zero, and the longest side it may have.
    static let positionLimit: CGFloat = 1_000_000
    static let sizeLimit: CGFloat = 100_000

    /// Whether the layout file takes this frame.
    static func accepts(_ frame: CGRect) -> Bool {
        let origin = frame.origin, size = frame.size
        // Comparisons with NaN and infinity are false here.
        return abs(origin.x) <= positionLimit && abs(origin.y) <= positionLimit
            && size.width > 0 && size.width <= sizeLimit
            && size.height > 0 && size.height <= sizeLimit
    }

    public static func isDrag(from start: CGPoint, to pointer: CGPoint) -> Bool {
        hypot(pointer.x - start.x, pointer.y - start.y) > clickSlack
    }
}

private let gap: CGFloat = 20
private let cascadeStep: CGFloat = 20

@MainActor
public final class CanvasModel {
    public private(set) var document: CanvasDocument
    /// The terminals the next action is about. Like the history, it is only in memory.
    public private(set) var selection: Set<UUID> = []
    private var history = LayoutHistory()
    /// The places of terminals the service could not bring back for now. They are not on the canvas.
    private var waiting: [CanvasNode] = []

    /// What goes to the file.
    public var savedDocument: CanvasDocument {
        var saved = document
        saved.nodes = waiting + document.nodes
        return saved
    }

    public init(document: CanvasDocument) {
        self.document = document
    }

    /// Replaces everything with what was saved.
    public func load(_ saved: CanvasDocument) {
        document = saved
        waiting = []
        selection = []
        history = LayoutHistory()
    }

    // MARK: Camera

    public var camera: Camera { document.camera?.camera ?? Camera() }

    /// `viewport` is the size of the canvas.
    public func setCamera(_ camera: Camera, viewport: CGSize) {
        document.camera = SavedCamera(camera: camera, viewport: viewport)
    }

    /// The area all terminals take. `nil` without any.
    public func contentBounds() -> CGRect? {
        document.nodes.map(\.frame).reduce(nil) { $0?.union($1) ?? $1 }
    }

    /// The saved camera, unless this canvas is too small for it: with a terminal that was in view now completely out,
    /// shows them all. Without a saved camera, that goes for every terminal.
    public func reopeningCamera(in viewport: CGSize) -> Camera {
        let expected = document.nodes.map(\.frame).filter { frame in
            document.camera.map { $0.camera.shows(frame, in: $0.viewport) } ?? true
        }
        if expected.allSatisfy({ camera.shows($0, in: viewport) }) { return camera }
        return cameraShowingAll(in: viewport) ?? camera
    }

    /// `nil` when there is nothing to show.
    public func cameraShowingAll(in viewport: CGSize) -> Camera? {
        let area = CGRect(origin: .zero, size: viewport)
            .insetBy(dx: CanvasMetrics.fitMargin, dy: CanvasMetrics.topInset)
        return contentBounds().map { Camera.fitting($0, in: area) }
    }

    // MARK: Terminals

    /// Goes in front; a repeated id is not duplicated.
    public func add(_ terminal: UUID, at frame: CGRect) {
        guard !document.nodes.contains(where: { $0.terminal == terminal }) else { return }
        document.nodes.append(CanvasNode(terminal: terminal, frame: frame))
    }

    /// `true` if the order changed.
    @discardableResult
    public func bringToFront(_ terminal: UUID) -> Bool { bringToFront([terminal]) }

    /// The order among them stays.
    @discardableResult
    public func bringToFront(_ terminals: Set<UUID>) -> Bool {
        let before = document.nodes
        document.nodes = before.filter { !terminals.contains($0.terminal) } + before.filter { terminals.contains($0.terminal) }
        return document.nodes != before
    }

    /// In place of the previous selection. Unknown terminals are left out.
    public func select(_ terminals: Set<UUID>) {
        selection = terminals.intersection(document.nodes.map(\.terminal))
    }

    /// Also a place that waits: the terminal is not coming back.
    @discardableResult
    public func remove(_ terminal: UUID) -> Bool {
        if let i = waiting.firstIndex(where: { $0.terminal == terminal }) {
            waiting.remove(at: i)
            return true
        }
        guard let i = document.nodes.firstIndex(where: { $0.terminal == terminal }) else { return false }
        document.nodes.remove(at: i)
        selection.remove(terminal)
        history.forget(terminal)
        return true
    }

    // MARK: Arrange

    public var canUndo: Bool { !history.done.isEmpty }
    public var canRedo: Bool { !history.undone.isEmpty }

    /// Puts these terminals in these places, as one step to undo. Returns `nil` when nothing changes. An unknown terminal
    /// or a frame the layout file would refuse stops all of it.
    public func apply(_ frames: [UUID: CGRect], as kind: LayoutChange.Kind) -> LayoutChange? {
        let current = Dictionary(uniqueKeysWithValues: document.nodes.map { ($0.terminal, $0.frame) })
        guard frames.allSatisfy({ current[$0.key] != nil && CanvasMetrics.accepts($0.value) }) else { return nil }
        let after = frames.filter { current[$0.key] != $0.value }
        guard !after.isEmpty else { return nil }
        let change = LayoutChange(kind: kind, before: current.filter { after[$0.key] != nil }, after: after)
        history.add(change)
        place(after)
        return change
    }

    /// The same, to the selected ones.
    public func arrange(_ arrangement: Arrangement) -> LayoutChange? {
        let selected = document.nodes.filter { selection.contains($0.terminal) }.map { ($0.terminal, $0.frame) }
        let kind: LayoutChange.Kind = switch arrangement {
        case .alignTop: .align
        case .distribute: .distribute
        }
        return apply(arrangement.placing(Dictionary(uniqueKeysWithValues: selected)), as: kind)
    }

    /// What changed now: `after` is what to show. `nil` when there is nothing to undo.
    public func undo() -> LayoutChange? {
        let change = history.undo()
        if let change { place(change.after) }
        return change
    }

    public func redo() -> LayoutChange? {
        let change = history.redo()
        if let change { place(change.after) }
        return change
    }

    private func place(_ frames: [UUID: CGRect]) {
        for i in document.nodes.indices {
            if let frame = frames[document.nodes[i].terminal] { document.nodes[i].frame = frame }
        }
    }

    /// The service says what exists; the layout says where it goes. A terminal without a place gets one in the visible
    /// area. With `keepingPlaces`, a terminal that is not there may still come back, and its place waits in the file.
    /// Returns `true` if something in the file changed.
    @discardableResult
    public func reconcile(
        alive: [(id: UUID, size: CGSize)], visibleArea: CGRect, keepingPlaces: Bool = false
    ) -> Bool {
        let existing = Set(alive.map(\.id))
        let before = savedDocument.nodes
        document.nodes = before
        waiting = []
        // In whole points, so that the frame is sharp at its real size.
        let left = visibleArea.minX.rounded(.up), top = visibleArea.minY.rounded(.up)
        let area = CGRect(
            x: left, y: top, width: visibleArea.maxX.rounded(.down) - left, height: visibleArea.maxY.rounded(.down) - top
        )
        // As when each one closes, so that no step to undo is left about a terminal that did not come back.
        for node in before where !existing.contains(node.terminal) { remove(node.terminal) }
        for (terminal, size) in alive where !document.nodes.contains(where: { $0.terminal == terminal }) {
            let frame = Self.freeSpot(of: size, among: document.nodes.map(\.frame), visibleArea: area)
            add(terminal, at: frame)
        }
        // Only now, or the loop above would take them away.
        if keepingPlaces { waiting = before.filter { !existing.contains($0.terminal) } }
        return savedDocument.nodes != before
    }

    static func freeSpot(of size: CGSize, among occupied: [CGRect], visibleArea area: CGRect) -> CGRect {
        let attempts: [(margin: CGFloat, overflow: CGFloat)] = [(gap, 0), (0, 0), (0, CanvasMetrics.footer)]
        for (margin, overflow) in attempts {
            if let frame = scan(size, occupied, area: area, margin: margin, overflow: overflow) {
                return frame
            }
        }
        return cascade(size, occupied, area: area)
    }

    /// Testing the edges of the area and of the frames is enough: if there is room, some spot touches them.
    private static func scan(
        _ size: CGSize, _ occupied: [CGRect], area: CGRect, margin: CGFloat, overflow: CGFloat
    ) -> CGRect? {
        let lowestX = area.minX
        let highestX = area.maxX - size.width
        let lowestY = area.minY
        let highestY = area.maxY + overflow - size.height
        guard lowestX <= highestX, lowestY <= highestY else { return nil }

        let reach = CGRect(x: lowestX, y: lowestY, width: area.maxX - lowestX, height: highestY + size.height - lowestY)
            .insetBy(dx: -margin, dy: -margin)
        let nearby = occupied.filter { $0.intersects(reach) }

        var xs: Set<CGFloat> = [lowestX, highestX]
        var ys: Set<CGFloat> = [lowestY, highestY]
        for other in nearby {
            xs.formUnion([other.maxX + margin, other.minX - margin - size.width])
            ys.formUnion([other.maxY + margin, other.minY - margin - size.height])
        }
        let columns = xs.filter { $0 >= lowestX && $0 <= highestX }.sorted()
        for y in ys.filter({ $0 >= lowestY && $0 <= highestY }).sorted() {
            for x in columns {
                let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
                let withMargin = frame.insetBy(dx: -margin, dy: -margin)
                let isFree = nearby.allSatisfy { !overlaps(withMargin, $0) }
                if isFree { return frame }
            }
        }
        return nil
    }

    /// Touching does not count.
    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        a.minX < b.maxX && b.minX < a.maxX && a.minY < b.maxY && b.minY < a.maxY
    }

    private static func cascade(_ size: CGSize, _ occupied: [CGRect], area: CGRect) -> CGRect {
        let start = CGRect(
            origin: CGPoint(x: area.minX + cascadeStep, y: area.minY),
            size: size
        )
        var frame = start
        while occupied.contains(frame) {
            frame = frame.offsetBy(dx: cascadeStep, dy: cascadeStep)
            // With every position taken, there is nothing to skip: use the start again.
            if frame.maxX > area.maxX || frame.maxY > area.maxY { return start }
        }
        return frame
    }
}
