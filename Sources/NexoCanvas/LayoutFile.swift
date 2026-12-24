import Foundation
import NexoStorage

public enum LayoutReadResult: Equatable, Sendable {
    case missing
    case current(CanvasDocument)
    case recovered(previous: CanvasDocument?)
    case newerVersion
}

/// No path inside: the error may end up in a log or on the screen.
public enum LayoutError: Error {
    case noPermissionOrSpace
    case newerVersion
}

private let readLimit = 8 * 1024 * 1024
private let positionLimit: CGFloat = 1_000_000
private let sizeLimit: CGFloat = 100_000

public struct LayoutFile: Sendable {
    private let folder: PrivateFolder
    private let id: UUID

    public init(base: URL, id: UUID) {
        folder = PrivateFolder(base).subfolder("projects")
        self.id = id
    }

    private var current: String { "\(id.uuidString.lowercased()).json" }
    private var previous: String { current + ".previous" }

    private enum Contents {
        case missing
        case unreadable
        case corrupted
        case newer
        case valid(CanvasDocument, Data)
    }

    public func read() -> LayoutReadResult {
        switch examine(current) {
        case .missing:
            if let document = previousCopy() { return .recovered(previous: document) }
            return .missing
        case .unreadable:
            // A read failure does not prove damage: the file stays where it is.
            return .recovered(previous: previousCopy())
        case .corrupted:
            folder.setAside(current)
            return .recovered(previous: previousCopy())
        case .newer:
            return .newerVersion
        case .valid(let document, _):
            return .current(document)
        }
    }

    public func write(_ d: CanvasDocument) throws {
        // What `read` would call corrupted must not replace a good file.
        guard isValid(d) else { throw LayoutError.noPermissionOrSpace }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let encoded = try? encoder.encode(d), encoded.count <= readLimit else {
            throw LayoutError.noPermissionOrSpace
        }

        var currentBytes: Data?
        switch examine(current) {
        case .newer: throw LayoutError.newerVersion
        case .unreadable: throw LayoutError.noPermissionOrSpace
        case .valid(_, let bytes): currentBytes = bytes
        case .missing, .corrupted: break
        }

        do {
            if let currentBytes { try folder.write(previous, currentBytes) }
            try folder.write(current, encoded)
        } catch {
            throw LayoutError.noPermissionOrSpace
        }
    }

    /// What an interrupted write left behind. Call it only before this window writes anything.
    public func removeLeftovers() {
        folder.removeLeftovers()
    }

    private func previousCopy() -> CanvasDocument? {
        if case .valid(let document, _) = examine(previous) { return document }
        return nil
    }

    private func examine(_ name: String) -> Contents {
        let data: Data
        switch folder.read(name, limit: readLimit) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .invalid: return .corrupted
        case .data(let contents): data = contents
        }

        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { return .corrupted }
        if header.version > CanvasDocument.currentVersion { return .newer }
        guard let document = try? decoder.decode(CanvasDocument.self, from: data), isValid(document) else {
            return .corrupted
        }
        return .valid(document, data)
    }

    private func isValid(_ d: CanvasDocument) -> Bool {
        guard d.id == id, d.version >= 1, d.version <= CanvasDocument.currentVersion,
              Set(d.nodes.map(\.terminal)).count == d.nodes.count
        else { return false }
        return d.nodes.allSatisfy { node in
            let origin = node.frame.origin
            let size = node.frame.size
            // Comparisons with NaN and infinity are false here.
            return abs(origin.x) <= positionLimit && abs(origin.y) <= positionLimit
                && size.width > 0 && size.width <= sizeLimit
                && size.height > 0 && size.height <= sizeLimit
        }
    }
}
