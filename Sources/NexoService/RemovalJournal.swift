import Foundation
import NexoProtocol
import NexoStorage

/// What takes a folder somewhere else. The tests have their own: none may use the Trash of this Mac.
struct FolderMoves: Sendable {
    /// Never over something that is there. The folders are open, so that nobody changes them on the way. Zero, or why not.
    var rename: @Sendable (_ from: Int32, _ name: String, _ to: Int32, _ newName: String) -> Int32 = { from, name, to, newName in
        renameatx_np(from, name, to, newName, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }
    /// Answers where it is now. macOS uses the Trash of the disk of the folder, and never copies it.
    var trash: @Sendable (_ path: String) throws -> URL? = { path in
        var place: NSURL?
        try FileManager.default.trashItem(at: URL(filePath: path, directoryHint: .isDirectory), resultingItemURL: &place)
        return place as URL?
    }
}

/// A worktree between its place and the Trash. It waits beside where it was, so it never leaves its disk, in a folder of
/// ours with nothing else. Only `FolderMoves` moves it, and nothing here deletes a file of it.
///
/// The folders stay open from the first move to the last, and somebody who renames one of them on the way changes nothing.
final class Departure {
    let id: UUID
    /// Absolute, without links.
    let folder: String
    private let moves: FolderMoves
    private let name: String
    private let parent: String
    private let room: String
    /// The folder above, the one of ours and the one of the worktree. Negative while closed.
    private var above: Int32 = -1, around: Int32 = -1, inside: Int32 = -1

    /// Where the worktree waits.
    var place: String { room + "/" + name }

    init(id: UUID, folder: String, moves: FolderMoves) {
        (self.id, self.folder, self.moves) = (id, folder, moves)
        let parts = GitCommand.parts(folder)
        name = parts.last ?? ""
        parent = "/" + parts.dropLast().joined(separator: "/")
        room = Self.room(of: folder, id)
    }

    deinit { for descriptor in [above, around, inside] where descriptor >= 0 { close(descriptor) } }

    /// The folder where one waits.
    static func room(of folder: String, _ id: UUID) -> String {
        "/" + (GitCommand.parts(folder).dropLast() + [".nexo-removing-" + id.uuidString.lowercased()]).joined(separator: "/")
    }

    /// Also when nobody can tell.
    static func isThere(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
    }

