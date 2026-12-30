import Foundation
import NexoStorage

public enum NoteReadResult: Equatable, Sendable {
    case missing
    case current(Note)
    /// The file is damaged or gone, and this is what it had before the last write.
    case recovered(Note)
    /// Nothing in it can be used.
    case damaged
    /// The system refused to read what may be a good note, also after a few tries.
    case unreadable
    case newerVersion
}

private let readLimit = 8 * 1024 * 1024
private let maxRetries = 4

/// What is written in the notes of a project, one file for each. They are of Nexo, and out of the folder of the project.
public struct NotesFolder: Sendable {
    /// No path inside: it may end up in a log or on the screen.
    public struct NotSaved: Error {}

    private let folder: PrivateFolder
    private let pause: @Sendable () -> Void

    public init(base: URL, project: UUID) {
        self.init(base: base, project: project) { usleep(50_000) }
    }

    /// `pause` comes before asking again for what the system refused to read.
    init(base: URL, project: UUID, pause: @escaping @Sendable () -> Void) {
        folder = PrivateFolder(base).subfolder("notes").subfolder(project.uuidString.lowercased())
        self.pause = pause
    }

    private static let current = ".json", previous = ".json.previous"
    private func current(_ id: UUID) -> String { id.uuidString.lowercased() + Self.current }
    private func previous(_ id: UUID) -> String { id.uuidString.lowercased() + Self.previous }
    private func corrupted(_ id: UUID) -> String { current(id) + ".corrupted" }

    /// All the ones with something to read. `nil` when the system refuses to tell.
    public func ids() -> Set<UUID>? {
        folder.readNames().map { names in
            Set(names.compactMap { name in
                let ending = [Self.current, Self.previous].first(where: name.hasSuffix)
                return ending.flatMap { UUID(uuidString: String(name.dropLast($0.count))) }
            })
        }
    }

    // MARK: Reading

    private enum Contents {
        case missing
        case unreadable
        /// `nil` when it is a link, not a file, or too large.
        case damaged(Data?)
        case newer
        case valid(Note, Data)
    }

    /// Changes nothing on the disk.
    public func read(_ id: UUID) -> NoteReadResult {
        var retriesLeft = maxRetries
        func mayRetry() -> Bool {
            guard retriesLeft > 0 else { return false }
            retriesLeft -= 1
            pause()
            return true
        }
        let isMissing: Bool
        switch examine(current(id), of: id, retry: mayRetry) {
        case .newer: return .newerVersion
        // It does not prove damage.
        case .unreadable: return .unreadable
        case .valid(let note, _): return .current(note)
        case .missing: isMissing = true
        case .damaged: isMissing = false
        }
        switch examine(previous(id), of: id, retry: mayRetry) {
        case .newer: return .newerVersion
        case .unreadable: return .unreadable
        case .valid(let note, _): return .recovered(note)
        case .missing where isMissing: return .missing
        case .missing, .damaged: return .damaged
        }
    }

    private struct Body: Codable {
        var version: Int
        var id: UUID
        var kind: Note.Kind
        var text: String
        var done: [Int]?
        var reminder: NoteReminder?
    }

    private func examine(_ name: String, of id: UUID, retry: () -> Bool = { false }) -> Contents {
        let data: Data
        switch folder.read(name, limit: readLimit, retry: retry) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .invalid: return .damaged(nil)
        case .data(let contents): data = contents
        }
        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.version >= 1 else { return .damaged(data) }
        if header.version > StorageFileVersion.notes { return .newer }
        guard let body = try? decoder.decode(Body.self, from: data), body.id == id, body.reminder?.isValid != false
        else { return .damaged(data) }
        return .valid(
            Note(id: id, kind: body.kind, text: body.text, done: Set(body.done ?? []), reminder: body.reminder), data
        )
    }

    // MARK: Writing

    /// A damaged file does not get lost when another takes its place: it stays next to it, as `.corrupted`.
    public func write(_ note: Note) throws(NotSaved) {
        let body = Body(
            version: StorageFileVersion.notes, id: note.id, kind: note.kind, text: note.text,
            done: note.done.isEmpty ? nil : note.done.sorted(), reminder: note.reminder
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let encoded = try? encoder.encode(body), encoded.count <= readLimit else { throw NotSaved() }
        let existing = examine(current(note.id), of: note.id)
        if case .newer = examine(previous(note.id), of: note.id) { throw NotSaved() }
        do {
            switch existing {
            case .missing: break
            // A read failure does not prove damage: the file stays where it is.
            case .unreadable, .newer: throw NotSaved()
            case .valid(_, let bytes): try folder.write(previous(note.id), bytes)
            // A copy: without space on the disk, nothing leaves its place.
            case .damaged(let bytes?): try folder.write(corrupted(note.id), bytes)
            case .damaged(nil): folder.setAside(current(note.id))
            }
            try folder.write(current(note.id), encoded)
        } catch {
            throw NotSaved()
        }
    }

    /// The person took it off the canvas. False when something of it is still there.
    @discardableResult
    public func remove(_ id: UUID) -> Bool {
        // Without the older one first, it would come back in the place of the other.
        folder.remove(previous(id)) && folder.remove(current(id))
    }

    /// The same, for one that nobody could read. The file stays, with another name.
    public func setAside(_ id: UUID) {
        folder.setAside(current(id))
        if case .damaged = examine(previous(id), of: id) { folder.setAside(previous(id)) }
    }

    /// What an interrupted write left behind. Call it only before this window writes anything.
    public func removeLeftovers() { folder.removeLeftovers() }
}
