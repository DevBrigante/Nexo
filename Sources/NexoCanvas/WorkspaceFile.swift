import Foundation
import NexoStorage

public enum WorkspaceReadResult: Equatable, Sendable {
    case missing
    case current(WorkspaceList)
    /// The file cannot be used. With the previous copy, when that one can.
    case recovered(previous: WorkspaceList?)
    /// The system refused to read what may be a good list, so nothing is known of it yet. With the previous copy, when that
    /// one can be read.
    case unreadable(previous: WorkspaceList?)
    case newerVersion
}

/// No path inside: the error may end up in a log or on the screen.
public enum WorkspaceError: Error {
    case noPermissionOrSpace
    case newerVersion
}

/// `workspaces.json`. The only place with the folder of each project.
public struct WorkspaceFile: Sendable {
    private static let current = "workspaces.json"
    private static let previous = current + ".previous"
    private static let readLimit = 8 * 1024 * 1024

    private let folder: PrivateFolder

    public init(base: URL) {
        folder = PrivateFolder(base)
    }

    private enum Contents {
        case missing
        case unreadable
        case damaged
        case newer
        case valid(WorkspaceList, Data)

        var isUnreadable: Bool { if case .unreadable = self { true } else { false } }
        var isNewer: Bool { if case .newer = self { true } else { false } }
    }

    /// A damaged file goes away to `.corrupted`. A read failure does not prove damage, and that file stays where it is.
    public func read() -> WorkspaceReadResult {
        let current = examine(Self.current)
        switch current {
        case .newer: return .newerVersion
        case .valid(let list, _): return .current(list)
        case .missing, .damaged, .unreadable: break
        }
        let previous = examine(Self.previous)
        // It may be the only good one left, and nothing changes. The file that could not be read may still be good too.
        if previous.isNewer, !current.isUnreadable { return .newerVersion }
        if case .damaged = current { folder.setAside(Self.current) }
        let copy: WorkspaceList?
        switch previous {
        case .valid(let list, _): copy = list
        // It may be the only good one left.
        case .unreadable: return .unreadable(previous: nil)
        case .missing, .damaged, .newer: copy = nil
        }
        switch current {
        case .unreadable: return .unreadable(previous: copy)
        case .missing where copy == nil: return .missing
        default: return .recovered(previous: copy)
        }
    }

    public func write(_ list: WorkspaceList) throws(WorkspaceError) {
        // What `read` would not accept must not replace a good file.
        guard list.isValid else { throw .noPermissionOrSpace }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let encoded = try? encoder.encode(list), encoded.count <= Self.readLimit else { throw .noPermissionOrSpace }
        let existing = examine(Self.current)
        switch existing {
        case .newer: throw .newerVersion
        // As in `read`.
        case .missing, .damaged, .valid: if examine(Self.previous).isNewer { throw .newerVersion }
        case .unreadable: break
        }
        do {
            switch existing {
            case .missing, .newer: break
            case .unreadable: throw WorkspaceError.noPermissionOrSpace
            case .damaged: folder.setAside(Self.current)
            case .valid(_, let bytes): try folder.write(Self.previous, bytes)
            }
            try folder.write(Self.current, encoded)
        } catch {
            throw .noPermissionOrSpace
        }
    }

    /// What an interrupted write left behind. Call it only before this window writes anything.
    public func removeLeftovers() {
        folder.removeLeftovers()
    }

    private func examine(_ name: String) -> Contents {
        let data: Data
        switch folder.read(name, limit: Self.readLimit) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .invalid: return .damaged
        case .data(let contents): data = contents
        }
        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { return .damaged }
        if header.version > WorkspaceList.currentVersion { return .newer }
        switch header.version {
        case 1:
            struct Version1: Decodable { var workspaces: [Workspace] }
            struct Removed: Decodable { var removed: [Entry] }
            /// One by one, so that a wrong one takes only itself.
            struct Entry: Decodable {
                let workspace: Workspace?
                init(from decoder: any Decoder) { workspace = try? Workspace(from: decoder) }
            }
            guard let body = try? decoder.decode(Version1.self, from: data) else { return .damaged }
            // The list is good without them.
            let removed = (try? decoder.decode(Removed.self, from: data))?.removed.compactMap(\.workspace) ?? []
            let list = WorkspaceList(body.workspaces, removed: removed)
            return list.isValid ? .valid(list, data) : .damaged
        default: return .damaged
        }
    }
}
