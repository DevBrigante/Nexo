import Foundation

/// Both processes pass here before opening any of their own files.
public struct DataStore: Sendable {
    public enum Problem: Error, Equatable {
        case newer, unreadable, serviceRunning, noSpace, noAccess, other

        static func system(_ code: Int32 = errno) -> Self {
            switch code {
            case ENOSPC, EDQUOT: .noSpace
            case EACCES, EPERM, EROFS: .noAccess
            default: .other
            }
        }

        static func disk(_ error: any Error) -> Self {
            let error = error as NSError
            if let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError, cause.domain == NSPOSIXErrorDomain {
                return system(Int32(cause.code))
            }
            if error.domain == NSPOSIXErrorDomain { return system(Int32(error.code)) }
            if error.domain == NSCocoaErrorDomain {
                switch error.code {
                case NSFileWriteOutOfSpaceError: return .noSpace
                case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return .noAccess
                default: break
                }
            }
            return .other
        }
    }

    public static let initialAppVersion = "0.1.0"

    struct Version: Codable, Equatable {
        let version: Int
        let minimumReader: String
        let writtenBy: String

        static let initial = Version(version: 1, minimumReader: initialAppVersion, writtenBy: initialAppVersion)
    }

    static let marker = "data-version.json"
    let base: URL
    private let target: Version
    var disk = PrivateFolder.Disk()

    public init(base: URL, appVersion: String, format: Int = 1, minimumReader: String = DataStore.initialAppVersion) {
        self.base = base
        target = Version(version: format, minimumReader: minimumReader, writtenBy: appVersion)
    }

    /// The window keeps this shared lock until its last write. The service keeps its usual exclusive lock instead.
    public func openWindow() throws -> FileHandle {
        try serialized {
            let existing = try readVersion()
            if existing?.version != target.version {
                let service = try serviceLock(create: false)
                try withExtendedLifetime(service) { try advance(from: existing) }
            }
            return try lock(base.appending(path: Self.marker), operation: LOCK_SH, create: false)
        }
    }

    /// The caller owns the service lock for the lifetime of the process.
    public func openService() throws -> FileHandle {
        try serialized {
            let existing = try readVersion()
            let existingLock = try serviceLock(create: false)
            try advance(from: existing)
            if let existingLock {
                do { try PrivateFolder(base).subfolder("service").prepare() } catch { throw Problem.system() }
                return existingLock
            }
            guard let service = try serviceLock(create: true) else { throw Problem.other }
            return service
        }
    }

    /// A sibling stays in place even when restoring the entire directory. A refusal must not create even the lock.
    private func serialized<T>(_ body: () throws -> T) throws -> T {
        _ = try readVersion()
        let parent = base.deletingLastPathComponent()
        let name = base.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else { throw Problem.noAccess }
        if !FileManager.default.fileExists(atPath: parent.path) {
            do {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw Problem.disk(error) }
        }
        let gate = try lock(parent.appending(path: ".\(name).open"), operation: LOCK_EX, create: true)
        return try withExtendedLifetime(gate, body)
    }

    private func lock(_ url: URL, operation: Int32, create: Bool, busy: Problem = .other) throws -> FileHandle {
        let flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (create ? O_RDWR | O_CREAT : O_RDONLY)
        let fd = open(url.path, flags, 0o600)
        guard fd >= 0 else { throw Problem.system() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG
        else { throw Problem.noAccess }
        guard flock(fd, operation) == 0 else { throw errno == EWOULDBLOCK ? busy : Problem.system() }
        return handle
    }

    private func serviceLock(create: Bool) throws -> FileHandle? {
        let folder = base.appending(path: "service", directoryHint: .isDirectory)
        let file = folder.appending(path: "lock")
        if create {
            do { try PrivateFolder(base).subfolder("service").prepare() } catch { throw Problem.system() }
        }
        var info = stat()
        if lstat(folder.path, &info) != 0 {
            if !create, errno == ENOENT { return nil }
            throw Problem.system()
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Problem.noAccess }
        if !create, lstat(file.path, &info) != 0, errno == ENOENT { return nil }
        return try lock(file, operation: LOCK_EX | LOCK_NB, create: create, busy: .serviceRunning)
    }

    /// Only absence means 0.1.0. An unreadable marker could belong to any later release.
    private func readVersion() throws -> Version? {
        var info = stat()
        if lstat(base.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Problem.unreadable }
        } else if errno != ENOENT { throw Problem.unreadable }
        switch PrivateFolder(base).read(Self.marker, limit: 4096) {
        case .missing: return nil
        case .invalid, .unreadable: throw Problem.unreadable
        case .data(let bytes):
            let decoder = JSONDecoder()
            struct Header: Decodable { let version: Int }
            guard let header = try? decoder.decode(Header.self, from: bytes), header.version > 0 else { throw Problem.unreadable }
            guard header.version <= target.version else { throw Problem.newer }
            guard let version = try? decoder.decode(Version.self, from: bytes),
                  let required = components(version.minimumReader), let current = components(target.writtenBy),
                  let writer = components(version.writtenBy), !writer.lexicographicallyPrecedes(required)
            else { throw Problem.unreadable }
            guard !current.lexicographicallyPrecedes(required) else { throw Problem.newer }
            return version
        }
    }

    private func components(_ string: String) -> [Int]? {
        let parts = string.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part -> Int? in
            guard let n = Int(part), n >= 0, String(n) == part else { return nil }
            return n
        }
        return parts.count == 3 && numbers.count == 3 ? numbers : nil
    }

    private func advance(from existing: Version?) throws {
        guard existing?.version != target.version else { return }
        guard let minimum = components(target.minimumReader), let writer = components(target.writtenBy),
              !writer.lexicographicallyPrecedes(minimum), target.version > 0 else { throw Problem.unreadable }
        let windows = try existing.map { _ in
            try lock(base.appending(path: Self.marker), operation: LOCK_EX | LOCK_NB, create: false)
        }
        defer { withExtendedLifetime(windows) {} }
        let previous = existing ?? .initial
        let points = RestorePoints(base: base, disk: disk)
        if previous.version < target.version {
            try points.capture(previous)
        }
        var folder = PrivateFolder(base)
        folder.disk = disk
        do { try folder.write(Self.marker, JSONEncoder().encode(target)) }
        catch let error as PrivateFolder.WriteError { throw Problem.system(error.reason) }
        if previous.version < target.version { points.trim() }
    }
}

extension DataStore {
    /// Offline only. A point is selected by its name, never by a path supplied by the caller.
    public func restore(_ name: String) throws {
        try serialized {
            let version = try readVersion()
            let service = try serviceLock(create: false)
            let windows = try version.map { _ in
                try lock(base.appending(path: Self.marker), operation: LOCK_EX | LOCK_NB, create: false)
            }
            try withExtendedLifetime((service, windows)) {
                try RestorePoints(base: base, disk: disk).restore(name)
            }
        }
    }
}
