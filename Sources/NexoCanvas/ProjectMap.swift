import CoreGraphics
import Foundation

/// One area on the canvas, in document coordinates, for the project minimap.
public struct MapAreaInput: Equatable, Sendable {
    /// `nil` is the area of the project.
    public var id: UUID?
    /// Union of what is in it or, when empty, its own frame.
    public var frame: CGRect
    public var isActive: Bool
    public var isEmpty: Bool

    public init(id: UUID?, frame: CGRect, isActive: Bool, isEmpty: Bool) {
        self.id = id
        self.frame = frame
        self.isActive = isActive
        self.isEmpty = isEmpty
    }
}

/// One element on the canvas, a terminal or not, in document coordinates, for the project minimap.
public struct MapTerminalInput: Equatable, Sendable {
    public var id: UUID
    /// `nil` is the area of the project.
    public var areaID: UUID?
    public var frame: CGRect

    public init(id: UUID, areaID: UUID?, frame: CGRect) {
        self.id = id
        self.areaID = areaID
        self.frame = frame
    }
}

/// Positioned area box in minimap coordinates.
public struct MapAreaLayout: Equatable, Sendable {
    public var id: UUID?
    public var frame: CGRect
    public var isActive: Bool
    public var isEmpty: Bool

    public init(id: UUID?, frame: CGRect, isActive: Bool, isEmpty: Bool) {
        self.id = id
        self.frame = frame
        self.isActive = isActive
        self.isEmpty = isEmpty
    }
}

/// Positioned miniature of an element in minimap coordinates.
public struct MapTerminalLayout: Equatable, Sendable {
    public var id: UUID
    public var areaID: UUID?
    public var frame: CGRect
    public var isInActiveArea: Bool

    public init(id: UUID, areaID: UUID?, frame: CGRect, isInActiveArea: Bool) {
        self.id = id
        self.areaID = areaID
        self.frame = frame
        self.isInActiveArea = isInActiveArea
    }
}

/// Result of hitting the project minimap at a point.
public struct MapHit: Equatable, Sendable {
    /// Target area on the canvas (`nil` is the project area).
    public var areaID: UUID?

    public init(areaID: UUID?) {
        self.areaID = areaID
    }
}

/// Pure proportional layout of canvas areas and elements inside the minimap box.
public struct ProjectMapLayout: Equatable, Sendable {
    public var areas: [MapAreaLayout]
    public var terminals: [MapTerminalLayout]
    /// Document bounds of everything shown. `nil` on an empty canvas.
    public var worldBounds: CGRect?

    public init(areas: [MapAreaLayout], terminals: [MapTerminalLayout], worldBounds: CGRect?) {
        self.areas = areas
        self.terminals = terminals
        self.worldBounds = worldBounds
    }

    public var isEmpty: Bool { areas.isEmpty && terminals.isEmpty }

