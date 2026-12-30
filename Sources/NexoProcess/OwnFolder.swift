import CryptoKit
import Foundation

/// Why the conversation of an agent is not known, or not reached.
public enum SessionFailure: Error, Equatable, Sendable {
    /// Not there yet, or not anymore.
    case missing
    /// Not a plain file or folder of this user, reached through a link, too large, or half written.
    case unreadable
    case unknownFormat
    /// Of another process that had the same number.
    case otherProcess
    /// It says another folder than the one the process is in, or one of the two is not there to compare.
    case otherFolder
    /// More than one file has the name of this conversation.
    case ambiguous
}

/// A file as it was at one moment: which one it is, and how far it went. An agent only adds to the end of its conversation, and
/// what comes after this is of whoever went on with it later.
public struct SessionMark: Equatable, Sendable {
    let device: dev_t
    let number: ino_t
    public let size: Int64
    public let changed: Date
    /// Of the two ends of what was there: the same file may get something else written over it. It never leaves the memory.
    private let fingerprint: Data

    init(_ info: stat, fingerprint: Data = Data()) {
        device = info.st_dev
        number = info.st_ino
        size = Int64(info.st_size)
        changed = Date(info.st_mtimespec)
        self.fingerprint = fingerprint
    }

    init(of file: FileHandle) throws(SessionFailure) {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw .unreadable }
        self.init(info, fingerprint: try Self.fingerprint(of: file, upTo: Int64(info.st_size)))
    }

    /// Whether it is still the same file, with all that it had. What was written over the middle alone does not show.
    func isIn(_ file: FileHandle) throws(SessionFailure) -> Bool {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw .unreadable }
        guard info.st_dev == device, info.st_ino == number, Int64(info.st_size) >= size else { return false }
        return try Self.fingerprint(of: file, upTo: size) == fingerprint
    }

    /// In bytes, at each end.
    static let edge: Int64 = 8 << 10

    /// Whoever reads the file after this still starts at the beginning.
    private static func fingerprint(of file: FileHandle, upTo size: Int64) throws(SessionFailure) -> Data {
        var hash = SHA256(), chunk = [UInt8](repeating: 0, count: Int(edge))
        for start in [0, max(0, size - edge)] {
            var place = start
            let end = min(start + edge, size)
            while place < end {
                let count = pread(file.fileDescriptor, &chunk, Int(end - place), off_t(place))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw .unreadable }
                hash.update(data: Data(chunk.prefix(count)))
                place += Int64(count)
            }
        }
        return Data(hash.finalize())
    }
}

extension Date {
    init(_ time: timespec) {
        self.init(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }
}

/// The conversation of a session, below the settings of its agent. It is no open file: the folders on the way are looked at again
/// each time, and one that became a link in between is not followed.
public struct SessionFile: Equatable, Sendable {
    /// Of the settings, without links.
    let root: String
    /// From there down to the file.
    let names: [String]
    /// Where the part that counts ends. `nil` for all of it.
    public private(set) var end: SessionMark?

    init(root: String, names: [String]) {
        self.root = root
        self.names = names
    }

    public func upTo(_ end: SessionMark) -> SessionFile {
        var file = self
        file.end = end
        return file
    }

    public var url: URL { URL(filePath: ([root] + names).joined(separator: "/"), directoryHint: .notDirectory) }

    /// As it is now.
    public func mark() throws(SessionFailure) -> SessionMark {
        let (folder, name) = try place()
        return try SessionMark(of: folder.openFile(name))
    }

    /// To read, and closed along with what comes. Only a plain file of this user, reached through no link. One that is not the
    /// one of `end` anymore, or lost something of it, is not that conversation.
    public func open() throws(SessionFailure) -> FileHandle {
        let (folder, name) = try place()
        let file = try folder.openFile(name)
        if let end, try !end.isIn(file) { throw .unreadable }
        return file
    }

    private func place() throws(SessionFailure) -> (OwnFolder, String) {
        guard let name = names.last else { throw .missing }
        var folder = try OwnFolder(root)
        for name in names.dropLast() {
            guard let next = try folder.folder(name) else { throw .missing }
            folder = next
        }
        return (folder, name)
    }
}

/// A folder of this user, which stays the same one whatever happens to its name. Nothing in it is reached through a link: what
/// another program leaves there could take whoever reads it to any file.
final class OwnFolder {
    /// Whether something is of this user. Another answer is only for the tests, which cannot make a file of someone else.
    typealias Ownership = (stat) -> Bool

