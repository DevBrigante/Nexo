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
    /// What the next service needs to know them again. Names prove nothing.
    struct Marks: Codable, Equatable, Sendable {
        /// Of the worktree, of what Git keeps of it, of the copy of that and of where they wait. The last two are ours.
        var folder, record, copy, room: FileMark
    }

    let id: UUID
    /// Absolute, without links.
    let folder: String
    /// Where Git keeps what is only of this worktree.
    let record: String
    /// `nil` before `prepare`.
    private(set) var marks: Marks?
    /// macOS was asked to take it, or is about to be, and its answer is not known.
    var isGoingToTrash: Bool
    private let moves: FolderMoves
    private let name: String
    private let parent: String
    private let roomName: String
    /// The folder above, the one of ours, the one of the worktree and the copy, wherever they are.
    private var above, around, inside, copy: OpenFolder?

    /// Where the worktree waits.
    var place: String { Self.room(of: folder, id) + "/" + name }

    init(id: UUID, folder: String, record: String, marks: Marks? = nil, isGoingToTrash: Bool = false, moves: FolderMoves) {
        (self.id, self.folder, self.record, self.marks, self.moves) = (id, folder, record, marks, moves)
        (parent, name) = FolderPlace.split(folder) ?? ("/", "")
        roomName = Self.roomName(id)
        self.isGoingToTrash = isGoingToTrash
    }

    /// The folder where one waits.
    static func room(of folder: String, _ id: UUID) -> String {
        "/" + (GitCommand.parts(folder).dropLast() + [roomName(id)]).joined(separator: "/")
    }

    /// Its own and the one where it waits. Both are closed while somebody here has it in hand.
    static func places(of folder: String, _ id: UUID) -> [String] { [folder, room(of: folder, id)] }
    var places: [String] { Self.places(of: folder, id) }

    private static func roomName(_ id: UUID) -> String { ".nexo-removing-" + id.uuidString.lowercased() }

    /// Also when nobody can tell.
    static func isThere(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
    }

    /// Also when nobody can tell.
    var isWaiting: Bool { around?.has(name) ?? Self.isThere(place) }

    /// `nil` when nobody knows.
    var whereabouts: String? {
        if isWaiting { return place }
        return marks != nil && FileMark(folder) == marks?.folder ? folder : nil
    }

    /// To tell the person.
    func stranded(at place: String?) -> StrandedFolder {
        StrandedFolder(id: id, folder: folder, place: place, mayBeInTrash: place == nil && isGoingToTrash)
    }

    /// Makes the folders of ours, still empty, and moves nothing. False when the worktree is not `mark` anymore.
    func prepare(_ mark: FileMark) -> Bool {
        above = OpenFolder(parent)
        inside = above.flatMap { OpenFolder(name, in: $0) }
        guard let above, inside?.mark == mark, let ofRecord = OpenFolder(record)?.mark else { return false }
        around = above.makeFolder(roomName)
        copy = around?.makeFolder(RecordCopy.name)
        guard let ofRoom = around?.mark, let ofCopy = copy?.mark else { return false }
        marks = Marks(folder: mark, record: ofRecord, copy: ofCopy, room: ofRoom)
        return true
    }

    /// False when it did not leave. Whoever asks looks at what is in `place` before anything else.
    func leave() -> Bool {
        guard let above, let around, isRoomOurs, isOnDisk(inside), above.mark(of: name) == marks?.folder else { return false }
        return moves.rename(above.descriptor, name, around.descriptor, name) == 0
    }

    /// The folder of ours is the one that we made, where we made it, and nobody else may open it.
    private var isRoomOurs: Bool {
        guard let marks, let above, let info = around?.info, isOnDisk(around) else { return false }
        return info.st_mode & 0o7777 == 0o700 && around?.mark == marks.room && above.mark(of: roomName) == marks.room
    }

    /// Of this person, and in the same disk as the folder above.
    private func isOnDisk(_ folder: OpenFolder?) -> Bool {
        guard let info = folder?.info, let disk = above?.info?.st_dev else { return false }
        return info.st_uid == getuid() && info.st_dev == disk
    }

    /// False when it is not whole in its place: something else is there, or Git has another worktree by its name.
    func comeBack() -> Bool {
        guard let above, let around, let mark = around.mark(of: name) else { return false }
        let isPacked = isPacked
        // What is not packed goes back as it left, also when somebody put another folder there at the last moment.
        guard !isPacked || (mark == marks?.folder && isOfGit),
              moves.rename(around.descriptor, name, above.descriptor, name) == 0, above.mark(of: name) == mark, !isWaiting,
              !isPacked || unpack()
        else { return false }
        tidyAfterReturn()
        return true
    }

    /// What Git keeps of the worktree goes along with it, and the folder is not of Git anymore: out of the Trash it could
    /// write in the record of another worktree, one that took its name. False when any of it did not go well.
    func pack(_ patience: Patience) -> Bool {
        guard let around, let inside, let copy, let own = OpenFolder(record), own.mark == marks?.record else { return false }
        return RecordCopy.fill(copy, from: own, patience)
            && moves.rename(around.descriptor, RecordCopy.name, inside.descriptor, RecordCopy.name) == 0
            && inside.mark(of: RecordCopy.name) == marks?.copy
            && moves.rename(inside.descriptor, ".git", copy.descriptor, RecordCopy.pointer) == 0
            && copy.sync() && inside.sync()
    }

    private var isPacked: Bool { copy?.mark(of: RecordCopy.pointer) != nil }

    /// Never over a `.git` that somebody made there. Only after `isOfGit`.
    private func unpack() -> Bool {
        guard let inside, let copy else { return false }
        return moves.rename(copy.descriptor, RecordCopy.pointer, inside.descriptor, ".git") == 0
    }

    /// Whether Git still keeps this worktree in the same record. Another one may have taken the name of it by now, and what is
    /// done in this folder would go to the index of that one.
    private var isOfGit: Bool {
        marks != nil && OpenFolder(record)?.mark == marks?.record && WorktreeRecords.leads(record, to: folder)
    }

    /// Whether the path that macOS gets leads to the folder that is open, and through no link.
    var isInRoom: Bool {
        guard isRoomOurs, isOnDisk(inside), around?.mark(of: name) == marks?.folder, let told = inside?.path else { return false }
        return !WorktreeCreation.hasLink(in: "", to: place) && RunningPrograms.name(of: place) == told
    }

    /// Whether this is where macOS put the folder that is open, and not another one that somebody left in its place.
    func isAt(_ url: URL) -> Bool {
        guard let place = inside?.path else { return false }
        if place == url.path { return true }
        let above = url.deletingLastPathComponent().path
        // macOS may tell it through a link, and does not let an app list the Trash.
        return GitCommand.resolved(above).map { $0 + "/" + url.lastPathComponent } == place
    }

    /// Takes away the folder where it waited, when it is empty.
    func tidyRoom() {
        guard let above, let marks, above.mark(of: roomName) == marks.room else { return }
        above.removeFolder(roomName)
    }

    /// Takes away what is ours, by the folders that are open: the copy of what Git still has, and where it waited.
    private func tidyAfterReturn() {
        if let copy, let marks, copy.mark == marks.copy, let own = OpenFolder(record), own.mark == marks.record {
            RecordCopy.discard(copy, of: own)
            for folder in [inside, around] where folder?.mark(of: RecordCopy.name) == marks.copy { folder?.removeFolder(RecordCopy.name) }
        }
        tidyRoom()
    }

    /// Of one that never left.
    func tidy() { marks == nil ? tidyUnmarked() : tidyAfterReturn() }

    /// The folders of ours, without anything to know them by but their names. Each one leaves only while it is empty, and none
    /// with something else beside the copy.
    private func tidyUnmarked() {
        guard let above, let room = OpenFolder(roomName, in: above), isOnDisk(room), room.info.map({ $0.st_mode & 0o7777 }) == 0o700,
              let names = room.names({}), names.allSatisfy({ $0 == RecordCopy.name }) else { return }
        room.removeFolder(RecordCopy.name)
        above.removeFolder(roomName)
    }

    // MARK: In the next service

    enum Recovery: Equatable {
        /// It is whole in its place, and of Git, or never got to leave.
        case over
        /// `nil` when nobody knows where it is.
        case stranded(place: String?)
        /// It never was a place for a worktree.
        case invalid
    }

    /// Takes back one that a service left halfway. What the disk has is what counts: whoever changed the journal may ask for
    /// nothing but the move of a folder of ours, from a place only Nexo makes to the one beside it.
    ///
    /// `answers` asks Git about the folder, once it is back.
    func recover(_ answers: (_ folder: String) -> Bool) -> Recovery {
        guard isWritten else { return .invalid }
        guard marks != nil else {
            if find() { tidyUnmarked() }
            return .over
        }
        guard find() else { return .stranded(place: nil) }
        let isAway = isWaiting
        // The person may have put it back.
        inside = isAway ? around.flatMap { OpenFolder(name, in: $0) } : above.flatMap { OpenFolder(name, in: $0) }
        copy = [inside, around].compactMap(\.self).lazy.compactMap { OpenFolder(RecordCopy.name, in: $0) }
            .first { $0.mark == self.marks?.copy }
        guard !isAway || isRoomOurs, isOnDisk(inside), inside?.mark == marks?.folder, isOfGit,
              isAway ? comeBack() : !isPacked || unpack() else { return .stranded(place: whereabouts) }
        guard WorktreeRecords.record(of: folder) == record else { return .stranded(place: folder) }
        tidyAfterReturn()
        return answers(folder) ? .over : .stranded(place: folder)
    }

    /// Opens what is there of the places that Nexo made. False when the folder above is not there, as with a disk that is not
    /// connected.
    private func find() -> Bool {
        guard !WorktreeCreation.hasLink(in: "", to: parent), let found = OpenFolder(parent) else { return false }
        above = found
        around = OpenFolder(roomName, in: found)
        if around?.mark != marks?.room { around = nil }
        return true
    }

    var isValid: Bool { marks != nil && isWritten }

    private var isWritten: Bool {
        [folder, record].allSatisfy(GitCommand.isPath) && !name.isEmpty
            && folder == (parent == "/" ? "" : parent) + "/" + name
            && !GitCommand.parts(folder).contains { [".", ".."].contains($0) }
    }

    /// The person does not want to hear of it anymore. False when it waits where only Nexo knows.
    func dismiss() -> Bool {
        guard !isValid || !find() || !isWaiting else { return false }
        copy = around.flatMap { OpenFolder(RecordCopy.name, in: $0) }
        if isValid { tidyAfterReturn() }
        return true
    }
}

