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

/// The conversation of a session, below the settings of its agent. It is no open file: the folders on the way are looked at again
/// each time, and one that became a link in between is not followed.
public struct SessionFile: Equatable, Sendable {
    /// Of the settings, without links.
    let root: String
    /// From there down to the file.
    let names: [String]

    public var url: URL { URL(filePath: ([root] + names).joined(separator: "/"), directoryHint: .notDirectory) }

    /// To read, and closed along with what comes. Only a plain file of this user, reached through no link.
    public func open() throws(SessionFailure) -> FileHandle {
        guard let name = names.last else { throw .missing }
        var folder = try OwnFolder(root)
        for name in names.dropLast() {
            guard let next = try folder.folder(name) else { throw .missing }
            folder = next
        }
        return try folder.openFile(name)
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

    /// Of all that is here, in no order. More than `limit` is as if it could not be read.
    func contents(limit: Int) throws(SessionFailure) -> [String] {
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
            if name == "." || name == ".." { continue }
            guard names.count < limit else { throw .unreadable }
            names.append(name)
        }
    }

    func hasFile(_ name: String) -> Bool { info(of: name).map { $0.st_mode & S_IFMT == S_IFREG } ?? false }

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
