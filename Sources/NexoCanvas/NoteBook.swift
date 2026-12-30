import Foundation

/// The notes of one project, as they are now. What the person writes is here first, and goes to the disk with `save`.
@MainActor
public final class NoteBook {
    /// Why the text of a note does not show. Its file stays as it is.
    public enum Problem: Equatable, Sendable {
        case damaged, unreadable, newerVersion
    }

    /// What there is to tell about the files, once.
    public struct Findings: Equatable, Sendable {
        public var recovered = 0
        /// The rest of the note is there.
        public var reminders = 0
        public var damaged = 0
        public var unreadable = 0
        public var newer = 0
    }

    private let folder: NotesFolder
    private var notes: [UUID: Note] = [:]
    private var problems: [UUID: Problem] = [:]
    /// Not on the disk yet.
    private var unsaved: Set<UUID> = []
    /// The person took them away, and their files are still there.
    private var leaving: Set<UUID> = []
    private var isRead = false
    /// The files stay as they are from here on.
    private var isClosed = false

    public init(folder: NotesFolder) { self.folder = folder }

    /// Reads the files the first time, and later only the ones the system had refused to read. `nil` with nothing new.
    @discardableResult
    public func read() -> Findings? {
        var findings = Findings(), wanted: Set<UUID>
        if isRead {
            wanted = Set(problems.filter { $0.value == .unreadable }.keys)
        } else {
            folder.removeLeftovers()
            guard let ids = folder.ids() else { return nil }
            isRead = true
            wanted = ids
        }
        let isFirst = problems.isEmpty
        for id in wanted where notes[id] == nil { find(id, &findings) }
        return findings == Findings() || (!isFirst && findings.unreadable == wanted.count) ? nil : findings
    }

    private func find(_ id: UUID, _ findings: inout Findings) {
        problems[id] = nil
        switch folder.read(id) {
        case .missing: break
        case .current(let note): notes[id] = note
        case .recovered(let note):
            notes[id] = note
            // The damaged file goes aside with the next write.
            unsaved.insert(id)
            findings.recovered += 1
        case .withoutReminder(let note):
            notes[id] = note
            unsaved.insert(id)
            findings.reminders += 1
        case .damaged:
            problems[id] = .damaged
            findings.damaged += 1
        case .unreadable:
            problems[id] = .unreadable
            findings.unreadable += 1
        case .newerVersion:
            problems[id] = .newerVersion
            findings.newer += 1
        }
    }

    /// The system did not let Nexo read some of them, and `read` asks again.
    public var isUnreadable: Bool { !isRead || problems.values.contains(.unreadable) }

    public func problem(of id: UUID) -> Problem? { problems[id] ?? (isRead ? nil : .unreadable) }

    /// A blank one, for a place where nothing was written yet. `nil` when what is there cannot be read.
    public func note(_ id: UUID) -> Note? { problem(of: id) == nil ? notes[id] ?? Note(id: id) : nil }

    /// Notes without a place among these, as when the layout was lost. A blank one is not missed.
    public func lost(from placed: Set<UUID>) -> [UUID] {
        notes.values.filter { !placed.contains($0.id) && !$0.isBlank }.map(\.id).sorted { $0.uuidString < $1.uuidString }
    }

    // MARK: Changes

    /// `true` if something changed.
    @discardableResult
    public func change(_ id: UUID, _ change: (inout Note) -> Void) -> Bool {
        guard let before = note(id) else { return false }
        var after = before
        change(&after)
        guard after != before else { return false }
        // The next write takes the place of what the disk did not let go.
        leaving.remove(id)
        notes[id] = after
        unsaved.insert(id)
        return true
    }

    /// Takes the note away, with its file. Returns what it had. One that could not be read leaves the canvas, and its file
    /// stays with another name.
    @discardableResult
    public func remove(_ id: UUID) -> Note? {
        guard let note = note(id) else {
            guard problems[id] == .damaged else { return nil }
            problems[id] = nil
            if !isClosed { folder.remove(id) }
            return nil
        }
        notes[id] = nil
        unsaved.remove(id)
        if isClosed || !folder.remove(id) { leaving.insert(id) }
        return note
    }

    /// The person wants it back.
    public func restore(_ note: Note) {
        leaving.remove(note.id)
        notes[note.id] = note
        unsaved.insert(note.id)
    }

    // MARK: Disk

    /// Something of a note is not on the disk yet, or is still there after the person took the note away.
    public var hasUnsaved: Bool { !unsaved.isEmpty || !leaving.isEmpty }

    /// What does not go to the disk stays here, for the next time. False when that happened to any of them.
    @discardableResult
    public func save() -> Bool {
        guard !isClosed else { return true }
        leaving = leaving.filter { !folder.remove($0) }
        for id in unsaved {
            guard let note = notes[id] else { continue }
            if (try? folder.write(note)) != nil { unsaved.remove(id) }
        }
        return !hasUnsaved
    }

    /// Everything was saved, or left as it was because the person said so.
    public func close() { isClosed = true }

    // MARK: Reminders

    /// The ones to tell now, from the oldest to the newest.
    public func due(at now: WallTime) -> [Note] {
        notes.values.compactMap { note in note.reminder.map { (note: note, reminder: $0) } }
            .filter { $0.reminder.isDue(at: now) }
            .sorted { ($0.reminder.next, $0.note.id.uuidString) < ($1.reminder.next, $1.note.id.uuidString) }
            .map(\.note)
    }

    /// The first time to come.
    public func nextReminder(after now: WallTime) -> WallTime? {
        notes.values.compactMap(\.reminder).filter { !$0.isDue(at: now) }.map(\.next).min()
    }
}
