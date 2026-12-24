import Foundation

public enum StoredReadResult<Document> {
    case missing
    case current(Document)
    case recovered(previous: Document?)
    case newerVersion
}

extension StoredReadResult: Equatable where Document: Equatable {}
extension StoredReadResult: Sendable where Document: Sendable {}

/// No path inside: the error may end up in a log or on the screen.
public enum StoredFileError: Error {
    case noPermissionOrSpace
    case newerVersion
}

private let readLimit = 8 * 1024 * 1024

private struct Header: Decodable {
    var version: Int
}

/// A JSON file with a version, only for this user. Each write is atomic and keeps the previous copy, and nothing read from
/// it is trusted before `isValid`.
struct StoredFile<Document: Codable & Sendable>: Sendable {
    private let base: URL
    private let folder: URL
    private let current: String
    private let currentVersion: Int
    private let isValid: @Sendable (Document) -> Bool

    private var previous: String { current + ".previous" }
    private var corrupted: String { current + ".corrupted" }

    /// Without `subfolder`, the file is right in the base.
    init(
        base: URL, subfolder: String? = nil, name: String, currentVersion: Int,
        isValid: @escaping @Sendable (Document) -> Bool
    ) {
        self.base = base
        folder = subfolder.map { base.appendingPathComponent($0, isDirectory: false) } ?? base
        current = folder.appendingPathComponent(name).path
        self.currentVersion = currentVersion
        self.isValid = isValid
    }

    private enum Contents {
        case missing
        case unreadable
        case corrupted
        case newer
        case valid(Document, Data)
    }

    func read() -> StoredReadResult<Document> {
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

    func write(_ document: Document) throws {
        // What `read` would call corrupted must not replace a good file.
        guard isValid(document) else { throw StoredFileError.noPermissionOrSpace }
        try prepare(base.path)
        try prepare(folder.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let encoded = try? encoder.encode(document), encoded.count <= readLimit else {
            throw StoredFileError.noPermissionOrSpace
        }

        var currentBytes: Data?
        switch examine(current) {
        case .newer: throw StoredFileError.newerVersion
        case .unreadable: throw StoredFileError.noPermissionOrSpace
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

    private func previousCopy() -> Document? {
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

        let decoder = JSONDecoder()
        // So that a NaN is a bad value like any other, and not the end of the file.
        decoder.allowsJSON5 = true
        guard let header = try? decoder.decode(Header.self, from: data) else { return .corrupted }
        if header.version > currentVersion { return .newer }
        guard let document = try? decoder.decode(Document.self, from: data), isValid(document) else {
            return .corrupted
        }
        return .valid(document, data)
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
                throw StoredFileError.noPermissionOrSpace
            }
            guard lstat(path, &info) == 0 else { throw StoredFileError.noPermissionOrSpace }
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw StoredFileError.noPermissionOrSpace }
        restrict(path)
    }

    private func writeTemporary(_ data: Data) throws -> String {
        let path = folder.appendingPathComponent(".\(UUID().uuidString).tmp").path
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw StoredFileError.noPermissionOrSpace }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            // The umask may have removed owner bits.
            guard fchmod(descriptor, 0o600) == 0 else { throw StoredFileError.noPermissionOrSpace }
            try file.write(contentsOf: data)
            guard fsync(descriptor) == 0 else { throw StoredFileError.noPermissionOrSpace }
        } catch {
            unlink(path)
            throw StoredFileError.noPermissionOrSpace
        }
        return path
    }

    private func move(_ origin: String, to destination: String) throws {
        guard rename(origin, destination) == 0 else { throw StoredFileError.noPermissionOrSpace }
    }
}
