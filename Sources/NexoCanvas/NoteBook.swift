import Foundation

/// The notes of one project, as they are now. What the person writes is here first, and goes to the disk with `save`.
@MainActor
public final class NoteBook {
    /// Why the text of a note does not show. Its file stays as it is.
    public enum Problem: Equatable, Sendable {
        case damaged, unreadable, newerVersion
        /// The disk did not answer yet. Until then nobody knows what is in it, and nothing is written over it.
        case notReadYet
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
    private var wasTried = false
    /// The files stay as they are from here on.
    private var isClosed = false

    public init(folder: NotesFolder) { self.folder = folder }

    /// Reads the files the first time, and later only the ones the system had refused to read. It may take long: whoever calls
    /// it does that away from the main actor, and gives the result to `take`.
    public var reading: @Sendable () -> NotesReading {
        let wanted = isRead ? Set(problems.filter { $0.value == .unreadable }.keys) : nil
        return { [folder] in folder.reading(wanted) }
    }

    /// What came of `reading`. `nil` with nothing new to tell.
    @discardableResult
    public func take(_ reading: NotesReading) -> Findings? {
        wasTried = true
        guard !isClosed, let results = reading.results else { return nil }
        var findings = Findings()
        let isFirst = problems.isEmpty
        isRead = true
        for (id, result) in results where notes[id] == nil { take(result, of: id, &findings) }
        return findings == Findings() || (!isFirst && findings.unreadable == results.count) ? nil : findings
    }

    private func take(_ result: NoteReadResult, of id: UUID, _ findings: inout Findings) {
        problems[id] = nil
        switch result {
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

    /// There is something that `reading` would ask the system for.
    public var needsReading: Bool { !isRead || problems.values.contains(.unreadable) }

    /// The system did not let Nexo read some of them, and `reading` asks again.
    public var isUnreadable: Bool { wasTried && needsReading }

    public func problem(of id: UUID) -> Problem? { problems[id] ?? (isRead ? nil : wasTried ? .unreadable : .notReadYet) }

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

    /// Whether `remove` would do something: what nobody could read yet may be a good note.
    public func mayRemove(_ id: UUID) -> Bool { note(id) != nil || problems[id] == .damaged }

    /// Takes the note away, with its file. Returns what it had. One that could not be read leaves the canvas, and its file
    /// stays with another name.
    @discardableResult
    public func remove(_ id: UUID) -> Note? {
        guard let note = note(id) else {
            guard mayRemove(id) else { return nil }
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