    private let root: String
    private let names: [String]
    private let descriptor: Int32
    private let isOwn: Ownership

    /// Where an agent keeps what is its own. `nil` when it is not there. This one may be a link, for who keeps the settings in
    /// another place, and is followed once.
    static func settings(
        _ name: String, in home: URL, isOwn: @escaping Ownership = { $0.st_uid == getuid() }
    ) throws(SessionFailure) -> OwnFolder? {
        guard let path = realPath(home.appending(path: name).path(percentEncoded: false)) else {
            if errno == ENOENT { return nil }
            throw .unreadable
        }
        return try OwnFolder(path, isOwn: isOwn)
    }

    /// `root` has no links in it.
    convenience init(_ root: String, isOwn: @escaping Ownership = { $0.st_uid == getuid() }) throws(SessionFailure) {
        try self.init(root, [], open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC), isOwn)
    }

    private init(_ root: String, _ names: [String], _ descriptor: Int32, _ isOwn: @escaping Ownership) throws(SessionFailure) {
        self.root = root
        self.names = names
        self.descriptor = descriptor
        self.isOwn = isOwn
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0, isOwn(info) else { throw .unreadable }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// `nil` when there is nothing there.
    func folder(_ name: String) throws(SessionFailure) -> OwnFolder? {
        guard try has(name) else { return nil }
        return try OwnFolder(root, names + [name], openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), isOwn)
    }

    /// `nil` when there is nothing there. What is there has to be a plain file.
    func file(_ name: String) throws(SessionFailure) -> SessionFile? {
        try status(of: name) == nil ? nil : SessionFile(root: root, names: names + [name])
    }

    /// The same, for its size and times.
    func status(of name: String) throws(SessionFailure) -> stat? {
        guard try has(name) else { return nil }
        guard let info = info(of: name), info.st_mode & S_IFMT == S_IFREG, isOwn(info) else { throw .unreadable }
        return info
    }

    /// Of all that is here and is no plain file, in no order. More than `limit`, or `isOver` before the end, is as if it could not
    /// be read.
    func folders(limit: Int, isOver: () -> Bool = { false }) throws(SessionFailure) -> [String] {
        // One of its own, which starts at the first name.
        let list = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard list >= 0 else { throw .unreadable }
        guard let folder = fdopendir(list) else {
            close(list)
            throw .unreadable
        }
        defer { closedir(folder) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(folder) else {
                guard errno == 0 else { throw .unreadable }
                return names
            }
            // The system gives only as much of this as the name needs.
            let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
            guard let name = String(validatingCString: start.assumingMemoryBound(to: CChar.self)) else { throw .unreadable }
            guard !isOver() else { throw .unreadable }
            if name == "." || name == ".." || hasFile(name) { continue }
            guard names.count < limit else { throw .unreadable }
            names.append(name)
        }
    }

    private func hasFile(_ name: String) -> Bool { info(of: name).map { $0.st_mode & S_IFMT == S_IFREG } ?? false }

    /// Also a link. A name longer than the disk takes is not there.
    private func has(_ name: String) throws(SessionFailure) -> Bool {
        if info(of: name) != nil { return true }
        guard errno == ENOENT || errno == ENAMETOOLONG else { throw .unreadable }
        return false
    }

    private func info(of name: String) -> stat? {
        var info = stat()
        return fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }

    /// A plain file, to read.
    func openFile(_ name: String) throws(SessionFailure) -> FileHandle {
        // Without waiting: a pipe with this name would hold whoever opens it.
        let descriptor = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw errno == ENOENT ? .missing : .unreadable }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, isOwn(info) else { throw .unreadable }
        return file
    }

    func contents(of name: String, limit: Int) throws(SessionFailure) -> Data {
        let file = try openFile(name)
        var data = Data(), chunk = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            let count = read(file.fileDescriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw .unreadable }
            if count == 0 { return data }
            data += chunk.prefix(count)
            guard data.count <= limit else { throw .unreadable }
        }
    }

    /// `nil` when it is not there, or the system does not tell.
    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}
