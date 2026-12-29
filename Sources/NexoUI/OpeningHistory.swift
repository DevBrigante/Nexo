import Foundation
import NexoProtocol
import NexoStorage

/// One visit at a time. An unanswered question is not an attempt to restore anything.
@MainActor
final class OpeningHistory {
    private struct Record: Codable {
        var version = 1
        var boot: UUID
        var crashes = 0
        var opening = false
        /// nil before a choice, also when the person has no more terminals to recover.
        var kept: Set<TerminalID>?
    }

    private let folder: PrivateFolder
    var write: (PrivateFolder, String, Data) throws -> Void = { try $0.write($1, $2) }
    private let boot: UUID
    private let clock: any Clock<Duration>
    private var records: [UUID: Record] = [:]
    private var previous: [UUID: Data] = [:]
    private var unreadable: Set<UUID> = []
    private var visit: UUID?
    private var timer: Task<Void, Never>?
    private(set) var retrying: UUID?
    private var appeared = false

    init(base: URL, boot: UUID, clock: any Clock<Duration>) {
        folder = PrivateFolder(base).subfolder("openings")
        self.boot = boot
        self.clock = clock
    }

    deinit { timer?.cancel() }

    /// The service lists every project, including ones missing from the workspace file. Read their exclusions first.
    func read() {
        folder.removeLeftovers()
        for name in folder.names() where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(5))), name == file(id) else { continue }
            switch folder.read(name, limit: 64 << 10) {
            case .missing, .invalid: continue
            case .unreadable: unreadable.insert(id)
            case .data(let data):
                guard var record = try? JSONDecoder().decode(Record.self, from: data),
                      record.version == 1, record.crashes >= 0, record.crashes < Int.max,
                      record.kept == nil || record.crashes >= 2 else { continue }
                previous[id] = data
                if record.opening, record.boot == boot {
                    record.crashes += 1
                    // Even one of the newer terminals may now be causing the crash.
                    record.kept = nil
                } else if record.boot != boot, record.crashes < 2 {
                    record.crashes = 0
                }
                record.boot = boot
                record.opening = false
                records[id] = record
            }
        }
    }

    func question(_ id: UUID) -> Int? {
        guard retrying != id, let record = records[id], record.crashes >= 2, record.kept == nil else { return nil }
        return record.crashes
    }

    func kept(_ id: UUID) -> Set<TerminalID>? { retrying == id ? nil : records[id]?.kept }

    var restoring: Set<TerminalID> {
        guard let retrying else { return [] }
        return records[retrying]?.kept ?? []
    }

    var list: Request {
        var projects: Set<UUID> = [], terminals: [UUID: Set<TerminalID>] = [:]
        for id in records.keys {
            if question(id) != nil { projects.insert(id) }
            if let hidden = kept(id) { terminals[id] = hidden }
        }
        return projects.isEmpty && terminals.isEmpty ? .list : .listKeeping(projects: projects, terminals: terminals)
    }

    /// Before attaching a single terminal or constructing a saved view.
    func begin(_ id: UUID) {
        guard visit != id else { return }
        leave()
        visit = id
        records[id, default: Record(boot: boot)].opening = question(id) == nil
        save(id)
    }

    func keep(_ ids: Set<TerminalID>, in id: UUID) {
        guard visit == id else { return }
        records[id]?.kept = ids
        records[id]?.opening = true
        save(id)
    }

    func retry(_ id: UUID, including ids: Set<TerminalID>) {
        timer?.cancel()
        timer = nil
        appeared = false
        retrying = id
        keep(ids, in: id)
    }

    /// An interrupted restore must leave the same choice available when the service comes back.
    func interrupted() {
        guard let id = visit else { return }
        timer?.cancel()
        timer = nil
        retrying = nil
        appeared = false
        records[id]?.opening = false
        save(id)
        visit = nil
    }

    func shown(_ id: UUID) {
        guard visit == id, !appeared, question(id) == nil else { return }
        appeared = true
        timer = Task.immediate { [weak self, clock] in
            do { try await clock.sleep(for: .seconds(10)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.stable()
        }
    }

    /// Called on an orderly departure too. A visit without the old terminals never resets the count.
    @discardableResult
    func stable() -> Bool {
        guard let id = visit else { return true }
        timer?.cancel()
        timer = nil
        if appeared, kept(id) == nil {
            records[id]?.crashes = 0
            records[id]?.kept = nil
        }
        retrying = nil
        records[id]?.opening = false
        return save(id)
    }

    @discardableResult
    func leave() -> Bool {
        let saved = stable()
        visit = nil
        appeared = false
        return saved
    }

    private func file(_ id: UUID) -> String { id.uuidString.lowercased() + ".json" }

    /// Failure here cannot prevent the project from opening or change the actual session.
    @discardableResult
    private func save(_ id: UUID) -> Bool {
        guard let record = records[id], !unreadable.contains(id) else { return false }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(record)
            guard data.count <= 64 << 10 else { return false }
            if let old = previous[id] {
                if old == data { return true }
                try write(folder, file(id) + ".previous", old)
            }
            try write(folder, file(id), data)
            previous[id] = data
            return true
        } catch { return false }
    }
}
