import Foundation
import NexoProtocol

/// The same file or folder, whatever its name is now. The number of its disk is not here: macOS may give another one when the
/// Mac starts again.
struct FileMark: Codable, Equatable, Sendable {
    var number: UInt64
    /// When it was made. Another one may get the number later, and not this too.
    var seconds: Int
    var nanoseconds: Int

    /// `nil` when it is not there. A link is itself.
    init?(_ name: String, in folder: Int32 = AT_FDCWD) {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return nil }
        number = UInt64(info.st_ino)
        (seconds, nanoseconds) = (info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec)
    }
}

/// A folder that stays the same one, whatever happens to its name or to the ones above it. Nothing in it is reached through a
/// link.
final class OpenFolder {
    let descriptor: Int32

    /// `nil` also when it is a link.
    init?(_ name: String, in folder: OpenFolder) {
        descriptor = openat(folder.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
    }

    /// `path` is absolute. `nil` also when any part of it is a link.
    init?(_ path: String) {
        descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    var mark: FileMark? { FileMark(".", in: descriptor) }

    var info: stat? {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? info : nil
    }

    /// Where macOS says that it is now.
    var path: String? { RunningPrograms.name(of: descriptor) }

    func mark(of name: String) -> FileMark? { FileMark(name, in: descriptor) }

    func info(of name: String) -> stat? {
        var info = stat()
        return fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }

    func kind(of name: String) -> mode_t? { info(of: name).map { $0.st_mode & S_IFMT } }

    /// Also when nobody can tell.
    func has(_ name: String) -> Bool { info(of: name) != nil || errno != ENOENT }

    /// A new one, that only this user can open.
    func makeFolder(_ name: String) -> OpenFolder? { mkdirat(descriptor, name, 0o700) == 0 ? OpenFolder(name, in: self) : nil }

    /// Only when it is empty.
    func removeFolder(_ name: String) { unlinkat(descriptor, name, AT_REMOVEDIR) }

    func removeFile(_ name: String) { unlinkat(descriptor, name, 0) }

    func sync() -> Bool { fsync(descriptor) == 0 }

    private struct NotEmpty: Error {}

    /// False also when nobody can tell.
    var isEmpty: Bool { (try? names { () throws(NotEmpty) in throw NotEmpty() }) == [] }

    /// In no order. `nil` when the disk refuses, or has a name that is no text. `count` hears of each one, and may stop it.
    func names<Failure>(_ count: () throws(Failure) -> Void) throws(Failure) -> [String]? {
        // One of its own, which starts at the first name.
        let list = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard list >= 0 else { return nil }
        guard let folder = fdopendir(list) else {
            close(list)
            return nil
        }
        defer { closedir(folder) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(folder) else { return errno == 0 ? names : nil }
            // The system gives only as much of this as the name needs.
            let start = UnsafeRawPointer(entry) + MemoryLayout<dirent>.offset(of: \.d_name)!
            guard let name = String(validatingCString: start.assumingMemoryBound(to: CChar.self)) else { return nil }
            if name == "." || name == ".." { continue }
            try count()
            names.append(name)
        }
    }
}

/// How much is looked at before giving up: a repository may have a file of any size, and a folder with anything.
final class Patience {
    private let deadline: GitCommand.Deadline
    private let stop: GitCommand.Stop
    private let entryLimit: Int
    private let excess: RemovalProblem
    private var steps = 0, entries = 0

    init(until deadline: GitCommand.Deadline, _ stop: GitCommand.Stop, entries: Int, orElse excess: RemovalProblem) {
        (self.deadline, self.stop, entryLimit, self.excess) = (deadline, stop, entries, excess)
    }

    func check() throws(RemovalProblem) {
        if stop.isAsked { throw .git(.interrupted) }
        guard deadline.remaining() > 0 else { throw .git(.tooSlow) }
    }

    /// Something small was done. Asking the time for each one would take longer than it.
    func step() throws(RemovalProblem) {
        steps += 1
        if steps.isMultiple(of: 1024) { try check() }
    }

    func countEntry() throws(RemovalProblem) {
        entries += 1
        guard entries <= entryLimit else { throw excess }
        try step()
    }
}