    /// Computes minimap frames for all areas and elements in a single pass per collection, keeping distant items visible and
    /// enclosed inside `canvasSize`.
    public static func compute(
        areas: [MapAreaInput],
        terminals: [MapTerminalInput],
        in canvasSize: CGSize,
        padding: CGFloat = 12,
        areaInset: CGFloat = 5,
        outerMargin: CGFloat = 4,
        minTerminalSize: CGSize = CGSize(width: 6, height: 4),
        minAreaSize: CGSize = CGSize(width: 12, height: 8)
    ) -> ProjectMapLayout {
        guard canvasSize.width > 0, canvasSize.height > 0 else {
            return ProjectMapLayout(areas: [], terminals: [], worldBounds: nil)
        }
        var worldBounds: CGRect? = nil
        for area in areas {
            worldBounds = worldBounds.map { $0.union(area.frame) } ?? area.frame
        }
        for terminal in terminals {
            worldBounds = worldBounds.map { $0.union(terminal.frame) } ?? terminal.frame
        }
        guard let world = worldBounds,
              world.width > 0, world.height > 0,
              world.origin.x.isFinite, world.origin.y.isFinite,
              world.width.isFinite, world.height.isFinite
        else {
            return ProjectMapLayout(areas: [], terminals: [], worldBounds: nil)
        }

        let inset = min(padding, min(canvasSize.width, canvasSize.height) / 4)
        let inner = CGRect(
            x: inset, y: inset,
            width: max(1, canvasSize.width - inset * 2),
            height: max(1, canvasSize.height - inset * 2)
        )
        let clampBounds = CGRect(origin: .zero, size: canvasSize)
            .insetBy(dx: min(outerMargin, inset), dy: min(outerMargin, inset))

        let scale = min(inner.width / world.width, inner.height / world.height)
        let scaledW = world.width * scale
        let scaledH = world.height * scale
        let originX = inner.minX + (inner.width - scaledW) / 2
        let originY = inner.minY + (inner.height - scaledH) / 2

        func mapRect(_ rect: CGRect, minSize: CGSize) -> CGRect {
            let rawX = originX + (rect.minX - world.minX) * scale
            let rawY = originY + (rect.minY - world.minY) * scale
            let rawW = rect.width * scale
            let rawH = rect.height * scale
            let w = min(max(rawW, minSize.width), inner.width)
            let h = min(max(rawH, minSize.height), inner.height)
            let cx = rawX + rawW / 2
            let cy = rawY + rawH / 2
            let x = min(max(cx - w / 2, inner.minX), max(inner.minX, inner.maxX - w))
            let y = min(max(cy - h / 2, inner.minY), max(inner.minY, inner.maxY - h))
            return CGRect(x: x, y: y, width: w, height: h)
        }

        let activeID = areas.first(where: \.isActive)?.id
        let hasActiveArea = areas.contains(where: \.isActive)

        var mappedTerminals: [MapTerminalLayout] = []
        mappedTerminals.reserveCapacity(terminals.count)
        var terminalBoundsByArea: [UUID?: CGRect] = [:]
        for terminal in terminals {
            let mappedFrame = mapRect(terminal.frame, minSize: minTerminalSize)
            mappedTerminals.append(MapTerminalLayout(
                id: terminal.id,
                areaID: terminal.areaID,
                frame: mappedFrame,
                isInActiveArea: hasActiveArea && terminal.areaID == activeID
            ))
            terminalBoundsByArea[terminal.areaID] = terminalBoundsByArea[terminal.areaID]
                .map { $0.union(mappedFrame) } ?? mappedFrame
        }

        let mappedAreas: [MapAreaLayout] = areas.map { area in
            let base: CGRect
            if let union = terminalBoundsByArea[area.id] {
                base = union.insetBy(dx: -areaInset, dy: -areaInset).intersection(clampBounds)
            } else {
                base = mapRect(area.frame, minSize: minAreaSize)
            }
            return MapAreaLayout(id: area.id, frame: base, isActive: area.isActive, isEmpty: area.isEmpty)
        }

        return ProjectMapLayout(areas: mappedAreas, terminals: mappedTerminals, worldBounds: world)
    }

    /// Single source of truth for minimap clicks: frontmost miniature first, then smallest containing area with a
    /// deterministic tie-breaker (active first, then project area, then UUID order).
    public func hit(at point: CGPoint) -> MapHit? {
        if let terminal = terminals.last(where: { $0.frame.contains(point) }) {
            return MapHit(areaID: terminal.areaID)
        }
        let area = areas
            .filter { $0.frame.contains(point) }
            .min { lhs, rhs in
                let lhsSize = lhs.frame.width * lhs.frame.height
                let rhsSize = rhs.frame.width * rhs.frame.height
                if lhsSize != rhsSize { return lhsSize < rhsSize }
                if lhs.isActive != rhs.isActive { return lhs.isActive }
                return Self.areaOrderKey(lhs.id) < Self.areaOrderKey(rhs.id)
            }
        return area.map { MapHit(areaID: $0.id) }
    }

    private static func areaOrderKey(_ id: UUID?) -> (Int, String) {
        id.map { (1, $0.uuidString) } ?? (0, "")
    }
}
