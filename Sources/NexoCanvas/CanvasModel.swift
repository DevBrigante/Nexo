import CoreGraphics
import Foundation

/// Document geometry, in points.
public enum CanvasMetrics {
    public static let newTerminal = CGSize(width: 540, height: 342)
    /// No new terminal starts above this.
    public static let topInset: CGFloat = 62
    public static let footer: CGFloat = 26
}

private let pointerInset: CGFloat = 17
private let gap: CGFloat = 20
private let cascadeStep: CGFloat = 20

@MainActor
public final class CanvasModel {
    public private(set) var document: CanvasDocument

    public init(document: CanvasDocument) {
        self.document = document
    }

    /// Pointer at the horizontal center, 17 pt below the top edge, adjusted to fit the visible area.
    public static func newTerminalFrame(pointer p: CGPoint, visibleArea: CGRect) -> CGRect {
        let size = CanvasMetrics.newTerminal
        // The outer `max` makes the top left corner win when the area is smaller than the terminal.
        let x = max(visibleArea.minX, min(p.x - size.width / 2, visibleArea.maxX - size.width))
        let y = max(CanvasMetrics.topInset, visibleArea.minY, min(p.y - pointerInset, visibleArea.maxY - size.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }

    /// Goes in front; a repeated id is not duplicated.
    public func add(_ terminal: UUID, at frame: CGRect) {
        guard !document.nodes.contains(where: { $0.terminal == terminal }) else { return }
        document.nodes.append(CanvasNode(terminal: terminal, frame: frame))
    }

    /// `true` if the order changed.
    @discardableResult
    public func bringToFront(_ terminal: UUID) -> Bool {
        guard let i = document.nodes.firstIndex(where: { $0.terminal == terminal }),
              i != document.nodes.count - 1
        else { return false }
        document.nodes.append(document.nodes.remove(at: i))
        return true
    }

    @discardableResult
    public func remove(_ terminal: UUID) -> Bool {
        guard let i = document.nodes.firstIndex(where: { $0.terminal == terminal }) else { return false }
        document.nodes.remove(at: i)
        return true
    }

    public func removeAll() {
        document.nodes.removeAll()
    }

    /// The service says what exists; the layout says where it goes. Returns `true` if something changed.
    @discardableResult
    public func reconcile(alive: [UUID], visibleArea: CGRect) -> Bool {
        let existing = Set(alive)
        let before = document.nodes
        document.nodes.removeAll { !existing.contains($0.terminal) }
        for terminal in alive where !document.nodes.contains(where: { $0.terminal == terminal }) {
            let frame = Self.freeSpot(among: document.nodes.map(\.frame), visibleArea: visibleArea)
            add(terminal, at: frame)
        }
        return document.nodes != before
    }

    /// Where to show each node, in document order. One that does not fit the area goes to a free spot in it, because
    /// nothing moves the canvas yet, and stays there while that spot fits. The document keeps its place, for when the
    /// area is large enough again. `current` is where each terminal shows now.
    public func framesInView(_ area: CGRect, showing current: [UUID: CGRect] = [:]) -> [CGRect] {
        var reach = area
        reach.size.height += CanvasMetrics.footer
        let settled = document.nodes.map { node in
            [node.frame, current[node.terminal]].compactMap(\.self).first(where: reach.contains)
        }
        var shown = settled.compactMap(\.self)
        return zip(document.nodes, settled).map { node, frame in
            if let frame { return frame }
            let spot = CGRect(origin: Self.freeSpot(among: shown, visibleArea: area).origin, size: node.frame.size)
            shown.append(spot)
            return spot
        }
    }

    static func freeSpot(among occupied: [CGRect], visibleArea area: CGRect) -> CGRect {
        let attempts: [(margin: CGFloat, overflow: CGFloat)] = [(gap, 0), (0, 0), (0, CanvasMetrics.footer)]
        for (margin, overflow) in attempts {
            if let frame = scan(occupied, area: area, margin: margin, overflow: overflow) {
                return frame
            }
        }
        return cascade(occupied, area: area)
    }

    /// Testing the edges of the area and of the frames is enough: if there is room, some spot touches them.
    private static func scan(_ occupied: [CGRect], area: CGRect, margin: CGFloat, overflow: CGFloat) -> CGRect? {
        let size = CanvasMetrics.newTerminal
        let lowestX = area.minX
        let highestX = area.maxX - size.width
        let lowestY = max(area.minY, CanvasMetrics.topInset)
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

    private static func cascade(_ occupied: [CGRect], area: CGRect) -> CGRect {
        let start = CGRect(
            origin: CGPoint(x: area.minX + cascadeStep, y: max(area.minY, CanvasMetrics.topInset)),
            size: CanvasMetrics.newTerminal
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
