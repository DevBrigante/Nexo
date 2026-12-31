import Foundation

/// Both processes pass here before opening any of their own files.
/// A new format must write a higher workspace list version before the marker, so older apps also refuse it.
/// Raising minimumReader requires raising the format.
public struct DataStore: Sendable {
    public enum Problem: Error, Equatable {
        case newer, unreadable, accessDenied, openingNoSpace, serviceRunning
        // Only when capturing a restore point.
        case noSpace, noAccess, other

        static func opening(_ code: Int32 = errno) -> Self {
            system(code).whileOpening
        }

        var whileOpening: Self {
            switch self {
            case .noSpace: .openingNoSpace
            case .noAccess: .accessDenied
            default: .unreadable
            }
        }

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

    static let marker = "data-version.json"
    let base: URL
    let target: Version
    let appVersion: String
    var openingTimeout: Duration = .seconds(3)
    var disk = PrivateFolder.Disk()

    public init(base: URL, appVersion: String, format: Int = 1, minimumReader: String = DataStore.initialAppVersion) {
        self.base = base
        self.appVersion = appVersion
        let writer = Self.components(appVersion)?.map(String.init).joined(separator: ".") ?? minimumReader
        target = Version(version: format, minimumReader: minimumReader, writtenBy: writer)
    }

    /// The window keeps this shared lock until its last write. The service keeps its usual exclusive lock instead.
    public func openWindow(willCapture: @Sendable () -> Void = {}) throws -> FileHandle {
        try serialized {
            let existing = try readVersion()
            let service = existing.record.version < target.version ? try serviceLock(create: false) : nil
            try withExtendedLifetime(service) { try advance(from: existing, willCapture: willCapture) }
            return try lock(base.appending(path: Self.marker), operation: LOCK_SH | LOCK_NB, create: false)
        }
    }

    /// The caller owns the service lock for the lifetime of the process.
    public func openService() throws -> FileHandle {
        try serialized {
            let existing = try readVersion()
            let existingLock = try serviceLock(create: false)
            try advance(from: existing)
            if existingLock != nil { try prepareServiceFolder() }
            guard let service = try existingLock ?? serviceLock(create: true) else { throw Problem.unreadable }
            RestorePoints(base: base, disk: disk).returnAccounts()
            return service
        }
    }

    /// This descriptor stays valid even when restore exchanges the entire data directory.
    private func serialized<T>(_ body: () throws -> T) throws -> T {
        let parent = base.deletingLastPathComponent()
        let name = base.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else { throw Problem.accessDenied }
        if !FileManager.default.fileExists(atPath: parent.path) {
            do {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch { throw Problem.disk(error).whileOpening }
        }
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Problem.opening() }
        defer { close(fd) }
        let deadline = ContinuousClock.now + openingTimeout
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ContinuousClock.now < deadline else { throw Problem.opening() }
            try Task.checkCancellation()
            usleep(10_000)
        }
        return try body()
    }

    private func lock(_ url: URL, operation: Int32, create: Bool, busy: Problem = .unreadable) throws -> FileHandle {
        let flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (create ? O_RDWR | O_CREAT : O_RDONLY)
        let fd = open(url.path, flags, 0o600)
        guard fd >= 0 else { throw Problem.opening() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & S_IFMT == S_IFREG
        else { throw Problem.accessDenied }
        guard flock(fd, operation) == 0 else { throw errno == EWOULDBLOCK ? busy : Problem.opening() }
        return handle
    }

    private func prepareServiceFolder() throws {
        do { try PrivateFolder(base).subfolder("service").prepare() }
        catch { throw Problem.opening(error.reason) }
    }

    private func serviceLock(create: Bool) throws -> FileHandle? {
        let folder = base.appending(path: "service", directoryHint: .isDirectory)
        let file = folder.appending(path: "lock")
        if create { try prepareServiceFolder() }
        var info = stat()
        if lstat(folder.path, &info) != 0 {
            if !create, errno == ENOENT { return nil }
            throw Problem.opening()
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Problem.accessDenied }
        if !create, lstat(file.path, &info) != 0, errno == ENOENT { return nil }
        return try lock(file, operation: LOCK_EX | LOCK_NB, create: create, busy: .serviceRunning)
    }

    private func exclusiveMarker(_ existing: Marker) throws -> FileHandle? {
        guard existing.exists else { return nil }
        return try lock(base.appending(path: Self.marker), operation: LOCK_EX | LOCK_NB, create: false)
    }

    private func advance(from existing: Marker, willCapture: @Sendable () -> Void = {}) throws {
        let previous = existing.record
        if case .saved = existing, previous.version == target.version { return }
        guard let minimum = Self.components(target.minimumReader), let writer = Self.components(target.writtenBy),
              !writer.lexicographicallyPrecedes(minimum), target.version >= previous.version else { throw Problem.unreadable }
        let windows = try exclusiveMarker(existing)
        defer { withExtendedLifetime(windows) {} }
        let points = RestorePoints(base: base, disk: disk)
        var point: String?
        if previous.version < target.version {
            willCapture()
            point = try points.capture(previous)
        }
        try Task.checkCancellation()
        var folder = PrivateFolder(base)
        folder.disk = disk
        do {
            if case .damaged(let bytes) = existing {
                try folder.write(Self.marker + ".\(UUID()).corrupted", bytes)
            }
            try folder.write(Self.marker, JSONEncoder().encode(target))
        } catch let error as PrivateFolder.WriteError { throw Problem.opening(error.reason) }
        if let point { points.trim(keeping: point) }
    }
}

extension DataStore {
    /// For an account that the person removed: an interrupted restore may still hold its sign-in. `service` is the folder of the
    /// service. False when some of it is still there, or may be.
    package static func removeHeldAccount(_ id: String, service: URL) -> Bool {
        RestorePoints(base: service.deletingLastPathComponent(), disk: .init()).removeAccount(id)
    }

    /// What an interrupted `removeHeldAccount` left behind.
    package static func removeHeldLeftovers(service: URL) {
        RestorePoints(base: service.deletingLastPathComponent(), disk: .init()).removeLeftoverAccounts()
    }

    /// Offline only. A point is selected by its name, never by a path supplied by the caller.
    public func restore(_ name: String) throws {
        try serialized {
            let version = try readVersion()
            let service = try serviceLock(create: false)
            let windows = try exclusiveMarker(version)
            try withExtendedLifetime((service, windows)) {
                try RestorePoints(base: base, disk: disk).restore(name, current: version.record)
            }
        }
    }
}
