import Foundation
import NexoProtocol

/// What Git keeps of one worktree, copied to its folder: what was staged, where the branch was before, its own settings.
/// It is for the person to find in the Trash, and nothing of Nexo reads it there.
///
/// Everything goes by folders that are open, and a link that somebody puts in the middle leads nowhere.
enum RecordCopy {
    static let name = ".nexo-worktree"
    /// The `.git` of the folder, which named the record.
    static let pointer = "git-pointer"
    /// Of everything in a record. The index of a million files is not half of it.
    static let sizeLimit = 256 << 20
    static let entryLimit = 10_000
    private static let chunk = 64 << 10

    /// The monitor of Git keeps nothing of the person there, and leaves by itself when the folder does. Whatever only looks like
    /// it is not of the monitor.
    static func isOfMonitor(_ name: String, in record: OpenFolder) -> Bool {
        switch name {
        case "fsmonitor--daemon.ipc": return record.kind(of: name) == S_IFSOCK
        case "fsmonitor--daemon":
            guard let folder = OpenFolder(name, in: record), let inside = names(folder) else { return false }
            return inside.isEmpty || (inside == ["cookies"] && folder.kind(of: "cookies") == S_IFDIR)
        default: return false
        }
    }

    /// Only new files, on the disk before it answers, and the same as in the record at the end. `copy` is empty.
    static func fill(_ copy: OpenFolder, from record: OpenFolder, _ patience: Patience) -> Bool {
        guard let names = names(ofRecord: record) else { return false }
        var left = sizeLimit
        return (try? fill(copy, from: record, names, &left, patience)) == true && isSame(record, copy, names, patience)
    }

    private static func fill(
        _ copy: OpenFolder, from record: OpenFolder, _ names: [String], _ left: inout Int, _ patience: Patience
    ) throws(RemovalProblem) -> Bool {
        for name in names {
            try patience.check()
            switch record.kind(of: name) {
            case S_IFDIR:
                guard let from = OpenFolder(name, in: record), let to = copy.makeFolder(name), let names = self.names(from),
                      try fill(to, from: from, names, &left, patience) else { return false }
            case S_IFREG:
                guard let from = OpenFile(name, in: record), let to = OpenFile(newFile: name, in: copy) else { return false }
                while true {
                    try patience.check()
                    guard let data = from.read(chunk) else { return false }
                    if data.isEmpty { break }
                    left -= data.count
                    guard left >= 0, to.write(data) else { return false }
                }
                guard to.sync() else { return false }
            default: return false
            }
        }
        return copy.sync()
    }

    private static func isSame(_ record: OpenFolder, _ copy: OpenFolder, _ names: [String]?, _ patience: Patience) -> Bool {
        guard let names, names == self.names(copy) else { return false }
        return names.allSatisfy { name in
            guard (try? patience.check()) != nil, let kind = record.kind(of: name), kind == copy.kind(of: name) else { return false }
            if kind == S_IFDIR {
                guard let one = OpenFolder(name, in: record), let other = OpenFolder(name, in: copy) else { return false }
                return isSame(one, other, self.names(one), patience)
            }
            guard let one = OpenFile(name, in: record), let other = OpenFile(name, in: copy) else { return false }
            return one.size == other.size && other.isStart(of: one, chunk, patience)
        }
    }

    /// Takes away only what is still in the record, also when the copy was not finished. Anything else stays. It has no deadline:
    /// the copy has a limit, and half of it would be of no use.
    static func discard(_ copy: OpenFolder, of record: OpenFolder) {
        for name in names(copy) ?? [] {
            if copy.kind(of: name) == S_IFDIR {
                guard let one = OpenFolder(name, in: copy), let other = OpenFolder(name, in: record) else { continue }
                discard(one, of: other)
                copy.removeFolder(name)
            } else if let one = OpenFile(name, in: copy), let other = OpenFile(name, in: record), one.isStart(of: other, chunk) {
                copy.removeFile(name)
            }
        }
    }

    private struct TooMany: Error {}

    /// In order.
    private static func names(_ folder: OpenFolder) -> [String]? {
        var count = 0
        return (try? folder.names { () throws(TooMany) in
            count += 1
            if count > entryLimit { throw TooMany() }
        })??.sorted()
    }

    private static func names(ofRecord record: OpenFolder) -> [String]? {
        names(record)?.filter { !isOfMonitor($0, in: record) }
    }
}

/// An ordinary file, and nothing else: neither a link nor a pipe that would wait for the other side.
private final class OpenFile {
    private let descriptor: Int32
    let size: off_t

    convenience init?(_ name: String, in folder: OpenFolder) {
        self.init(openat(folder.descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
    }

    convenience init?(newFile name: String, in folder: OpenFolder) {
        self.init(openat(folder.descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
    }

    private init?(_ descriptor: Int32) {
        self.descriptor = descriptor
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            size = 0
            return nil
        }
        size = info.st_size
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Less than `count` only at the end. `nil` when the disk refuses.
    func read(_ count: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: count), length = 0
        while length < count {
            let received = bytes[length...].withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if received < 0, errno == EINTR { continue }
            guard received >= 0 else { return nil }
            if received == 0 { break }
            length += received
        }
        bytes.removeLast(count - length)
        return bytes
    }

    func write(_ bytes: [UInt8]) -> Bool {
        var length = 0
        while length < bytes.count {
            let sent = bytes[length...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if sent < 0, errno == EINTR { continue }
            guard sent > 0 else { return false }
            length += sent
        }
        return true
    }

    func sync() -> Bool { fsync(descriptor) == 0 }

    /// Whether the other one has the same up to where this one ends.
    func isStart(of other: OpenFile, _ chunk: Int, _ patience: Patience? = nil) -> Bool {
        while true {
            guard (try? patience?.check()) != nil || patience == nil, let mine = read(chunk) else { return false }
            if mine.isEmpty { return true }
            guard other.read(mine.count) == mine else { return false }
        }
    }
}