/// The worktrees that are leaving their place, on the disk before they do. One stays here until it is in the Trash, or whole in
/// its place again, or the person says that it is enough. Showing it to the person is not that.
struct RemovalJournal: Sendable {
    /// Where the worktree waits is not here: it comes from the folder and from the name of the entry.
    private struct Entry: Codable {
        var version = StorageFileVersion.removal
        var folder: String
        var record: String
        /// `nil` until the folders where it waits are made.
        var marks: Departure.Marks?
        var isGoingToTrash: Bool?
    }

    private struct Version: Decodable {
        var version: Int
    }

    private static let suffix = ".json"
    private static let limit = 16 << 10

    let files: PrivateFolder

    @discardableResult
    func write(_ departure: Departure) -> Bool {
        let entry = Entry(
            folder: departure.folder, record: departure.record, marks: departure.marks,
            isGoingToTrash: departure.isGoingToTrash ? true : nil
        )
        guard let data = try? JSONEncoder().encode(entry) else { return false }
        return (try? files.write(Self.name(departure.id), data)) != nil
    }

    /// False when it is still there, or may be.
    @discardableResult
    func remove(_ id: UUID) -> Bool { files.remove(Self.name(id)) }

    /// Also when the disk does not tell, or when only a newer Nexo reads it.
    func has(_ id: UUID) -> Bool { files.readNames()?.contains(Self.name(id)) != false }

