import CryptoKit
import Foundation
import NexoProtocol

struct LocalIdentity: Equatable, Sendable {
    let device: dev_t
    let node: ino_t
    let birth: Int, fraction: Int

    init(_ info: stat) {
        device = info.st_dev
        node = info.st_ino
        birth = info.st_birthtimespec.tv_sec
        fraction = info.st_birthtimespec.tv_nsec
    }
}

struct LocalStamp: Equatable, Sendable {
    let identity: LocalIdentity
    let size: Int
    let mode: mode_t
    let modified: Int, modifiedFraction: Int, changed: Int, changedFraction: Int

    init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == getuid(), info.st_size >= 0 else { return nil }
        identity = LocalIdentity(info)
        size = Int(info.st_size)
        mode = info.st_mode
        modified = info.st_mtimespec.tv_sec
        modifiedFraction = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedFraction = info.st_ctimespec.tv_nsec
    }

    var executable: Bool { mode & S_IXUSR != 0 }
}

struct LocalBlob: Equatable, Sendable {
    let oid: String
    let executable: Bool
}

struct LocalReading: Equatable, Sendable {
    let stamp: LocalStamp
    let digest: Data
    let blob: LocalBlob
    let sensitive: Bool
}

struct LocalBudget {
    let stop: GitCommand.Stop
    let deadline: GitCommand.Deadline
    private(set) var remaining = 1 << 30

    func check() throws {
        if stop.isAsked { throw WorktreeProblem.interrupted }
        if deadline.remaining() <= 0 { throw WorktreeProblem.tooSlow }
    }

    mutating func count(_ size: Int) throws {
        remaining -= size
        guard remaining >= 0 else { throw LocalFilesProblem.tooManyFiles }
    }
}

/// An open directory and the chain that led to it. No lookup of a relative name spans two components.
final class LocalDirectory {
    let fd: Int32
    let chain: [LocalIdentity]
    var identity: LocalIdentity { chain[chain.count - 1] }

    private init(_ descriptor: Int32, _ parents: [LocalIdentity], _ info: stat) {
        fd = descriptor
        chain = parents + [LocalIdentity(info)]
    }

    deinit { close(fd) }

    static func root(_ path: String) throws -> LocalDirectory {
        guard GitCommand.isPath(path), !WorktreeCreation.hasLink(in: "", to: path) else { throw WorktreeProblem.folderInvalid }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        var info = stat()
        guard fd >= 0 else { throw WorktreeProblem.denied }
        guard fstat(fd, &info) == 0 else {
            close(fd)
            throw WorktreeProblem.denied
        }
        return LocalDirectory(fd, [], info)
    }

    /// A missing folder or a link in the source leaves that file out.
    func parent(of path: String, create: Bool = false) throws -> LocalDirectory? {
        var directory = self
        for part in GitCommand.parts(path).dropLast() {
            guard !part.isEmpty, part != ".", part != ".." else { throw WorktreeProblem.folderInvalid }
            var info = stat()
            if fstatat(directory.fd, part, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw WorktreeProblem.denied }
                guard create else { return nil }
                guard mkdirat(directory.fd, part, 0o700) == 0 else { throw Self.failure }
                guard fstatat(directory.fd, part, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw WorktreeProblem.denied }
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == identity.device else { return nil }
            let next = openat(directory.fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw WorktreeProblem.denied }
            var opened = stat()
            guard fstat(next, &opened) == 0, LocalIdentity(opened) == LocalIdentity(info) else {
                close(next)
                throw LocalFilesProblem.reviewRequired
            }
            directory = LocalDirectory(next, directory.chain, opened)
        }
        return directory
    }

    func stamp(_ name: String) throws -> LocalStamp? {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw WorktreeProblem.denied
        }
        return info.st_dev == identity.device ? LocalStamp(info) : nil
    }

    /// Compute the Git object ID from the raw bytes, independently of the index, timestamps and core.fileMode.
    func read(
        _ name: String, sha256: Bool, budget: inout LocalBudget, collecting: Bool = false
    ) throws -> (reading: LocalReading, bytes: Data)? {
        try budget.check()
        guard let before = try stamp(name) else { return nil }
        guard before.size <= LocalFilesPreview.fileLimit else { throw LocalFilesProblem.fileTooLarge }
        let file = openat(fd, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw WorktreeProblem.denied }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0, LocalStamp(info) == before else { throw LocalFilesProblem.reviewRequired }
        for attribute in ["com.apple.ResourceFork", "com.apple.quarantine"] {
            guard fgetxattr(file, attribute, nil, 0, 0, 0) < 0, errno == ENOATTR else { return nil }
        }
        if let acl = acl_get_fd_np(file, ACL_TYPE_EXTENDED) {
            defer { acl_free(UnsafeMutableRawPointer(acl)) }
            var entry: acl_entry_t?
            if acl_get_entry(acl, ACL_FIRST_ENTRY, &entry) == 0 { return nil }
        } else if errno != ENOENT { return nil }

        var digest = SHA256(), short = Insecure.SHA1(), long = SHA256()
        let header = Data("blob \(before.size)\0".utf8)
        if sha256 { long.update(data: header) } else { short.update(data: header) }
        var bytes = Data(), tail = Data(), sensitive = false, total = 0
        if collecting { bytes.reserveCapacity(before.size) }
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            try budget.check()
            let count = Darwin.read(file, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw WorktreeProblem.denied }
            if count == 0 { break }
            total += count
            try budget.count(count)
            guard total <= before.size else { throw LocalFilesProblem.reviewRequired }
            let chunk = Data(buffer.prefix(count))
            digest.update(data: chunk)
            if sha256 { long.update(data: chunk) } else { short.update(data: chunk) }
            if collecting { bytes.append(chunk) }
            if !sensitive {
                tail.append(chunk)
                sensitive = LocalFilePolicy.containsSecret(tail)
                tail = Data(tail.suffix(128))
            }
        }
        guard total == before.size, fstat(file, &info) == 0, LocalStamp(info) == before, try stamp(name) == before
        else { throw LocalFilesProblem.reviewRequired }
        let hash = sha256 ? Data(long.finalize()) : Data(short.finalize())
        let blob = LocalBlob(oid: hash.map { String(format: "%02x", $0) }.joined(), executable: before.executable)
        return (LocalReading(stamp: before, digest: Data(digest.finalize()), blob: blob, sensitive: sensitive), bytes)
    }

    static var failure: WorktreeProblem {
        switch errno {
        case ENOSPC, EDQUOT: .noSpace
        case EPERM, EACCES, EROFS: .denied
        default: .other
        }
    }
}
