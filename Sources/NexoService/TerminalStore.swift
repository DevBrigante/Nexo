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

    struct Entry: Codable, Equatable, Sendable {
        var id: TerminalID
        var project: UUID
        var folder: String
        var grid: Grid

        init(id: TerminalID, project: UUID, folder: String, grid: Grid) {
            self.id = id
            self.project = project
            self.folder = folder
            self.grid = grid
        }

        /// Until the version 7 of the protocol there was only one project, and its records do not name it. One without a
        /// project that can be read is not lost either.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(TerminalID.self, forKey: .id)
            project = (try? container.decode(UUID.self, forKey: .project)) ?? firstProject
            folder = try container.decode(String.self, forKey: .folder)
            grid = try container.decode(Grid.self, forKey: .grid)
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
    }

    private static let version = 1
    private static let listLimit = 1 << 20
    private static let list = "terminals.json"
    private static let previousList = list + ".previous"
    private static let textSuffix = ".txt"

    private let folder: PrivateFolder
    private let texts: PrivateFolder
    private let queue = DispatchQueue(label: "nexo.store")
    private let delete: @Sendable (PrivateFolder, _ name: String) -> Bool
    /// The texts that could not be deleted. Only used on the queue.
    private nonisolated(unsafe) var toRemove: Set<String> = []

    /// `delete` is only for tests.
    init(folder: URL, delete: @escaping @Sendable (PrivateFolder, _ name: String) -> Bool = { $0.remove($1) }) {
        self.folder = PrivateFolder(folder)
        self.delete = delete
        texts = self.folder.subfolder("text")
    }

    // MARK: Reading

    private enum List {
        case missing
        case damaged
        case newer
        /// A record that is not valid is `nil`.
        case records([Entry?], Data)
    }

    /// Reads what the last service left, before anything is saved. Only the damaged records are lost.
    func load() -> Loaded {
        queue.sync {
            folder.excludeFromBackup()
            folder.removeLeftovers()
            texts.removeLeftovers()

            let current = readList(Self.list)
            if case .newer = current { return Loaded(previous: .newerVersion) }
            if case .records(let records, _) = current {
                let entries = records.compactMap(\.self), lost = records.count - entries.count
                // The copy is older, and is only for a list that cannot be read at all: it does not fill in a record.
                if lost == 0 { removeTexts(except: entries) } else { folder.setAside(Self.list) }
                return Loaded(entries: entries, lost: lost, hasTextToRemove: !toRemove.isEmpty)
            }

            let copy: [Entry]
            switch readList(Self.previousList) {
            case .newer: return Loaded(previous: .newerVersion)
            case .records(let records, _): copy = records.compactMap(\.self)
            case .missing:
                if case .missing = current { return Loaded() }
                copy = []
            case .damaged: copy = []
            }

            folder.setAside(Self.list)
            // A terminal that was closed has no text any more, and must not come back.
            let stored = Set(texts.names())
            let recovered = copy.filter { stored.contains(Self.textFile($0.id)) }
            if recovered.isEmpty { return Loaded(previous: .unreadable) }
            // The copy is older than the list: a text it does not know is of a terminal opened later.
            return Loaded(entries: recovered, lost: stored.count { $0.hasSuffix(Self.textSuffix) } - recovered.count)
        }
    }

    /// `nil` when it is missing, damaged or too large.
    func text(_ id: TerminalID) -> Data? {
        queue.sync { readText(id) }
    }

    private func readText(_ id: TerminalID) -> Data? {
        if case .data(let text) = texts.read(Self.textFile(id), limit: Self.textLimit) { text } else { nil }
    }

    private func readList(_ name: String) -> List {
        let data: Data
        switch folder.read(name, limit: Self.listLimit) {
        case .missing: return .missing
        case .unreadable, .invalid: return .damaged
        case .data(let contents): data = contents
        }

        struct Header: Decodable { var version: Int }
        struct Record: Decodable {
            var entry: Entry?
            init(from decoder: any Decoder) { entry = try? Entry(from: decoder) }
        }
        struct Contents: Decodable { var terminals: [Record] }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data), header.version >= Self.version else { return .damaged }
        if header.version > Self.version { return .newer }
        guard let contents = try? decoder.decode(Contents.self, from: data), contents.terminals.count <= Self.maxTerminals
        else { return .damaged }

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

    func save(entries: [Entry], completion: @escaping @Sendable (_ saved: Bool) -> Void) {
        queue.async { completion((try? self.write(entries)) != nil) }
    }

    func save(text: Data, of id: TerminalID, completion: @escaping @Sendable (_ saved: Bool) -> Void) {
        queue.async { completion((try? self.write(text, of: id)) != nil) }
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
        let done = delete(texts, name) || delete(texts, name)
        if done { toRemove.remove(name) } else { toRemove.insert(name) }
        return done
    }

    /// Waits for the disk, and for what was already on its way there.
    func saveAll(_ entries: [Entry], texts: [TerminalID: Data]) throws(NexoError) {
        let saved = queue.sync {
            do {
                for (id, text) in texts { try write(text, of: id) }
                try write(entries)
                return true
            } catch {
                return false
            }
        }
        guard saved else { throw .storageFailed }
    }

    private func write(_ entries: [Entry]) throws {
        struct Contents: Encodable {
            var version = TerminalStore.version
            var terminals: [Entry]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let encoded = try encoder.encode(Contents(terminals: entries))
        guard encoded.count <= Self.listLimit else { throw NexoError.storageFailed }
        try folder.prepare()
        folder.excludeFromBackup()
        if case .records(let records, let data) = readList(Self.list) {
            if data == encoded { return }
            if !records.contains(nil) { try folder.write(Self.previousList, data) }
        }
        try folder.write(Self.list, encoded)
    }

    private func write(_ text: Data, of id: TerminalID) throws {
        // A terminal opened again with this id: the text is not of a closed one anymore.
        toRemove.remove(Self.textFile(id))
        if readText(id) == text { return }
        try texts.write(Self.textFile(id), text)
    }
}
