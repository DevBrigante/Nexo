import Foundation

/// A folder only this user can open. Every file goes in whole or not at all, and a symbolic link is never followed.
public struct PrivateFolder: Sendable {
    public enum ReadResult: Equatable, Sendable {
        case missing
        /// The system refused. That does not prove damage.
        case unreadable
        /// A link, something that is not a file, or too large.
        case invalid
        case data(Data)
    }

    /// No path inside: the error may end up in a log or on the screen.
    public struct WriteError: Error {
        let reason: Int32
        init(_ reason: Int32 = errno) { self.reason = reason }
        init(_ error: any Error) {
            let error = error as NSError
            let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError ?? error
            if cause.domain == NSPOSIXErrorDomain {
                reason = Int32(cause.code)
            } else if error.domain == NSCocoaErrorDomain, error.code == NSFileWriteOutOfSpaceError {
                reason = ENOSPC
            } else if error.domain == NSCocoaErrorDomain,
                      error.code == NSFileReadNoPermissionError || error.code == NSFileWriteNoPermissionError {
                reason = EACCES
            } else {
                reason = errno
            }
        }
    }

    /// What the disk may refuse in the middle of a write. The tests have their own.
    struct Disk: Sendable {
        var write: @Sendable (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }
        var sync: @Sendable (Int32) -> Int32 = { fsync($0) }
        var fullSync: @Sendable (Int32) -> Int32 = { fcntl($0, F_FULLFSYNC) }
        var now: @Sendable () -> Date = { Date() }
        var swap: @Sendable (String, String) -> Int32 = { renamex_np($0, $1, UInt32(RENAME_SWAP)) }
        var rename: @Sendable (_ from: String, _ to: String) -> Int32 = { Darwin.rename($0, $1) }
    }

    var disk = Disk()

    /// Only what has both is left over from a write: a file of the person may have the same ending.
    private static let temporaryPrefix = ".", temporarySuffix = ".tmp"

    private let url: URL
    /// The folders above this one that are ours too, from the outside in, and this one.
    private let chain: [String]

    public init(_ url: URL) {
        self.init(url, below: [])
    }

    private init(_ url: URL, below owners: [String]) {
        self.url = url
        chain = owners + [url.path]
    }

    public func subfolder(_ name: String) -> PrivateFolder {
        var folder = PrivateFolder(url.appendingPathComponent(name, isDirectory: false), below: chain)
        folder.disk = disk
        return folder
    }

    private func path(_ name: String) -> String { url.appendingPathComponent(name, isDirectory: false).path }

    // MARK: Reading

    public func read(_ name: String, limit: Int) -> ReadResult { read(name, limit: limit) { _ in true } }

    /// The same, only of a file that is of this user, that no other can open and that does not run, as `write` leaves it. Another
    /// one is `invalid`.
    public func readOwn(_ name: String, limit: Int) -> ReadResult {
        read(name, limit: limit) { $0.st_uid == getuid() && $0.st_mode & 0o177 == 0 }
    }

    /// What `accepts` sees is of the file that is read, whatever comes to its name meanwhile.
    private func read(_ name: String, limit: Int, accepts: (stat) -> Bool) -> ReadResult {
        guard !isLinked else { return .unreadable }
        // O_NONBLOCK: a FIFO in place of the file must not block the open.
        let descriptor = open(path(name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT: return .missing
            case ELOOP: return .invalid
            default: return .unreadable
            }
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .unreadable }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit, accepts(info) else { return .invalid }
        do {
            let data = try file.read(upToCount: limit + 1) ?? Data()
            return data.count <= limit ? .data(data) : .invalid
        } catch {
            return .unreadable
        }
    }

    /// The same, once more each time the system refuses, for as long as `retry` says so. It may wait before answering.
    public func read(_ name: String, limit: Int, retry: () -> Bool) -> ReadResult {
        while true {
            let result = read(name, limit: limit)
            guard case .unreadable = result, retry() else { return result }
        }
    }

    /// The names of what is in the folder. Empty when it does not exist, and also when the system refuses.
    public func names() -> [String] { readNames() ?? [] }

    /// `nil` when the system refuses, which says nothing about what is there.
    public func readNames() -> [String]? {
        guard !isLinked else { return nil }
        do {
            return try FileManager.default.contentsOfDirectory(atPath: url.path)
        } catch {
            var info = stat()
            return lstat(url.path, &info) != 0 && errno == ENOENT ? [] : nil
        }
    }

    /// The size of each file in the folder, and nothing about what else is there. `nil` as in `readNames`.
    public func readSizes() -> [String: UInt64]? {
        guard let names = readNames() else { return nil }
        return names.reduce(into: [:]) { $0[$1] = readSize(of: $1) }
    }

