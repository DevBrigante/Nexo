import CoreGraphics
import Foundation

/// What lets one terminal ask another. The frames know nothing of it.
public struct CanvasWire: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    /// The terminal that asks.
    public let source: UUID
    /// The one that answers.
    public let target: UUID
    /// The person let the two of them ask.
    public var goesBothWays: Bool
    public var curve: WireCurve

    public init(id: UUID = UUID(), source: UUID, target: UUID, goesBothWays: Bool = false, curve: WireCurve) {
        self.id = id
        self.source = source
        self.target = target
        self.goesBothWays = goesBothWays
        self.curve = curve
    }

    /// Whoever asks, there is only one wire for them.
    var pair: Set<UUID> { [source, target] }

    public func touches(_ terminal: UUID) -> Bool { source == terminal || target == terminal }

    public func other(than terminal: UUID) -> UUID { terminal == source ? target : source }

    /// Whether the layout file takes it, next to these terminals.
    func isValid(among terminals: Set<UUID>) -> Bool {
        source != target && terminals.isSuperset(of: pair) && curve.isValid
    }
}

/// Where a wire touches a frame.
public struct WirePort: Codable, Equatable, Sendable {
    public enum Side: String, Codable, Sendable { case left, right, top, bottom }

    public var side: Side
    /// From the top or from the left. On a side too short for it, the wire touches the middle.
    public var offset: CGFloat

    public init(side: Side, offset: CGFloat) {
        self.side = side
        self.offset = offset
    }

    public func point(on frame: CGRect) -> CGPoint {
        switch side {
        case .left: CGPoint(x: frame.minX, y: frame.minY + min(offset, frame.height / 2))
        case .right: CGPoint(x: frame.maxX, y: frame.minY + min(offset, frame.height / 2))
        case .top: CGPoint(x: frame.minX + min(offset, frame.width / 2), y: frame.minY)
        case .bottom: CGPoint(x: frame.minX + min(offset, frame.width / 2), y: frame.maxY)
        }
    }
}

/// The shape of a wire, whatever the places of the two frames are.
public struct WireCurve: Codable, Equatable, Sendable {
    public var start, end: WirePort
    /// From the middle of the straight line between the ends to the point that pulls the curve.
    public var bendX, bendY: CGFloat

    private static let startOffset: CGFloat = 123
    private static let endOffset: CGFloat = 122
    private static let slant: CGFloat = -6.5
    private static let sag: CGFloat = 68

    public init(start: WirePort, end: WirePort, bendX: CGFloat, bendY: CGFloat) {
        self.start = start
        self.end = end
        self.bendX = bendX
        self.bendY = bendY
    }

    /// The one of a new wire: between the sides that face each other, and hanging.
    public init(from source: CGRect, to target: CGRect) {
        let sides = Self.sides(from: source, to: target)
        start = WirePort(side: sides.start, offset: Self.startOffset)
        end = WirePort(side: sides.end, offset: Self.endOffset)
        switch sides.start {
        case .right: (bendX, bendY) = (Self.slant, Self.sag)
        case .left: (bendX, bendY) = (-Self.slant, Self.sag)
        // Hanging, it would be a straight line.
        case .top, .bottom: (bendX, bendY) = (Self.sag, 0)
        }
    }

    private static func sides(from source: CGRect, to target: CGRect) -> (start: WirePort.Side, end: WirePort.Side) {
        if target.minX >= source.maxX { return (.right, .left) }
        if target.maxX <= source.minX { return (.left, .right) }
        if target.minY >= source.maxY { return (.bottom, .top) }
        if target.maxY <= source.minY { return (.top, .bottom) }
        // One over the other.
        return target.midX < source.midX ? (.left, .right) : (.right, .left)
    }

    /// The same while its sides still face each other. Otherwise the wire would go behind the frames.
    public func fitted(from source: CGRect, to target: CGRect) -> WireCurve {
        let sides = Self.sides(from: source, to: target)
        return sides == (start.side, end.side) ? self : WireCurve(from: source, to: target)
    }

    public func path(from source: CGRect, to target: CGRect) -> WirePath {
        WirePath(from: start.point(on: source), to: end.point(on: target), bendX: bendX, bendY: bendY)
    }

    var isValid: Bool {
        // Comparisons with NaN and infinity are false here.
        [start.offset, end.offset].allSatisfy { $0 >= 0 && $0 <= CanvasMetrics.sizeLimit }
            && [bendX, bendY].allSatisfy { abs($0) <= CanvasMetrics.sizeLimit }
    }
}

