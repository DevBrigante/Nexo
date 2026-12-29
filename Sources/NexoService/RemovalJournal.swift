import Foundation
import NexoProtocol
import NexoStorage

/// The two things that take a folder somewhere else. The tests have their own: none may use the Trash of this Mac.
struct FolderMoves: Sendable {
    /// Never over something that is there. The folders are open, so that nobody changes them on the way. Zero, or why not.
    var rename: @Sendable (_ from: Int32, _ to: Int32, _ name: String) -> Int32 = { from, to, name in
        renameatx_np(from, name, to, name, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }
    /// macOS may take it from the disk of another folder to the Trash of that disk, and never copies it.
    var trash: @Sendable (_ path: String) throws -> Void = {
        try FileManager.default.trashItem(at: URL(filePath: $0, directoryHint: .isDirectory), resultingItemURL: nil)
    }
}

/// A worktree between its place and the Trash. It waits beside where it was, so it never leaves its disk, in a folder with
/// nothing else. Only `FolderMoves` moves it, and nothing here deletes a file.
struct Departure {
    let id: UUID
    /// Absolute, without links.
    let folder: String
    let moves: FolderMoves

    private var parent: String { "/" + GitCommand.parts(folder).dropLast().joined(separator: "/") }
    private var name: String { GitCommand.parts(folder).last ?? "" }
    private var roomName: String { ".nexo-removing-" + id.uuidString.lowercased() }
    private var room: String { parent == "/" ? "/" + roomName : parent + "/" + roomName }
    /// Where the worktree waits.
    var place: String { room + "/" + name }

    var isWaiting: Bool { Self.isThere(place) }
    private var isHome: Bool { Self.isThere(folder) }

    /// Also when nobody can tell.
    static func isThere(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
    }

    /// False when it did not leave.
    func leave() -> Bool {
        guard mkdir(room, 0o700) == 0 else { return false }
        let hasLeft = move(home: false)
        if !hasLeft { clear() }
        return hasLeft
    }

    /// False when it stays where it waits, because of something in its place.
    func comeBack() -> Bool {
        let isBack = move(home: true)
        if isBack { clear() }
        return isBack
    }

    /// Only when it is empty.
    func clear() { rmdir(room) }

    /// What counts is where the folder is after it, and not what the system said.
    private func move(home: Bool) -> Bool {
        let outside = Self.descriptor(of: parent), inside = Self.descriptor(of: room)
        defer { for descriptor in [outside, inside] where descriptor >= 0 { close(descriptor) } }
        guard outside >= 0, inside >= 0 else { return false }
        _ = home ? moves.rename(inside, outside, name) : moves.rename(outside, inside, name)
        return isWaiting != home
    }

    private static func descriptor(of folder: String) -> Int32 {
        open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    // MARK: In the next service

    /// Takes back one that a service left halfway. `nil` when there is nothing more to do about it. What the disk has is what
    /// counts: whoever changed the record may ask for nothing but the move of a folder of ours, from a place only Nexo makes
    /// to the one beside it.
    func recover(_ number: UInt64) -> Recovery {
        guard GitCommand.isPath(folder), !name.isEmpty, folder == (parent == "/" ? "" : parent) + "/" + name,
              !GitCommand.parts(folder).contains(where: { [".", ".."].contains($0) }),
              // The disk may not be connected.
              !WorktreeCreation.hasLink(in: "", to: parent), let above = Self.look(parent) else { return .unknown }
        guard isWaiting else {
            clear()
            return .over
        }
        guard let around = Self.look(room), let waiting = Self.look(place), !isHome,
              [around, waiting].allSatisfy({ $0.st_uid == getuid() && $0.st_dev == above.st_dev }),
              UInt64(waiting.st_ino) == number, comeBack() else { return .stranded }
        return .over
    }

    enum Recovery { case over, stranded, unknown }

    /// `nil` when it is not a folder.
    private static func look(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR ? info : nil
    }
}

/// The worktrees that left their place, on the disk before they do. What a service leaves halfway, the next one finishes.
struct RemovalJournal: Sendable {
    /// Where the worktree waits is not here: it comes from the folder and from the name of the record.
    private struct Record: Codable {
        var version = 1
        var folder: String
        /// Of the folder in its disk.
        var number: UInt64
    }

    private static let suffix = ".json"
    private static let limit = 8 << 10

    let files: PrivateFolder

    func add(_ departure: Departure, _ number: UInt64) -> Bool {
        guard let data = try? JSONEncoder().encode(Record(folder: departure.folder, number: number)) else { return false }
        return (try? files.write(Self.name(departure.id), data)) != nil
    }

    func remove(_ id: UUID) { files.remove(Self.name(id)) }

    /// `isUnderway` tells the ones of this service, which are not halfway. The ones that nobody can finish are the answer.
    func recover(_ moves: FolderMoves, isUnderway: (UUID) -> Bool) -> [StrandedFolder] {
        files.names().sorted().compactMap { name in
            guard name.hasSuffix(Self.suffix), let id = UUID(uuidString: String(name.dropLast(Self.suffix.count))),
                  name == Self.name(id), !isUnderway(id), case .data(let data) = files.read(name, limit: Self.limit),
                  let record = try? JSONDecoder().decode(Record.self, from: data), record.version == 1 else { return nil }
            let departure = Departure(id: id, folder: record.folder, moves: moves)
            switch departure.recover(record.number) {
            case .over: remove(id)
            case .unknown: break
            case .stranded: return StrandedFolder(folder: departure.folder, place: departure.place)
            }
            return nil
        }
    }

    private static func name(_ id: UUID) -> String { id.uuidString.lowercased() + suffix }
}
