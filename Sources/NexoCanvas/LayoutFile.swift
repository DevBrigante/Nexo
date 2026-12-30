import Foundation
import NexoStorage

public enum LayoutReadResult: Equatable, Sendable {
    case missing
    case current(CanvasDocument)
    /// Without the places that were damaged, and how many they were.
    case partial(CanvasDocument, lost: Int)
    /// Nothing in the file can be used. With the previous copy, when that one can.
    case damaged(previous: CanvasDocument?)
    /// The system refused to read what may be a good layout, also after a few tries.
    case unreadable
    case newerVersion
}

/// No path inside: the error may end up in a log or on the screen.
public enum LayoutError: Error {
    case noPermissionOrSpace
    case newerVersion
}

private let readLimit = 8 * 1024 * 1024
private let maxRetries = 4

public struct LayoutFile: Sendable {
    private let folder: PrivateFolder
    private let id: UUID
    private let pause: @Sendable () -> Void

    public init(base: URL, id: UUID) {
        self.init(base: base, id: id) { usleep(50_000) }
    }

    /// `pause` comes before asking again for what the system refused to read.
    init(base: URL, id: UUID, pause: @escaping @Sendable () -> Void) {
        folder = PrivateFolder(base).subfolder("projects")
        self.id = id
        self.pause = pause
    }

    private var current: String { "\(id.uuidString.lowercased()).json" }
    private var previous: String { current + ".previous" }
    private var corrupted: String { current + ".corrupted" }

    private enum Contents {
        case missing
        case unreadable
        /// `nil` when it is a link, not a file, or too large.
        case damaged(Data?)
        case newer
        case valid(CanvasDocument, Data, lost: Int)
    }

    /// Changes nothing on the disk: what to do about a damaged file is up to the person.
    public func read() -> LayoutReadResult {
        let isMissing: Bool
        var retriesLeft = maxRetries
        func mayRetry() -> Bool {
            guard retriesLeft > 0 else { return false }
            retriesLeft -= 1
            pause()
            return true
        }
        switch examine(current, retry: mayRetry) {
        case .newer: return .newerVersion
        // It does not prove damage.
        case .unreadable: return .unreadable
        case .valid(let document, _, let lost):
            return lost == 0 ? .current(document) : .partial(document, lost: lost)
        case .missing: isMissing = true
        case .damaged: isMissing = false
        }
        switch examine(previous, retry: mayRetry) {
        case .newer: return .newerVersion
        // It may be the only good one left.
        case .unreadable: return .unreadable
        case .valid(let document, _, _): return .damaged(previous: document)
        case .missing where isMissing: return .missing
        case .missing, .damaged: return .damaged(previous: nil)
        }
    }

    /// A damaged file does not get lost when another takes its place: it stays next to it, as `.corrupted`.
    public func write(_ d: CanvasDocument) throws {
        // What `read` would not accept must not replace a good file.
        guard isValid(d) else { throw LayoutError.noPermissionOrSpace }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let encoded = try? encoder.encode(d), encoded.count <= readLimit else {
            throw LayoutError.noPermissionOrSpace
        }

        let existing = examine(current)
        if case .newer = existing { throw LayoutError.newerVersion }
        if case .newer = examine(previous) { throw LayoutError.newerVersion }
        do {
            switch existing {
            case .missing, .newer: break
            // A read failure does not prove damage: the file stays where it is.
            case .unreadable: throw LayoutError.noPermissionOrSpace
            case .valid(_, let bytes, lost: 0): try folder.write(previous, bytes)
            // A copy: without space on the disk, nothing leaves its place.
            case .valid(_, let bytes, _), .damaged(let bytes?): try folder.write(corrupted, bytes)
            case .damaged(nil): folder.setAside(current)
            }
            try folder.write(current, encoded)
        } catch {
            throw LayoutError.noPermissionOrSpace
        }
    }

    /// What an interrupted write left behind. Call it only before this window writes anything.
    public func removeLeftovers() {
        folder.removeLeftovers()
    }