    /// `nil` when it is not a file, or not there.
    public func readSize(of name: String) -> UInt64? {
        var info = stat()
        guard !isLinked, lstat(path(name), &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return UInt64(info.st_size)
    }

    /// Where a file is, for a program that has to open it by itself. `nil` when it is not a file of ours, or not there.
    public func location(of name: String) -> URL? {
        var info = stat()
        guard !isLinked, lstat(path(name), &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { return nil }
        return url.appendingPathComponent(name, isDirectory: false)
    }

    // MARK: Writing

    public func write(_ name: String, _ data: Data) throws(WriteError) {
        try write(name) { try disk.write($0, data) }
    }

    /// Why a file of the person did not come in. No path inside, as in `WriteError`.
    public enum CopyError: Error, Equatable, Sendable {
        case missing
        /// A link, a folder or something else that is not a file.
        case notAFile
        case denied
        case tooLarge
        case failed
    }

    /// Brings in a copy of a file from anywhere, and tells its size. A link in the place of the file is not followed, and one
    /// that grows past the limit halfway leaves nothing behind.
    public func write(_ name: String, copyOf source: String, limit: UInt64) throws(CopyError) -> UInt64 {
        // O_NONBLOCK: a FIFO in place of the file must not block the open.
        let descriptor = open(source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw .missing
            case ELOOP, ENXIO, EOPNOTSUPP: throw .notAFile
            case EACCES, EPERM: throw .denied
            default: throw .failed
            }
        }
        let original = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw .failed }
        guard info.st_mode & S_IFMT == S_IFREG else { throw .notAFile }
        guard info.st_size <= limit else { throw .tooLarge }
        var size: UInt64 = 0
        do {
            try write(name) { file in
                while let piece = try original.read(upToCount: 256 << 10), !piece.isEmpty {
                    size += UInt64(piece.count)
                    guard size <= limit else { throw CopyError.tooLarge }
                    try disk.write(file, piece)
                }
            }
        } catch {
            throw size > limit ? .tooLarge : .failed
        }
        return size
    }

    private func write(_ name: String, _ body: (FileHandle) throws -> Void) throws(WriteError) {
        try prepare()
        let temporary = path(Self.temporaryPrefix + UUID().uuidString + Self.temporarySuffix)
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw WriteError() }
        // After the rename the temporary file is gone, and the unlink does nothing.
        defer { unlink(temporary) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try body(file)
        } catch {
            throw WriteError(error)
        }
        // The umask may have removed owner bits.
        guard fchmod(descriptor, 0o600) == 0, disk.sync(descriptor) == 0, disk.rename(temporary, path(name)) == 0
        else { throw WriteError() }
        // The new name too. Some disks do not know how, and the file is already whole.
        let folder = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { return }
        fsync(folder)
        close(folder)
    }

    /// Creates the folder with 0700. In one that already exists, only removes the access of others.
    public func prepare() throws(WriteError) {
        for folder in chain {
            var info = stat()
            if lstat(folder, &info) != 0 {
                do {
                    try FileManager.default.createDirectory(
                        atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
                    )
                } catch {
                    throw WriteError(error)
                }
                guard lstat(folder, &info) == 0 else { throw WriteError() }
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw WriteError() }
            Self.restrict(folder)
        }
    }

    /// The folder itself, ready for a program that keeps its own files there. It has to be of this user, and closed to others.
    public func claim() throws(WriteError) -> URL {
        try prepare()
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw WriteError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o7777 == 0o700 else { throw WriteError(EACCES) }
        return URL(fileURLWithPath: url.path, isDirectory: true)
    }

    /// Time Machine leaves the folder out. It has to exist.
    public func excludeFromBackup() {
        guard !isLinked else { return }
        var folder = URL(fileURLWithPath: url.path, isDirectory: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    /// Keeps a damaged file next to the good ones, as `.corrupted` if there is no other name for it. False when it did not move.
    @discardableResult
    public func setAside(_ name: String, as other: String? = nil) -> Bool {
        let corrupted = path(other ?? name + ".corrupted")
        guard !isLinked, rename(path(name), corrupted) == 0 else { return false }
        Self.restrict(corrupted)
        return true
    }

    /// False when it is still there, or may be. Removing what is not there is not a failure.
    @discardableResult
    public func remove(_ name: String) -> Bool {
        !isLinked && (unlink(path(name)) == 0 || errno == ENOENT)
    }

    private static let removedPrefix = ".removed-"

    /// Takes away a folder inside this one, with all it has. It loses its name first, so that it never comes back by half. What
    /// a link in there points to stays. False when the folder is still there, or may be.
    @discardableResult
    public func removeSubfolder(_ name: String) -> Bool {
        guard !isLinked else { return false }
        var info = stat()
        guard lstat(path(name), &info) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR else { return false }
        let removed = path(Self.removedPrefix + UUID().uuidString)
        guard disk.rename(path(name), removed) == 0 else { return false }
        try? FileManager.default.removeItem(atPath: removed)
        return true
    }

    /// What an interrupted write left behind, which may have terminal text. Only while nobody else is writing here.
    public func removeLeftovers() {
        for name in names() where name.hasPrefix(Self.temporaryPrefix) && name.hasSuffix(Self.temporarySuffix) { remove(name) }
    }

    /// The same, for what `removeSubfolder` did not finish. False when some of it is still there, or may be.
    @discardableResult
    public func removeRemovedSubfolders() -> Bool {
        guard let names = readNames() else { return false }
        for name in names where Self.isRemoved(name) { try? FileManager.default.removeItem(atPath: path(name)) }
        return readNames()?.contains(where: Self.isRemoved) == false
    }

    /// Exactly what `removeSubfolder` makes. Anything else with that start is of somebody else.
    private static func isRemoved(_ name: String) -> Bool {
        let id = String(name.dropFirst(removedPrefix.count))
        return name.hasPrefix(removedPrefix) && UUID(uuidString: id)?.uuidString == id
    }

    /// `removeSubfolder` for what cannot stay on the disk even without its name. False when something of it is there, or of
    /// another that was removed before: nobody knows any more which one it was.
    public func eraseSubfolder(_ name: String) -> Bool {
        let hasLostItsName = removeSubfolder(name)
        return removeRemovedSubfolders() && hasLostItsName
    }

    // MARK: Links and permissions

    /// A folder replaced by a link is left untouched.
    private var isLinked: Bool {
        chain.contains { path in
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
        }
    }

    /// Only removes group and other bits; what the owner does not have stays that way.
    private static func restrict(_ path: String) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK, info.st_mode & 0o077 != 0 else { return }
        chmod(path, info.st_mode & 0o7700)
    }
}