    /// Also when nobody can tell.
    var isWaiting: Bool {
        guard around >= 0 else { return Self.isThere(place) }
        var info = stat()
        return fstatat(around, name, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT
    }

    /// False when it did not leave. Whoever asks looks at what is in `place` before anything else.
    func leave(_ number: UInt64) -> Bool {
        above = Self.open(parent)
        inside = Self.open(name, in: above)
        guard inside >= 0, Self.number(of: name, in: above) == number, mkdirat(above, roomName, 0o700) == 0 else { return false }
        around = Self.open(roomName, in: above)
        return around >= 0 && moves.rename(above, name, around, name) == 0
    }

    /// False when it stays where it waits, because of something in its place.
    func comeBack() -> Bool {
        let number = Self.number(of: name, in: around), pointer = RecordCopy.name + "/" + RecordCopy.pointer
        // Without this it is no worktree. Whoever put another one there keeps it.
        if Self.number(of: pointer, in: inside) != nil {
            guard moves.rename(inside, pointer, inside, ".git") == 0 else { return false }
        }
        guard number != nil, moves.rename(around, name, above, name) == 0, Self.number(of: name, in: above) == number, !isWaiting
        else { return false }
        tidy()
        return true
    }

    /// What Git keeps of the worktree goes along with it, and the folder is not of Git anymore: out of the Trash it could
    /// write in the record of another worktree, one that took its name. False when any of it did not go well.
    func pack(_ record: String) -> Bool {
        let copy = room + "/" + RecordCopy.name
        return RecordCopy.make(of: record, at: copy) && RecordCopy.isSame(record, copy)
            && moves.rename(around, RecordCopy.name, inside, RecordCopy.name) == 0
            && moves.rename(inside, ".git", inside, RecordCopy.name + "/" + RecordCopy.pointer) == 0
            && fsync(inside) == 0
    }

    /// Takes away what is ours: the copy of what Git still has, and the folder where it waited, when it is empty.
    func tidy() {
        if let record = WorktreeRecords.record(of: folder) {
            for place in [folder, room] { RecordCopy.discard(place + "/" + RecordCopy.name, of: record) }
        }
        rmdir(room)
    }

    private var roomName: String { String(room[room.index(after: room.lastIndex(of: "/")!)...]) }

    private static func open(_ folder: String, in above: Int32 = AT_FDCWD) -> Int32 {
        openat(above, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    /// Of a file or folder in its disk. `nil` when it is not there.
    private static func number(of name: String, in folder: Int32) -> UInt64? {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? UInt64(info.st_ino) : nil
    }

    // MARK: In the next service

    enum Recovery: Equatable {
        /// There is nothing more to do about it.
        case over
        /// `nil` when nobody knows where it is.
        case stranded(place: String?)
        /// It never was a place for a worktree.
        case invalid
    }

    /// Takes back one that a service left halfway. What the disk has is what counts: whoever changed the record may ask for
    /// nothing but the move of a folder of ours, from a place only Nexo makes to the one beside it.
    func recover(_ number: UInt64, isGoneExpected: Bool) -> Recovery {
        guard GitCommand.isPath(folder), !name.isEmpty, folder == (parent == "/" ? "" : parent) + "/" + name,
              !GitCommand.parts(folder).contains(where: { [".", ".."].contains($0) }) else { return .invalid }
        var info = stat()
        // The disk may not be connected.
        guard !WorktreeCreation.hasLink(in: "", to: parent), lstat(parent, &info) == 0 else { return .stranded(place: nil) }
        above = Self.open(parent)
        guard above >= 0 else { return .stranded(place: nil) }
        guard isWaiting else {
            guard isGoneExpected || Self.number(of: name, in: above) == number else { return .stranded(place: nil) }
            tidy()
            return .over
        }
        around = Self.open(roomName, in: above)
        inside = Self.open(name, in: around)
        guard [around, inside].allSatisfy({ $0 >= 0 && Self.isOurs($0, info.st_dev) }),
              Self.number(of: name, in: around) == number, comeBack() else { return .stranded(place: place) }
        return .over
    }

    private static func isOurs(_ descriptor: Int32, _ disk: dev_t) -> Bool {
        var info = stat()
        return fstat(descriptor, &info) == 0 && info.st_uid == getuid() && info.st_dev == disk
    }
}

/// What Git keeps of one worktree, copied to its folder: what was staged, where the branch was before, its own settings.
/// It is for the person to find in the Trash, and nothing of Nexo reads it there.
enum RecordCopy {
    static let name = ".nexo-worktree"
    /// The `.git` of the folder, which named the record.
    static let pointer = "git-pointer"

    /// The monitor of Git keeps nothing of the person there, and leaves by itself when the folder does.
    static func isOfMonitor(_ name: String) -> Bool { name.hasPrefix("fsmonitor--daemon") }

    /// Only new files, and on the disk before it answers.
    static func make(of record: String, at copy: String) -> Bool {
        guard mkdir(copy, 0o700) == 0, let names = names(record) else { return false }
        for name in names {
            let (from, to) = (record + "/" + name, copy + "/" + name)
            switch kind(from) {
            case S_IFDIR: guard make(of: from, at: to) else { return false }
            case S_IFREG: guard let data = content(from), write(data, to) else { return false }
            default: return false
            }
        }
        let descriptor = open(copy, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { close(descriptor) }
        return fsync(descriptor) == 0
    }

    static func isSame(_ record: String, _ copy: String) -> Bool {
        guard let names = names(record), names == self.names(copy) else { return false }
        return names.allSatisfy { name in
            let (one, other) = (record + "/" + name, copy + "/" + name)
            guard kind(one) == kind(other) else { return false }
            if kind(one) == S_IFDIR { return isSame(one, other) }
            guard let data = content(one) else { return false }
            return data == content(other)
        }
    }

    /// Takes away only what is still in the record, also when the copy was not finished. Anything else stays.
    static func discard(_ copy: String, of record: String) {
        guard kind(copy) == S_IFDIR else { return }
        for name in names(copy) ?? [] {
            let (one, other) = (copy + "/" + name, record + "/" + name)
            if kind(one) == S_IFDIR {
                discard(one, of: other)
            } else if let data = content(one), let whole = content(other), whole.starts(with: data) {
                unlink(one)
            }
        }
        rmdir(copy)
    }

    private static func names(_ folder: String) -> [String]? {
        (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { !isOfMonitor($0) }.sorted()
    }

    private static func kind(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    private static func content(_ path: String) -> Data? {
        guard kind(path) == S_IFREG else { return nil }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        return try? FileHandle(fileDescriptor: descriptor, closeOnDealloc: true).readToEnd() ?? Data()
    }

    private static func write(_ data: Data, _ path: String) -> Bool {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return false }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return (try? file.write(contentsOf: data)) != nil && fsync(descriptor) == 0
    }
}

/// The worktrees that left their place, on the disk before they do. What a service leaves halfway, the next one finishes.
struct RemovalJournal: Sendable {
    enum Phase: String, Codable {
        /// Not in the Trash. If it is in no place that Nexo knows, somebody has to hear of it.
        case leaving
        /// macOS was asked to take it. If it does not wait anymore, it went.
        case trashing
        /// The person knows where it waits, and may take it from there.
        case told
    }

    /// Where the worktree waits is not here: it comes from the folder and from the name of the record.
    private struct Record: Codable {
        var version = 1
        var folder: String
        /// Of the folder in its disk.
        var number: UInt64
        var phase: Phase
    }

    private struct Version: Decodable {
        var version: Int
    }

    private static let suffix = ".json"
    private static let limit = 8 << 10

    let files: PrivateFolder

    func write(_ departure: Departure, _ number: UInt64, _ phase: Phase) -> Bool {
        write(departure.id, Record(folder: departure.folder, number: number, phase: phase))
    }

    private func write(_ id: UUID, _ record: Record) -> Bool {
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return (try? files.write(Self.name(id), data)) != nil
    }

    func remove(_ id: UUID) { files.remove(Self.name(id)) }

    /// `isUnderway` tells the ones of this service, which are not halfway. The ones that nobody can finish are the answer.
    func recover(_ moves: FolderMoves, isUnderway: (UUID) -> Bool) -> [StrandedFolder] {
        files.names().sorted().compactMap { name in
            guard name.hasSuffix(Self.suffix), let id = UUID(uuidString: String(name.dropLast(Self.suffix.count))),
                  name == Self.name(id), !isUnderway(id) else { return nil }
            let data: Data
            switch files.read(name, limit: Self.limit) {
            case .data(let found): data = found
            case .invalid:
                files.setAside(name)
                return nil
            case .missing, .unreadable: return nil
            }
            // One of a newer Nexo is for it to finish.
            if let version = try? JSONDecoder().decode(Version.self, from: data), version.version > 1 { return nil }
            guard var record = try? JSONDecoder().decode(Record.self, from: data) else {
                files.setAside(name)
                return nil
            }
            let departure = Departure(id: id, folder: record.folder, moves: moves)
            switch departure.recover(record.number, isGoneExpected: record.phase != .leaving) {
            case .over: remove(id)
            case .invalid: files.setAside(name)
            case .stranded(let place):
                if place != nil, record.phase != .told {
                    record.phase = .told
                    _ = write(id, record)
                }
                return StrandedFolder(folder: record.folder, place: place)
            }
            return nil
        }
    }

    private static func name(_ id: UUID) -> String { id.uuidString.lowercased() + suffix }
}
