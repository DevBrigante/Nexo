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

    private static let temporarySuffix = ".tmp"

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

    // MARK: Writing

    public func write(_ name: String, _ data: Data) throws(WriteError) {
        try prepare()
        let temporary = path(".\(UUID().uuidString)\(Self.temporarySuffix)")
        let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw WriteError() }
        // After the rename the temporary file is gone, and the unlink does nothing.
        defer { unlink(temporary) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try disk.write(file, data)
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

    /// What an interrupted write left behind, which may have terminal text. Only while nobody else is writing here.
    public func removeLeftovers() {
        for name in names() where name.hasSuffix(Self.temporarySuffix) { remove(name) }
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
