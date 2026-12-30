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

/// A folder of this user, which stays the same one whatever happens to its name. Nothing in it is reached through a link: what
/// another program leaves there could take whoever reads it to any file.
final class OwnFolder {
    let path: String
    private let descriptor: Int32

    /// Where an agent keeps what is its own. `nil` when it is not there. This one may be a link, for who keeps the settings in
    /// another place, and is followed once.
    static func settings(_ name: String, in home: URL) throws(SessionFailure) -> OwnFolder? {
        guard let path = realPath(home.appending(path: name).path(percentEncoded: false)) else {
            if errno == ENOENT { return nil }
            throw .unreadable
        }
        return try OwnFolder(path, open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC))
    }

    private init(_ path: String, _ descriptor: Int32) throws(SessionFailure) {
        self.path = path
        self.descriptor = descriptor
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0, info.st_uid == getuid() else { throw .unreadable }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// `nil` when there is nothing there.
    func folder(_ name: String) throws(SessionFailure) -> OwnFolder? {
        guard try has(name) else { return nil }
        return try OwnFolder("\(path)/\(name)", openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    /// `nil` when there is nothing there. What is there has to be a plain file.
    func file(_ name: String) throws(SessionFailure) -> URL? {
        guard try has(name) else { return nil }
        guard let info = info(of: name), info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid() else { throw .unreadable }
        return URL(filePath: "\(path)/\(name)", directoryHint: .notDirectory)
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

    func contents(of name: String, limit: Int) throws(SessionFailure) -> Data {
        // Without waiting: a pipe with this name would hold whoever opens it.
        let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard file >= 0 else { throw errno == ENOENT ? .missing : .unreadable }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_size <= off_t(limit) else { throw .unreadable }
        var data = Data(), chunk = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            let count = read(file, &chunk, chunk.count)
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
