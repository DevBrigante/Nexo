import CoreGraphics
import Foundation

/// Terminals that may ask each other, and what stands for them on the canvas: a node with the name, and a line to each one.
public struct CanvasGroup: Codable, Equatable, Identifiable, Sendable {
    public struct Member: Codable, Hashable, Sendable {
        public var terminal: UUID
        /// It is joined to the group, and is not one of the terminals that the group counts.
        public var isOutside: Bool

        public init(terminal: UUID, isOutside: Bool = false) {
            self.terminal = terminal
            self.isOutside = isOutside
        }
    }

    /// Inside a group, and as many others outside it.
    public static let maxMembers = 8
    /// In a project.
    public static let maxGroups = 16
    /// Characters in a name.
    public static let longestName = 100

    public let id: UUID
    public var name: String
    /// In the order they came.
    public var members: [Member]
    /// Of the node, with room for the longest text that it may have to show.
    public var frame: CGRect

    public init(id: UUID = UUID(), name: String, members: [Member], frame: CGRect) {
        self.id = id
        self.name = name
        self.members = members
        self.frame = frame
    }

    private enum Key: String, CodingKey {
        case id, name, members, x, y, width, height
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        func number(_ key: Key) throws -> Double { try container.decode(Double.self, forKey: key) }
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        members = try container.decode([Member].self, forKey: .members)
        frame = CGRect(x: try number(.x), y: try number(.y), width: try number(.width), height: try number(.height))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(members, forKey: .members)
        try container.encode(Double(frame.origin.x), forKey: .x)
        try container.encode(Double(frame.origin.y), forKey: .y)
        try container.encode(Double(frame.size.width), forKey: .width)
        try container.encode(Double(frame.size.height), forKey: .height)
    }

    public var inside: [UUID] { members.filter { !$0.isOutside }.map(\.terminal) }
    public var outside: [UUID] { members.filter(\.isOutside).map(\.terminal) }

    public func member(_ terminal: UUID) -> Member? { members.first { $0.terminal == terminal } }

    /// Whether the layout file takes it, next to these terminals. That no terminal is inside two of them is up to whoever has
    /// all of them.
    func isValid(among terminals: Set<UUID>) -> Bool {
        let ids = Set(members.map(\.terminal))
        return ids.count == members.count && terminals.isSuperset(of: ids) && (2...Self.maxMembers).contains(inside.count)
            && outside.count <= Self.maxMembers && !name.isEmpty && name.count <= Self.longestName
            && CanvasMetrics.accepts(frame)
    }

    static func areApart(_ groups: [CanvasGroup]) -> Bool {
        let inside = groups.flatMap(\.inside)
        return groups.count <= maxGroups && Set(groups.map(\.id)).count == groups.count && Set(inside).count == inside.count
    }

    /// From this terminal to the node: out of the middle of the side that faces it, and into the node from above or from below.
    public static func path(from terminal: CGRect, to node: CGRect) -> WirePath {
        let middle = CGPoint(x: node.midX, y: node.midY)
        guard middle.x < terminal.minX || middle.x > terminal.maxX else {
            let isBelow = middle.y >= terminal.midY
            let start = CGPoint(x: middle.x, y: isBelow ? terminal.maxY : terminal.minY)
            let end = CGPoint(x: middle.x, y: isBelow ? node.minY : node.maxY)
            let control = CGPoint(x: middle.x, y: (start.y + end.y) / 2)
            return WirePath(from: start, control: control, to: end, side: isBelow ? .bottom : .top)
        }
        let isToTheRight = middle.x > terminal.maxX
        let start = CGPoint(x: isToTheRight ? terminal.maxX : terminal.minX, y: terminal.midY)
        let side = isToTheRight ? WirePort.Side.right : .left
        guard start.y < node.minY || start.y > node.maxY else {
            let end = CGPoint(x: isToTheRight ? node.minX : node.maxX, y: middle.y)
            return WirePath(from: start, control: CGPoint(x: (start.x + end.x) / 2, y: start.y), to: end, side: side)
        }
        let isAbove = start.y < node.minY
        // Those of the two sides do not end in the same point.
        let end = CGPoint(x: middle.x + (isToTheRight ? -apart : apart), y: isAbove ? node.minY : node.maxY)
        let hang = isAbove ? (end.y - start.y) * sag : 0
        return WirePath(from: start, control: CGPoint(x: end.x, y: start.y + hang), to: end, side: side)
    }