    func setAside(_ id: UUID) { files.setAside(Self.name(id)) }

    /// `nil` when the disk does not tell.
    func departures(_ moves: FolderMoves) -> [Departure]? {
        files.readNames()?.sorted().compactMap { name in
            guard name.hasSuffix(Self.suffix), let id = UUID(uuidString: String(name.dropLast(Self.suffix.count))),
                  name == Self.name(id) else { return nil }
            return departure(id, moves)
        }
    }

    /// `nil` also when it cannot be read.
    func departure(_ id: UUID, _ moves: FolderMoves) -> Departure? {
        let data: Data
        switch files.read(Self.name(id), limit: Self.limit) {
        case .data(let found): data = found
        case .invalid:
            setAside(id)
            return nil
        case .missing, .unreadable: return nil
        }
        // One of a newer Nexo is for it to finish.
        if let version = try? JSONDecoder().decode(Version.self, from: data), version.version > StorageFileVersion.removal { return nil }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.version == StorageFileVersion.removal else {
            setAside(id)
            return nil
        }
        return Departure(
            id: id, folder: entry.folder, record: entry.record, marks: entry.marks, isGoingToTrash: entry.isGoingToTrash == true,
            moves: moves
        )
    }

    private static func name(_ id: UUID) -> String { id.uuidString.lowercased() + suffix }
}