    private func examine(_ name: String, retry: () -> Bool = { false }) -> Contents {
        let data: Data
        switch folder.read(name, limit: readLimit, retry: retry) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .invalid: return .damaged(nil)
        case .data(let contents): data = contents
        }
        // Foundation's JSON5 reader ends the process on bytes that are not UTF-8, and `try?` does not catch that.
        guard String(validating: data, as: UTF8.self) != nil else { return .damaged(data) }

        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        // So that a NaN is a bad value like any other, and not the end of the file.
        decoder.allowsJSON5 = true
        guard let header = try? decoder.decode(Header.self, from: data), header.version >= 1 else { return .damaged(data) }
        if header.version > CanvasDocument.currentVersion { return .newer }
        switch header.version {
        // Version 2 added optional areas and more kinds of nodes to the same record, version 3, optional wires, version 4,
        // the file of a node, and version 5, optional groups.
        case 1, 2, 3, 4, 5: return readPlaces(data, with: decoder)
        default: return .damaged(data)
        }
    }

    private func readPlaces(_ data: Data, with decoder: JSONDecoder) -> Contents {
        /// A bad place, camera, area, wire or group takes only itself away.
        struct Lenient<Value: Decodable>: Decodable {
            var value: Value?
            init(from decoder: any Decoder) { value = try? Value(from: decoder) }
        }
        struct Body: Decodable {
            var id: UUID
            var nodes: [Lenient<CanvasNode>]
            var camera: Lenient<SavedCamera>?
            var areas: Lenient<[Lenient<CanvasArea>]>?
            var activeArea: Lenient<UUID>?
            var wires: Lenient<[Lenient<CanvasWire>]>?
            var groups: Lenient<[Lenient<CanvasGroup>]>?
        }
        guard let body = try? decoder.decode(Body.self, from: data), body.id == id else { return .damaged(data) }

        let good = body.nodes.compactMap(\.value).filter { CanvasMetrics.accepts($0.frame) }
        // A terminal has more to lose than something with its id that this build cannot show.
        let terminals = Set(good.filter(\.isTerminal).map(\.id))
        var ids: Set<UUID> = []
        var nodes = good.filter { ($0.isTerminal || !terminals.contains($0.id)) && ids.insert($0.id).inserted }
        var known: Set<UUID> = [], keys: Set<CanvasArea.Key> = []
        let areas = (body.areas?.value ?? []).compactMap(\.value).filter { area in
            area.isValid && !known.contains(area.id) && keys.insert(area.key).inserted && known.insert(area.id).inserted
        }
        // The terminals of an area that did not come back stay in their place, now in the area of the project.
        for i in nodes.indices where nodes[i].area.map(known.contains) == false { nodes[i].area = nil }
        // A wire is easy to make again, and none of them is told as lost: that is for the places.
        let placed = Set(nodes.filter(\.isTerminal).map(\.id))
        var pairs: Set<Set<UUID>> = [], wireIDs: Set<UUID> = []
        let wires = (body.wires?.value ?? []).compactMap(\.value).filter { wire in
            wire.isValid(among: placed) && !wireIDs.contains(wire.id) && pairs.insert(wire.pair).inserted
                && wireIDs.insert(wire.id).inserted
        }
        // The same goes for a group. One that lost a terminal goes on with the others.
        var groups: [CanvasGroup] = []
        for var group in (body.groups?.value ?? []).compactMap(\.value) {
            group.members.removeAll { !placed.contains($0.terminal) }
            if group.isValid(among: placed), CanvasGroup.areApart(groups + [group]) { groups.append(group) }
        }
        // Whatever version it was, this one is what the next write makes.
        let document = CanvasDocument(
            id: id, nodes: nodes, camera: body.camera?.value, areas: areas,
            activeArea: body.activeArea?.value.flatMap { known.contains($0) ? $0 : nil }, wires: wires, groups: groups
        )
        return .valid(document, data, lost: body.nodes.count - nodes.count)
    }

    private func isValid(_ d: CanvasDocument) -> Bool {
        guard d.id == id, d.version == CanvasDocument.currentVersion,
              Set(d.nodes.map(\.id)).count == d.nodes.count, d.nodes.allSatisfy({ CanvasMetrics.accepts($0.frame) }),
              Set(d.areas.map(\.key)).count == d.areas.count, d.areas.allSatisfy(\.isValid)
        else { return false }
        let terminals = Set(d.nodes.filter(\.isTerminal).map(\.id))
        guard Set(d.wires.map(\.id)).count == d.wires.count, Set(d.wires.map(\.pair)).count == d.wires.count,
              d.wires.allSatisfy({ $0.isValid(among: terminals) }), d.groups.allSatisfy({ $0.isValid(among: terminals) }),
              CanvasGroup.areApart(d.groups)
        else { return false }
        let known = Set(d.areas.map(\.id)), used = Set(d.nodes.compactMap(\.area))
        guard known.count == d.areas.count, known.isSuperset(of: used) else { return false }
        return d.activeArea.map(known.contains) != false
    }
}
