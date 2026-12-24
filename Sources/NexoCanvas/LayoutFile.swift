import Foundation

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
    private let base: URL
    private let id: UUID

    public init(base: URL, id: UUID) {
        self.base = base
        self.id = id
    }

    private var folder: URL { base.appendingPathComponent("projects", isDirectory: false) }
    private var current: String { folder.appendingPathComponent("\(id.uuidString.lowercased()).json").path }
    private var previous: String { current + ".previous" }
    private var corrupted: String { current + ".corrupted" }

    private enum Contents {
        case missing
        case unreadable
        case corrupted
        case newer
        case valid(CanvasDocument, Data)
    }

    public func read() -> LayoutReadResult {
        // A folder replaced by a link is left untouched.
        if isLink(base.path) || isLink(folder.path) { return .recovered(previous: nil) }
        switch examine(current) {
        case .missing:
            if let document = previousCopy() { return .recovered(previous: document) }
            return .missing
        case .unreadable:
            // A read failure does not prove damage: the file stays where it is.
            return .recovered(previous: previousCopy())
        case .corrupted:
            if rename(current, corrupted) == 0 { restrict(corrupted) }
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
        try prepare(base.path)
        try prepare(folder.path)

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

        let temporary = try writeTemporary(encoded)
        // After the rename the temporary file is gone, and the unlink does nothing.
        defer { unlink(temporary) }
        if let currentBytes {
            let copy = try writeTemporary(currentBytes)
            defer { unlink(copy) }
            try move(copy, to: previous)
        }
        try move(temporary, to: current)
    }

    private func previousCopy() -> CanvasDocument? {
        if case .valid(let document, _) = examine(previous) { return document }
        return nil
    }

    private func examine(_ path: String) -> Contents {
        // O_NONBLOCK: a FIFO in place of the file must not block the open.
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case ELOOP: return .corrupted
            default: return .unreadable
            }
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .unreadable }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= readLimit else { return .corrupted }
        let data: Data
        do {
            data = try file.read(upToCount: readLimit + 1) ?? Data()
        } catch {
            return .unreadable
        }
        guard data.count <= readLimit else { return .corrupted }

        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        // So that a NaN is a bad value like any other, and not the end of the file.
        decoder.allowsJSON5 = true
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

    private func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }

    /// Only removes group and other bits; what the owner does not have stays that way.
    private func restrict(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK, info.st_mode & 0o077 != 0
        else { return }
        chmod(path, info.st_mode & 0o7700)
    }

    private func prepare(_ path: String) throws {
        var info = stat()
        if lstat(path, &info) != 0 {
            do {
                try FileManager.default.createDirectory(
                    atPath: path, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw LayoutError.noPermissionOrSpace
            }
            guard lstat(path, &info) == 0 else { throw LayoutError.noPermissionOrSpace }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw LayoutError.noPermissionOrSpace }
        restrict(path)
    }

    private func writeTemporary(_ data: Data) throws -> String {
        let path = folder.appendingPathComponent(".\(UUID().uuidString).tmp").path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw LayoutError.noPermissionOrSpace }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            // The umask may have removed owner bits.
            guard fchmod(descriptor, 0o600) == 0 else { throw LayoutError.noPermissionOrSpace }
            try file.write(contentsOf: data)
            guard fsync(descriptor) == 0 else { throw LayoutError.noPermissionOrSpace }
        } catch {
            unlink(path)
            throw LayoutError.noPermissionOrSpace
        }
        return path
    }

    private func move(_ origin: String, to destination: String) throws {
        guard rename(origin, destination) == 0 else { throw LayoutError.noPermissionOrSpace }
    }
}