    private static let apart: CGFloat = 5
    /// How much of the way down the line goes before it turns.
    private static let sag: CGFloat = 0.43
}

extension CanvasModel {
    public var groups: [CanvasGroup] { document.groups }

    public func group(_ id: UUID?) -> CanvasGroup? { document.groups.first { $0.id == id } }

    /// The one that has this terminal inside. It may be outside of others.
    public func group(around terminal: UUID) -> CanvasGroup? { document.groups.first { $0.inside.contains(terminal) } }

    /// The first number that no group has.
    public var suggestedGroupName: String {
        let taken = Set(document.groups.map(\.name))
        return (1...).lazy.map { "Grupo \($0)" }.first { !taken.contains($0) } ?? ""
    }

    /// The node goes to the free place that is nearest to the middle of the terminals inside. `nil` when a rule of the groups is
    /// in the way, or when one of the terminals has no place here.
    public func addGroup(
        _ id: UUID = UUID(), name: String, members: [CanvasGroup.Member], nodeSize: CGSize
    ) -> CanvasGroup? {
        let inside = Set(members.filter { !$0.isOutside }.map(\.terminal))
        let frames = document.nodes.filter { $0.isTerminal && inside.contains($0.id) }.map(\.frame)
        guard let around = Self.union(frames) else { return nil }
        let group = CanvasGroup(
            id: id, name: name, members: members,
            frame: Self.freePlace(of: nodeSize, near: CGPoint(x: around.midX, y: around.midY), among: items)
        )
        guard group.isValid(among: terminals), CanvasGroup.areApart(document.groups + [group]) else { return nil }
        document.groups.append(group)
        return group
    }

    /// What is in the group now, in place of what was. The middle of the node stays. Returns `false` when nothing changed, or
    /// when a rule of the groups is in the way.
    @discardableResult
    public func setGroup(_ id: UUID, name: String, members: [CanvasGroup.Member], nodeSize: CGSize) -> Bool {
        guard let i = document.groups.firstIndex(where: { $0.id == id }) else { return false }
        var group = document.groups[i]
        group.name = name
        group.members = members
        group.frame = CGRect(
            x: group.frame.midX - nodeSize.width / 2, y: group.frame.midY - nodeSize.height / 2,
            width: nodeSize.width, height: nodeSize.height
        )
        var all = document.groups
        all[i] = group
        guard all != document.groups, group.isValid(among: terminals), CanvasGroup.areApart(all) else { return false }
        document.groups = all
        return true
    }

    /// `true` if it was there.
    @discardableResult
    public func removeGroup(_ id: UUID) -> Bool {
        guard document.groups.contains(where: { $0.id == id }) else { return false }
        document.groups.removeAll { $0.id == id }
        forget(group: id)
        return true
    }

    /// Of those that wait too.
    private var terminals: Set<UUID> { Set(savedDocument.nodes.filter(\.isTerminal).map(\.id)) }

    /// The nearest one, from middle to middle, that touches nothing. The nearest place always touches the edge of something, or is
    /// the one that was asked for.
    static func freePlace(of size: CGSize, near middle: CGPoint, among occupied: [CGRect]) -> CGRect {
        let margin: CGFloat = 20
        let wanted = CGPoint(x: middle.x - size.width / 2, y: middle.y - size.height / 2)
        let taken = occupied.map { $0.insetBy(dx: -margin, dy: -margin) }
        let xs = [wanted.x] + taken.flatMap { [$0.minX - size.width, $0.maxX] }
        let ys = [wanted.y] + taken.flatMap { [$0.minY - size.height, $0.maxY] }
        var best: (frame: CGRect, distance: CGFloat)?
        for x in xs {
            for y in ys {
                let frame = CGRect(origin: CGPoint(x: x, y: y), size: size), distance = hypot(x - wanted.x, y - wanted.y)
                guard best.map({ distance < $0.distance }) ?? true, CanvasMetrics.accepts(frame),
                      taken.allSatisfy({ !overlaps($0, frame) }) else { continue }
                best = (frame, distance)
            }
        }
        // In whole points, so that it is sharp at its real size.
        let origin = best?.frame.origin ?? wanted
        return CGRect(origin: CGPoint(x: origin.x.rounded(), y: origin.y.rounded()), size: size)
    }
}
