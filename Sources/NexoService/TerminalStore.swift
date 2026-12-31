import Dispatch
import Foundation
import NexoProtocol
import NexoStorage

/// The terminals on the disk: which ones exist, and the text of each. No command is ever kept.
///
/// Works on its own queue, in the order of the calls, so a text on its way to the disk never comes back after the
/// terminal is removed.
final class TerminalStore: Sendable {
    /// More than this is not opened, because it would not be read back.
    static let maxTerminals = 256
    static let textLimit = 4 << 20
    /// How many times, in all, it asks again for what the system refused to read.
    static let maxRetries = 10

    /// The worktree a terminal was opened in. The path alone does not tell: another one may come to the same folder.
    struct Origin: Codable, Hashable, Sendable {
        /// Of the worktree, as Git writes it: that is how its record is found. The shell may have gone to one inside it.
        var folder: String
        var claim: WorktreeClaim

        /// After what was at `rest` in the worktree, as `FolderPlace` tells it, went to `new`, out of it.
        func moved(_ rest: String, to new: String) -> Origin {
            let top = new.hasSuffix(rest) ? String(new.dropLast(rest.count)) : new
            var moved = self
            moved.folder = top.isEmpty ? "/" : top
            return moved
        }

        /// The file may have been changed by someone else. Without a worktree that can be told from the others, or with a
        /// folder Git would never write, there is nothing to check.
        var isValid: Bool {
            GitCommand.isPath(folder) && FolderPlace.normal(folder) == folder && GitCommand.isPath(claim.project)
                && claim.identity?.isEmpty == false
        }
    }

    struct Entry: Codable, Equatable, Sendable {
        var id: TerminalID
        var project: UUID
        var folder: String
        var grid: Grid
        /// `nil` for one opened out of an area, or before the version 16 of the protocol, and then its folder is enough.
        var origin: Origin?
        /// `nil` for one with the colors of the theme, or from before the version 31 of the protocol.
        var palette: Palette?

        init(id: TerminalID, project: UUID, folder: String, grid: Grid, origin: Origin? = nil, palette: Palette? = nil) {
            self.id = id
            self.project = project
            self.folder = folder
            self.grid = grid
            self.origin = origin
            self.palette = palette
        }

        /// Until the version 7 of the protocol there was only one project, and its records do not name it. One without a
        /// project that can be read is not lost either.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(TerminalID.self, forKey: .id)
            project = (try? container.decode(UUID.self, forKey: .project)) ?? firstProject
            folder = try container.decode(String.self, forKey: .folder)
            grid = try container.decode(Grid.self, forKey: .grid)
            origin = (try? container.decode(Origin.self, forKey: .origin)).flatMap { $0.isValid ? $0 : nil }
            palette = (try? container.decode(Palette.self, forKey: .palette)).flatMap { $0.isValid ? $0 : nil }
        }