/// A wire between two points, in the coordinates of whoever asks for it.
public struct WirePath: Equatable, Sendable {
    public let start, control, end: CGPoint
    /// The way it leaves, when that is where the sign points. Otherwise the ends tell.
    private let side: WirePort.Side?

    public init(from start: CGPoint, to end: CGPoint, bendX: CGFloat, bendY: CGFloat) {
        let control = CGPoint(x: (start.x + end.x) / 2 + bendX, y: (start.y + end.y) / 2 + bendY)
        self.init(from: start, control: control, to: end, side: nil)
    }

    init(from start: CGPoint, control: CGPoint, to end: CGPoint, side: WirePort.Side?) {
        self.start = start
        self.control = control
        self.end = end
        self.side = side
    }

    /// `position` goes from 0, at the start, to 1.
    public func point(at position: CGFloat) -> CGPoint {
        let left = 1 - position
        let a = left * left, b = 2 * left * position, c = position * position
        return CGPoint(
            x: a * start.x + b * control.x + c * end.x, y: a * start.y + b * control.y + c * end.y
        )
    }

    /// Where the sign with the direction goes.
    public var middle: CGPoint { point(at: 0.5) }

    /// Which way the sign points.
    public var heading: WirePort.Side {
        if let side { return side }
        let x = end.x - start.x, y = end.y - start.y
        if abs(x) >= abs(y) { return x < 0 ? .left : .right }
        return y < 0 ? .top : .bottom
    }

    /// All of the curve is in it.
    public var bounds: CGRect {
        let xs = [start.x, control.x, end.x], ys = [start.y, control.y, end.y]
        let x = xs.min() ?? 0, y = ys.min() ?? 0
        return CGRect(x: x, y: y, width: (xs.max() ?? x) - x, height: (ys.max() ?? y) - y)
    }

    /// Whether this point is on the curve, give or take this distance.
    public func isNear(_ point: CGPoint, within distance: CGFloat) -> Bool {
        guard bounds.insetBy(dx: -distance, dy: -distance).contains(point) else { return false }
        // Straight pieces, short enough that nobody tells them from the curve.
        let pieces = 32
        var last = start
        for i in 1...pieces {
            let next = self.point(at: CGFloat(i) / CGFloat(pieces))
            if Self.distance(from: point, to: last, next) <= distance { return true }
            last = next
        }
        return false
    }

    private static func distance(from point: CGPoint, to a: CGPoint, _ b: CGPoint) -> CGFloat {
        let x = b.x - a.x, y = b.y - a.y, length = x * x + y * y
        let along = length > 0 ? min(max(((point.x - a.x) * x + (point.y - a.y) * y) / length, 0), 1) : 0
        return hypot(point.x - a.x - along * x, point.y - a.y - along * y)
    }
}

/// One of the two terminals a wire may join, as far as the canvas has to know.
public struct WireParty: Equatable, Sendable {
    public enum Role: Equatable, Sendable {
        /// No agent in it.
        case plainShell
        /// Its agent may ask, and nobody may ask it.
        case onlyAsks
        /// Its agent may ask and answer once it is linked to Nexo, and this one is not.
        case notLinked
        case asksAndAnswers
    }

    public let terminal: UUID
    public let project: UUID
    public let role: Role

    public init(terminal: UUID, project: UUID, role: Role) {
        self.terminal = terminal
        self.project = project
        self.role = role
    }

    public var canAsk: Bool { role == .onlyAsks || role == .asksAndAnswers }
}

/// Why two terminals cannot be joined.
public enum WireRefusal: Equatable, Sendable {
    case sameTerminal
    case otherProject
    /// By this wire, whichever way it goes.
    case alreadyConnected(UUID)
    case plainShell
    case doesNotAnswer
    case notLinked

    /// The only rule for it, whether the person pulls the wire, uses the keyboard or VoiceOver. `nil` when nothing is in the
    /// way.
    public static func of(_ source: WireParty, to target: WireParty, among wires: [CanvasWire]) -> WireRefusal? {
        if source.terminal == target.terminal { return .sameTerminal }
        if source.project != target.project { return .otherProject }
        if let known = wires.first(where: { $0.pair == [source.terminal, target.terminal] }) { return .alreadyConnected(known.id) }
        if source.role == .plainShell || target.role == .plainShell { return .plainShell }
        if source.role == .notLinked || target.role == .notLinked { return .notLinked }
        return target.role == .onlyAsks ? .doesNotAnswer : nil
    }
}
