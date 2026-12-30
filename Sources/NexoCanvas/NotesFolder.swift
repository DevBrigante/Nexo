import Foundation
import NexoStorage

public enum NoteReadResult: Equatable, Sendable {
    case missing
    case current(Note)
    /// The file is damaged or gone, and this is what it had before the last write.
    case recovered(Note)
    /// Only the time of its reminder says nothing.
    case withoutReminder(Note)
    /// Nothing in it can be used.
    case damaged
    /// The system refused to read what may be a good note, also after a few tries.
    case unreadable
    case newerVersion
}

/// What the disk had of the notes of a project, for `NoteBook.take`.
public struct NotesReading: Sendable {
    /// `nil` when the system does not tell which ones there are.
    let results: [UUID: NoteReadResult]?
}

private let readLimit = 8 * 1024 * 1024
/// For all that is read at once, however many files the system refuses.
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

    /// The disk may take its time with this, so it is never for the main actor. Without `wanted` it is the first time that this
    /// window reads them, before it writes anything.
    func reading(_ wanted: Set<UUID>?) -> NotesReading {
        if wanted == nil { removeLeftovers() }
        guard let ids = wanted ?? ids() else { return NotesReading(results: nil) }
        var retriesLeft = maxRetries
        return NotesReading(results: Dictionary(uniqueKeysWithValues: ids.map { ($0, read($0, retriesLeft: &retriesLeft)) }))
    }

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
        /// No data when it is a link, not a file, or too large. The note is what can still be used of it.
        case damaged(Data?, Note? = nil)
        case newer
        case valid(Note, Data)

        /// Nexo knows all that is in it, and may put something else in its place.
        var isUsable: Bool {
            switch self {
            case .missing, .valid: true
            case .unreadable, .damaged, .newer: false
            }
        }
    }

    /// Changes nothing on the disk.
    public func read(_ id: UUID) -> NoteReadResult {
        var retriesLeft = maxRetries
        return read(id, retriesLeft: &retriesLeft)
    }

    private func read(_ id: UUID, retriesLeft: inout Int) -> NoteReadResult {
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
        case .damaged(_, let note?): return .withoutReminder(note)
        case .damaged(_, nil): isMissing = false
        }
        switch examine(previous(id), of: id, retry: mayRetry) {
        case .newer: return .newerVersion
        case .unreadable: return .unreadable
        case .valid(let note, _), .damaged(_, let note?): return .recovered(note)
        case .missing where isMissing: return .missing
        case .missing, .damaged(_, nil): return .damaged
        }
    }

    /// What is wrong in it takes nothing else of the note along.
    private struct Reminder: Codable {
        var value: NoteReminder?

        init(_ value: NoteReminder) { self.value = value }
        init(from decoder: any Decoder) throws {
            let found = try? NoteReminder(from: decoder)
            value = found?.isValid == true ? found : nil
        }
        func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
    }

    private struct Body: Codable {
        var version: Int
        var id: UUID
        var kind: Note.Kind
        var text: String
        var done: [Int]?
        var reminder: Reminder?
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
        guard let body = try? decoder.decode(Body.self, from: data), body.id == id else { return .damaged(data) }
        // Nexo writes no other line endings, and somebody else may have been here.
        let text = Note.clean(body.text)
        var note = Note(id: id, kind: body.kind, text: text, done: Set(body.done ?? []), reminder: body.reminder?.value)
        guard body.reminder != nil, note.reminder == nil else { return .valid(note, data) }
        if note.kind == .reminder { note.kind = .text }
        return .damaged(data, note)
    }

    // MARK: Writing

    /// A file that Nexo cannot use does not get lost when another takes its place: it stays next to it, as `.corrupted`.
    public func write(_ note: Note) throws(NotSaved) {
        let body = Body(
            version: StorageFileVersion.notes, id: note.id, kind: note.kind, text: note.text,
            done: note.done.isEmpty ? nil : note.done.sorted(), reminder: note.reminder.map(Reminder.init)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        guard let encoded = try? encoder.encode(body), encoded.count <= readLimit else { throw NotSaved() }
        let existing = examine(current(note.id), of: note.id), older = examine(previous(note.id), of: note.id)
        do {
            switch existing {
            // A read failure does not prove damage: the file stays where it is.
            case .unreadable, .newer: throw NotSaved()
            case .valid(_, let bytes):
                if !older.isUsable { try setAside(previous(note.id)) }
                try folder.write(previous(note.id), bytes)
            case .missing, .damaged:
                // It may be all there is of the note.
                switch older {
                case .unreadable, .newer: throw NotSaved()
                case .missing, .damaged, .valid: break
                }
                // A copy: without space on the disk, nothing leaves its place.
                if case .damaged(let bytes?, _) = existing {
                    try copyAside(current(note.id), bytes)
                } else if case .damaged(nil, _) = existing {
                    try setAside(current(note.id))
                }
            }
            try folder.write(current(note.id), encoded)
        } catch {
            throw NotSaved()
        }
    }

    /// The person took it off the canvas. What Nexo cannot read is not of the note they saw, and stays with another name.
    /// False when the note may still come back.
    @discardableResult
    public func remove(_ id: UUID) -> Bool {
        // Without the older one first, it would come back in the place of the other.
        [previous(id), current(id)].allSatisfy { name in
            examine(name, of: id).isUsable ? folder.remove(name) : (try? setAside(name)) != nil
        }
    }

    // MARK: Aside

    private static let aside = ".corrupted"

    /// Nothing that was already there loses its place.
    private func freeName(for name: String) throws(NotSaved) -> String {
        guard let taken = folder.readNames().map(Set.init) else { throw NotSaved() }
        var free = name + Self.aside, count = 1
        while taken.contains(free) {
            count += 1
            free = "\(name)\(Self.aside)-\(count)"
        }
        return free
    }

    private func setAside(_ name: String) throws(NotSaved) {
        guard folder.setAside(name, as: try freeName(for: name)) else { throw NotSaved() }
    }

    /// Only once, also when what comes after it fails and is tried again.
    private func copyAside(_ name: String, _ bytes: Data) throws {
        let copies = (folder.readNames() ?? []).filter { $0.hasPrefix(name + Self.aside) }
        guard !copies.contains(where: { folder.read($0, limit: readLimit) == .data(bytes) }) else { return }
        try folder.write(try freeName(for: name), bytes)
    }

    /// What an interrupted write left behind. Call it only before this window writes anything.
    public func removeLeftovers() { folder.removeLeftovers() }
}