        var isValid: Bool {
            folder.hasPrefix("/") && !folder.utf8.contains(0) && grid.isValid
        }
    }

    struct Loaded: Equatable, Sendable {
        var entries: [Entry] = []
        var previous = Session.Previous.ok
        /// Terminals that were open and did not come back.
        var lost = 0
        /// Some text of a closed terminal could not be deleted.
        var hasTextToRemove = false
        /// The system refused to read what may be a good list. It stays on the disk for the next service.
        var isUnread = false
    }

    private static let version = StorageFileVersion.terminals
    private static let listLimit = 1 << 20
    private static let list = "terminals.json"
    private static let previousList = list + ".previous"
    private static let corruptedList = list + ".corrupted"
    private static let textSuffix = ".txt"

    private let folder: PrivateFolder
    private let texts: PrivateFolder
    private let queue = DispatchQueue(label: "nexo.store")
    private let delete: @Sendable (PrivateFolder, _ name: String) -> Bool
    /// The texts that could not be deleted. Only used on the queue.
    private nonisolated(unsafe) var toRemove: Set<String> = []

    // What the system refused to read, and may be good. Until it is read, nothing takes its place. Only used on the queue.

    private let pause: @Sendable () -> Void
    private nonisolated(unsafe) var retriesLeft = TerminalStore.maxRetries
    private nonisolated(unsafe) var isListUnread = false
    /// The terminals of a list that was read too late for this service to open them. They stay in the list.
    private nonisolated(unsafe) var kept: [Entry] = []
    private nonisolated(unsafe) var unreadTexts: Set<String> = []
    /// The texts that were read too late to be shown. They stay above what comes after them.
    private nonisolated(unsafe) var earlierTexts: [String: Data] = [:]
    /// That list told of closed terminals, and some text of theirs could not be deleted.
    private nonisolated(unsafe) var hasLateTextToRemove = false

    /// `delete` and `pause`, which comes before asking again, are only for tests.
    init(
        folder: URL, delete: @escaping @Sendable (PrivateFolder, _ name: String) -> Bool = { $0.remove($1) },
        pause: @escaping @Sendable () -> Void = { usleep(50_000) }
    ) {
        self.folder = PrivateFolder(folder)
        self.delete = delete
        self.pause = pause
        texts = self.folder.subfolder("text")
    }

    // MARK: Reading

    private enum List {
        case missing
        /// `nil` when it is a link, not a file, or too large.
        case damaged(Data?)
        case unreadable
        case newer
        /// A record that is not valid is `nil`.
        case records([Entry?], Data)
    }

    /// Reads what the last service left, before anything is saved. Only the damaged records are lost. A damaged list stays in
    /// its place until `write` has another: what is good in it is nowhere else.
    func load() -> Loaded {
        queue.sync {
            let loaded = readSession(besides: [])
            guard loaded.previous != .newerVersion else { return loaded }
            folder.excludeFromBackup()
            folder.removeLeftovers()
            texts.removeLeftovers()
            isListUnread = loaded.isUnread
            kept = []
            return loaded
        }
    }

    /// The texts of `opened`, which are not in the list yet, are not of closed terminals.
    private func readSession(besides opened: [Entry]) -> Loaded {
        let unread = Loaded(previous: .unreadable, isUnread: true)
        let current = readList(Self.list)
        if case .newer = current { return Loaded(previous: .newerVersion) }
        if case .unreadable = current { return unread }
        if case .records(let records, _) = current {
            let entries = records.compactMap(\.self), lost = records.count - entries.count
            // The copy is older, and is only for a list that cannot be read at all: it does not fill in a record.
            if lost == 0 { removeTexts(except: entries + opened) }
            return Loaded(entries: entries, lost: lost, hasTextToRemove: !toRemove.isEmpty)
        }

        let copy: [Entry]
        switch readList(Self.previousList) {
        case .newer: return Loaded(previous: .newerVersion)
        // It may be the only good one left.
        case .unreadable: return unread
        case .records(let records, _): copy = records.compactMap(\.self)
        case .missing:
            if case .missing = current { return Loaded() }
            copy = []
        case .damaged: copy = []
        }

        // A terminal that was closed has no text any more, and must not come back.
        guard let names = readTextNames() else { return unread }
        let stored = Set(names)
        let recovered = copy.filter { stored.contains(Self.textFile($0.id)) }
        if recovered.isEmpty { return Loaded(previous: .unreadable) }
        // The copy is older than the list: a text it does not know is of a terminal opened later.
        return Loaded(entries: recovered, lost: stored.count { $0.hasSuffix(Self.textSuffix) } - recovered.count)
    }

    /// False when it already asked too many times.
    private func mayRetry() -> Bool {
        guard retriesLeft > 0 else { return false }
        retriesLeft -= 1
        pause()
        return true
    }

    private func readTextNames() -> [String]? {
        while true {
            if let names = texts.readNames() { return names }
            guard mayRetry() else { return nil }
        }
    }

    /// Of a terminal of the last session. `nil` when it is missing, damaged or too large, or when the system refuses, and
    /// then what is saved later goes below it.
    func text(_ id: TerminalID) -> Data? {
        queue.sync {
            switch texts.read(Self.textFile(id), limit: Self.textLimit, retry: mayRetry) {
            case .data(let text): return text
            case .unreadable: unreadTexts.insert(Self.textFile(id))
            case .missing, .invalid: break
            }
            return nil
        }
    }

    private func readText(_ id: TerminalID) -> Data? {
        if case .data(let text) = texts.read(Self.textFile(id), limit: Self.textLimit) { text } else { nil }
    }

    private func readList(_ name: String) -> List {
        let data: Data
        switch folder.read(name, limit: Self.listLimit, retry: mayRetry) {
        case .missing: return .missing
        // It does not prove damage.
        case .unreadable: return .unreadable
        case .invalid: return .damaged(nil)
        case .data(let contents): data = contents
        }

        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { return .damaged(data) }
        if header.version > Self.version { return .newer }
        switch header.version {
        case 1: return readVersion1(data, with: decoder)
        default: return .damaged(data)
        }
    }

    private func readVersion1(_ data: Data, with decoder: JSONDecoder) -> List {
        struct Record: Decodable {
            var entry: Entry?
            init(from decoder: any Decoder) { entry = try? Entry(from: decoder) }
        }
        struct Contents: Decodable { var terminals: [Record] }
        guard let contents = try? decoder.decode(Contents.self, from: data), contents.terminals.count <= Self.maxTerminals
        else { return .damaged(data) }

        var ids: Set<TerminalID> = []
        return .records(contents.terminals.map { record in
            guard let entry = record.entry, entry.isValid, ids.insert(entry.id).inserted else { return nil }
            return entry
        }, data)
    }

    private func removeTexts(except entries: [Entry]) {
        let known = Set(entries.map { Self.textFile($0.id) })
        for name in texts.names() where name.hasSuffix(Self.textSuffix) && !known.contains(name) { removeText(name) }
    }

    private static func textFile(_ id: TerminalID) -> String { id.value.uuidString.lowercased() + textSuffix }

    // MARK: Writing

    /// `foundText` as in `takeLateTextToRemove`.
    func save(entries: [Entry], completion: @escaping @Sendable (_ saved: Bool, _ foundText: Bool) -> Void) {
        queue.async {
            let saved = (try? self.write(entries)) != nil
            completion(saved, self.takeLate())
        }
    }

    /// Saving may be what reads the last session, and finds text of closed terminals. True, once, when some of it could not be
    /// deleted, whether or not the rest was saved.
    func takeLateTextToRemove() -> Bool { queue.sync { takeLate() } }

    private func takeLate() -> Bool {
        defer { hasLateTextToRemove = false }
        return hasLateTextToRemove
    }

    func save(text: Data, of id: TerminalID, completion: @escaping @Sendable (_ saved: Bool) -> Void) {
        queue.async {
            do {
                try self.checkVersion()
                try self.write(text, of: id)
                completion(true)
            } catch { completion(false) }
        }
    }

    /// Only the text. The list without it is saved by whoever closed the terminal. When it is not `done`, `retryRemovals` goes
    /// on trying.
    func remove(_ id: TerminalID, completion: @escaping @Sendable (_ done: Bool) -> Void = { _ in }) {
        queue.async { completion(self.removeText(Self.textFile(id))) }
    }

    /// `done` when no text is left to delete.
    func retryRemovals(completion: @escaping @Sendable (_ done: Bool) -> Void) {
        queue.async { completion(self.removeRemaining()) }
    }

    /// The same, for who is about to exit and waits.
    func retryRemovalsNow() {
        _ = queue.sync { removeRemaining() }
    }

    private func removeRemaining() -> Bool {
        toRemove = toRemove.filter { !delete(texts, $0) }
        return toRemove.isEmpty
    }

    @discardableResult
    private func removeText(_ name: String) -> Bool {
        unreadTexts.remove(name)
        earlierTexts[name] = nil
        let done = delete(texts, name) || delete(texts, name)
        if done { toRemove.remove(name) } else { toRemove.insert(name) }
        return done
    }

    /// Waits for the disk, and for what was already on its way there.
    func saveAll(_ entries: [Entry], texts: [TerminalID: Data]) throws(NexoError) {
        let saved = queue.sync {
            do {
                if !texts.isEmpty { try checkVersion() }
                for (id, text) in texts { try write(text, of: id) }
                try write(entries)
                return true
            } catch {
                return false
            }
        }
        guard saved else { throw .storageFailed }
    }

    private func checkVersion() throws {
        if case .newer = readList(Self.list) { throw NexoError.storageFailed }
        if case .newer = readList(Self.previousList) { throw NexoError.storageFailed }
    }

    private func write(_ opened: [Entry]) throws {
        if isListUnread {
            // There is nothing to add to it.
            if opened.isEmpty { return }
            try readLate(besides: opened)
        }
        let ids = Set(opened.map(\.id)), entries = kept.filter { !ids.contains($0.id) } + opened
        // It would not be read back.
        guard entries.count <= Self.maxTerminals else { throw NexoError.storageFailed }

        struct Contents: Encodable {
            var version = TerminalStore.version
            var terminals: [Entry]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let encoded = try encoder.encode(Contents(terminals: entries))
        guard encoded.count <= Self.listLimit else { throw NexoError.storageFailed }
        let current = readList(Self.list)
        if case .newer = readList(Self.previousList) { throw NexoError.storageFailed }
        if case .newer = current { throw NexoError.storageFailed }
        try folder.prepare()
        folder.excludeFromBackup()
        switch current {
        case .records(let records, let data):
            if data == encoded { return }
            // A copy: without space on the disk, nothing leaves its place.
            try folder.write(records.contains(nil) ? Self.corruptedList : Self.previousList, data)
        case .damaged(let data?): try folder.write(Self.corruptedList, data)
        // Nothing in it was read, and the previous copy is still there.
        case .damaged(nil): folder.setAside(Self.list)
        case .unreadable, .newer: throw NexoError.storageFailed
        case .missing: break
        }
        try folder.write(Self.list, encoded)
    }

    /// The last session, once the system lets it be read. Until then nothing is saved.
    private func readLate(besides opened: [Entry]) throws {
        let known = toRemove, late = readSession(besides: opened)
        if !toRemove.isSubset(of: known) { hasLateTextToRemove = true }
        guard !late.isUnread, late.previous != .newerVersion else { throw NexoError.storageFailed }
        isListUnread = false
        kept = late.entries
    }

    private func write(_ shown: Data, of id: TerminalID) throws {
        let name = Self.textFile(id)
        // A terminal opened again with this id: the text is not of a closed one anymore.
        toRemove.remove(name)
        let text = try joinEarlierText(to: shown, name)
        if readText(id) == text { return }
        try texts.write(name, text)
    }

    /// What the terminal shows does not have the text that could not be read when it came back.
    private func joinEarlierText(to shown: Data, _ name: String) throws -> Data {
        if unreadTexts.contains(name) {
            switch texts.read(name, limit: Self.textLimit) {
            case .unreadable: throw NexoError.storageFailed
            case .data(let text): earlierTexts[name] = text
            case .missing, .invalid: break
            }
            unreadTexts.remove(name)
        }
        guard let earlier = earlierTexts[name], !earlier.isEmpty else { return shown }
        // The end stays, as when a terminal has too much text.
        var end = Data(earlier.suffix(max(0, Self.textLimit - shown.count - 1)))
        if end.count < earlier.count {
            end = Data(end.firstIndex(of: 0x0A).map { end[($0 + 1)...] } ?? end.drop { $0 & 0xC0 == 0x80 })
        }
        if !end.isEmpty, end.last != 0x0A { end.append(0x0A) }
        return end + shown
    }
}
