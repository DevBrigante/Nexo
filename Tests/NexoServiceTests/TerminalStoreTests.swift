import Foundation
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
import Synchronization
import Testing

/// The `service` folder of a test, with no service.
struct StoreFolder {
    let url = TestFolder.new()
    var texts: URL { url.appending(path: "text", directoryHint: .isDirectory) }
    var list: URL { url.appending(path: "terminals.json") }
    var previous: URL { url.appending(path: "terminals.json.previous") }
    var corrupted: URL { url.appending(path: "terminals.json.corrupted") }

    func textFile(_ id: TerminalID) -> URL { texts.appending(path: "\(id.value.uuidString.lowercased()).txt") }
    func text(_ id: TerminalID) -> String? { (try? Data(contentsOf: textFile(id))).map { String(decoding: $0, as: UTF8.self) } }
    func exists(_ url: URL) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil }

    /// The ids in the list on the disk.
    var listed: [TerminalID] {
        struct Contents: Decodable { var terminals: [TerminalStore.Entry] }
        guard let data = try? Data(contentsOf: list) else { return [] }
        return (try? JSONDecoder().decode(Contents.self, from: data))?.terminals.map(\.id) ?? []
    }

    /// One more record in the list, that nobody can read. Returns what the file has now.
    func addDamagedRecord() throws -> Data {
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: list)) as? [String: Any])
        json["terminals"] = try #require(json["terminals"] as? [Any]) + [7]
        let damaged = try JSONSerialization.data(withJSONObject: json)
        try damaged.write(to: list)
        return damaged
    }

    /// The mark Time Machine looks for in the folder of the service, which takes everything inside along.
    var isOutOfBackup: Bool { getxattr(url.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0 }

    func setWritable(_ writable: Bool) {
        for folder in [url, texts] { chmod(folder.path, writable ? 0o700 : 0o500) }
    }

    func cleanUp() {
        setWritable(true)
        try? FileManager.default.removeItem(at: url)
    }
}

private func entry(
    _ folder: String = "/private/tmp", _ id: TerminalID = TerminalID(), project: UUID = UUID()
) -> TerminalStore.Entry {
    TerminalStore.Entry(id: id, project: project, folder: folder, grid: defaultGrid)
}

private func permissions(_ url: URL) throws -> Int {
    try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
}

@Suite struct TerminalStoreTests {
    /// A and B are open. F was closed, and is still in the previous copy.
    private func session(_ folder: StoreFolder) throws -> (a: TerminalStore.Entry, b: TerminalStore.Entry, f: TerminalStore.Entry) {
        let store = TerminalStore(folder: folder.url)
        let a = entry("/private/tmp/a"), b = entry("/private/tmp/b"), f = entry("/private/tmp/f")
        let texts = Dictionary(uniqueKeysWithValues: [a, b, f].map { ($0.id, Data("text".utf8)) })
        try store.saveAll([a, f, b], texts: texts)
        store.remove(f.id)
        try store.saveAll([a, b], texts: [:])
        try #require(String(contentsOf: folder.previous, encoding: .utf8).contains(f.id.value.uuidString))
        return (a, b, f)
    }

    @Test func `what is saved comes back, private and out of the backup`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let store = TerminalStore(folder: folder.url)
        #expect(store.load() == TerminalStore.Loaded(entries: [a, b]))
        #expect(store.text(a.id) == Data("text".utf8))

        #expect(try permissions(folder.url) == 0o700)
        #expect(try permissions(folder.texts) == 0o700)
        for file in [folder.list, folder.previous, folder.textFile(a.id)] { #expect(try permissions(file) == 0o600) }
        // The mark Time Machine looks for. A sandbox may refuse the question whether it is excluded, but not this.
        #expect(folder.isOutOfBackup)

        // Nothing that could run.
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.list)) as? [String: Any])
        #expect(Set(json.keys) == ["version", "terminals"])
        let terminals = try #require(json["terminals"] as? [[String: Any]])
        for terminal in terminals { #expect(Set(terminal.keys) == ["id", "project", "folder", "grid"]) }
    }

    /// Until the version 7 of the protocol the records did not have it. One that cannot be read is no reason to lose the
    /// terminal either.
    @Test(arguments: ["", #""project":"x","#, #""project":7,"#, #""project":null,"#])
    func `a record without a project belongs to the only one there was`(field: String) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let kept = entry("/private/tmp/a"), id = TerminalID()
        try TerminalStore(folder: folder.url).saveAll([kept], texts: [id: Data("text".utf8)])
        let json = try String(contentsOf: folder.list, encoding: .utf8)
        let old = #"{\#(field)"folder":"/private/tmp","grid":{"columns":62,"rows":13},"id":"\#(id.value)"},"#
        try json.replacing("[", with: "[" + old, maxReplacements: 1).write(to: folder.list, atomically: true, encoding: .utf8)

        let store = TerminalStore(folder: folder.url)
        #expect(store.load() == TerminalStore.Loaded(entries: [entry("/private/tmp", id, project: firstProject), kept]))
        #expect(store.text(id) == Data("text".utf8))
    }

    @Test(arguments: [
        // The good one.
        (#"{"claim":{"identity":"a@1.2","project":"/private/tmp"},"folder":"/private/tmp/a"}"#, true),
        (#"{"claim":{"identity":"a@1.2","project":"/private/tmp"},"folder":""}"#, false),
        (#"{"claim":{"identity":"a@1.2","project":"/private/tmp"},"folder":"private/tmp/a"}"#, false),
        (#"{"claim":{"identity":"a@1.2","project":"/private/tmp"},"folder":"/private/tmp/a/"}"#, false),
        (#"{"claim":{"identity":"a@1.2","project":""},"folder":"/private/tmp/a"}"#, false),
        (#"{"claim":{"identity":"","project":"/private/tmp"},"folder":"/private/tmp/a"}"#, false),
        (#"{"claim":{"project":"/private/tmp"},"folder":"/private/tmp/a"}"#, false),
        (#"{"folder":"/private/tmp/a"}"#, false), ("7", false), ("null", false),
    ])
    func `the worktree of a terminal comes back with it, and one that is not valid takes nothing else away`(
        origin: String, isValid: Bool
    ) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        var kept = entry("/private/tmp/a/api")
        kept.origin = TerminalStore.Origin(
            folder: "/private/tmp/a", claim: WorktreeClaim(project: "/private/tmp", identity: "a@1.2")
        )
        try TerminalStore(folder: folder.url).saveAll([kept], texts: [:])

        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.list)) as? [String: Any])
        var records = try #require(json["terminals"] as? [[String: Any]])
        let good = try #require(records[0]["origin"] as? NSDictionary)
        let saved = try JSONSerialization.jsonObject(with: Data(origin.utf8), options: .fragmentsAllowed)
        #expect(good.isEqual(saved) == isValid)
        records[0]["origin"] = saved
        json["terminals"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: folder.list)
        if !isValid { kept.origin = nil }
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded(entries: [kept]))
    }

    @Test func `the colors of a terminal come back with it, and ones that are not whole take nothing else away`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        var own = entry("/private/tmp/a"), other = own
        own.palette = light
        other.id = TerminalID()
        try TerminalStore(folder: folder.url).saveAll([own, other], texts: [:])
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded(entries: [own, other]))

        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.list)) as? [String: Any])
        var records = try #require(json["terminals"] as? [[String: Any]])
        #expect(records[1]["palette"] == nil)
        var palette = try #require(records[0]["palette"] as? [String: Any])
        palette["ansi"] = []
        records[0]["palette"] = palette
        records[1]["palette"] = "dark"
        json["terminals"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: folder.list)
        own.palette = nil
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded(entries: [own, other]))
    }

    @Test(arguments: [
        // The worktree itself, and a folder in it.
        ("", "/b/w", "/b/w"), ("/api", "/b/w/api", "/b/w"), ("/api", "/b/w/api/api", "/b/w/api"),
        // Not the same part of it, and then the folder is all there is.
        ("/api", "/b/w", "/b/w"), ("/api", "/b/minha-api", "/b/minha-api"),
        // Up to the root.
        ("", "/", "/"), ("/api", "/api", "/"), ("/api", "/", "/"),
    ])
    func `the worktree goes with the folder the person shows`(rest: String, new: String, expected: String) {
        let origin = TerminalStore.Origin(folder: "/a/w", claim: WorktreeClaim(project: "/a", identity: "w@1.2"))
        #expect(origin.moved(rest, to: new) == TerminalStore.Origin(folder: expected, claim: origin.claim))
    }

    @Test func `an empty folder is an empty session`() {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded())
    }

    @Test(arguments: ["cut", "tooLarge", "tooMany", "missing"])
    func `a list that cannot be read gives way to the copy, without a closed terminal`(damage: String) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        var data = try Data(contentsOf: folder.list)
        switch damage {
        case "cut": data = data.prefix(data.count / 2)
        case "tooLarge": data += Data(repeating: 0x20, count: 3 << 19)
        case "tooMany":
            let record = #"{"folder":"/","grid":{"columns":62,"rows":13},"id":"\#(UUID())"}"#
            data = Data(#"{"version":1,"terminals":[\#(Array(repeating: record, count: 257).joined(separator: ","))]}"#.utf8)
        default: break
        }
        if damage == "missing" {
            try FileManager.default.removeItem(at: folder.list)
        } else {
            try data.write(to: folder.list)
        }
        let store = TerminalStore(folder: folder.url)
        #expect(store.load() == TerminalStore.Loaded(entries: [a, b]))
        // It leaves only when there is another to take its place.
        if damage != "missing" { #expect(try Data(contentsOf: folder.list) == data) }
        #expect(!folder.exists(folder.corrupted))
        try store.saveAll([a, b], texts: [:])
        #expect(folder.listed == [a, b].map(\.id))
        if damage != "missing" { #expect(try Data(contentsOf: folder.corrupted) == data) }
    }

    /// Opened after the copy was made, so only its text is left on the disk.
    @Test func `a terminal the copy does not know yet is counted as lost`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let c = entry("/private/tmp/c")
        try TerminalStore(folder: folder.url).saveAll([a, b, c], texts: [c.id: Data("text".utf8)])
        try Data("{".utf8).write(to: folder.list)
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded(entries: [a, b], lost: 1))
        // Its text is not deleted in the same opening that lost it.
        #expect(folder.text(c.id) == "text")
    }

    @Test(arguments: ["repeated", "relative", "null", "grid", "notARecord"])
    func `a damaged record loses only itself, and the copy does not fill it in`(damage: String) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: folder.list)) as? [String: Any])
        var terminals = try #require(json["terminals"] as? [Any])
        var record = try #require(terminals[1] as? [String: Any])
        switch damage {
        case "repeated": record["id"] = a.id.value.uuidString
        case "relative": record["folder"] = "tmp/b"
        case "null": record["folder"] = "/private\0/b"
        default: record["grid"] = ["columns": 0, "rows": 0]
        }
        terminals[1] = damage == "notARecord" ? 7 : record
        json["terminals"] = terminals
        let damaged = try JSONSerialization.data(withJSONObject: json)
        try damaged.write(to: folder.list)
        // The copy has B, with its text still on the disk.
        try #require(String(contentsOf: folder.previous, encoding: .utf8).contains(b.id.value.uuidString))
        let store = TerminalStore(folder: folder.url)
        #expect(store.load() == TerminalStore.Loaded(entries: [a], lost: 1))
        try store.saveAll([a], texts: [:])
        #expect(folder.listed == [a.id])
        #expect(try Data(contentsOf: folder.corrupted) == damaged)
        // Its text is not deleted in the same opening that lost it.
        #expect(folder.exists(folder.textFile(b.id)))
    }

    /// B is good, and only this list has it. The service may stop before anything can be saved.
    @Test(arguments: [false, true])
    func `a list with a damaged record stays in its place until another is saved`(isLate: Bool) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let a = entry("/private/tmp/a"), b = entry("/private/tmp/b"), text = Data("text".utf8)
        let first = TerminalStore(folder: folder.url)
        try first.saveAll([a], texts: [a.id: text])
        try first.saveAll([a, b], texts: [b.id: text])
        let damaged = try folder.addDamagedRecord()
        try #require(!String(contentsOf: folder.previous, encoding: .utf8).contains(b.id.value.uuidString))

        if isLate { try #require(chmod(folder.list.path, 0) == 0) }
        let store = TerminalStore(folder: folder.url, pause: {})
        #expect(store.load().isUnread == isLate)
        chmod(folder.list.path, 0o600)
        let opened = isLate ? [entry("/private/tmp/new")] : [a, b]
        // More than what would be read back. With the folder writable, nothing but the store keeps the list in its place.
        let many = (0..<TerminalStore.maxTerminals).map { entry("/private/tmp/\($0)") }
        #expect(throws: NexoError.storageFailed) { try store.saveAll(opened + many, texts: [:]) }
        #expect(try Data(contentsOf: folder.list) == damaged)
        folder.setWritable(false)
        #expect(throws: NexoError.storageFailed) { try store.saveAll(opened, texts: [:]) }
        folder.setWritable(true)
        #expect(try Data(contentsOf: folder.list) == damaged)

        let next = TerminalStore(folder: folder.url)
        #expect(next.load() == TerminalStore.Loaded(entries: [a, b], lost: 1))
        try next.saveAll([a, b], texts: [:])
        #expect(try Data(contentsOf: folder.corrupted) == damaged)
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded(entries: [a, b]))
        #expect([a, b].map { folder.text($0.id) } == ["text", "text"])
    }

    @Test func `a link in place of the list is neither read nor changed`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, f) = try session(folder)
        let target = folder.url.appending(path: "target")
        try FileManager.default.copyItem(at: folder.previous, to: target)
        try FileManager.default.removeItem(at: folder.list)
        try FileManager.default.createSymbolicLink(at: folder.list, withDestinationURL: target)
        let before = try Data(contentsOf: target)
        let store = TerminalStore(folder: folder.url)
        #expect(store.load() == TerminalStore.Loaded(entries: [a, b]))
        try store.saveAll([a, b], texts: [:])
        #expect(try Data(contentsOf: target) == before)
        #expect(store.load().entries.contains(f) == false)
    }

    @Test func `with both copies damaged the texts stay until the next opening`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, _, _) = try session(folder)
        for file in [folder.list, folder.previous] { try Data("{".utf8).write(to: file) }
        let store = TerminalStore(folder: folder.url)
        #expect(store.load() == TerminalStore.Loaded(previous: .unreadable))
        #expect(folder.text(a.id) == "text")
        try store.saveAll([], texts: [:])
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded())
        #expect(!folder.exists(folder.textFile(a.id)))
    }

    @Test(arguments: [false, true])
    func `a newer version is not touched`(inTheCopy: Bool) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, _, _) = try session(folder)
        if inTheCopy { try Data("{".utf8).write(to: folder.list) }
        let newer = Data(#"{"version":99,"format":"other"}"#.utf8)
        try newer.write(to: inTheCopy ? folder.previous : folder.list)
        let before = try Data(contentsOf: folder.list)
        let store = TerminalStore(folder: folder.url)
        #expect(store.load() == TerminalStore.Loaded(previous: .newerVersion))
        #expect(throws: NexoError.storageFailed) { try store.saveAll([], texts: [a.id: Data()]) }
        #expect(throws: NexoError.storageFailed) { try store.saveAll([], texts: [:]) }
        #expect(try Data(contentsOf: inTheCopy ? folder.previous : folder.list) == newer)
        #expect(try Data(contentsOf: folder.list) == before)
        #expect(folder.text(a.id) == "text")
        #expect(!folder.exists(folder.corrupted))
    }

    @Test func `leftovers and texts without a record are removed when opening`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        for place in [folder.url, folder.texts] { try Data("fake".utf8).write(to: place.appending(path: ".\(UUID()).tmp")) }
        try Data("fake".utf8).write(to: folder.textFile(TerminalID()))
        _ = TerminalStore(folder: folder.url).load()
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.url.path)) == ["terminals.json", "terminals.json.previous", "text"])
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.texts.path))
            == Set([a, b].map { folder.textFile($0.id).lastPathComponent }))
    }

    @Test func `removing wins over a text on its way to the disk`() async throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let store = TerminalStore(folder: folder.url)
        let id = TerminalID()
        for i in 0..<20 { store.save(text: Data("text-\(i)".utf8), of: id) { _ in } }
        store.remove(id)
        #expect(store.text(id) == nil)
        #expect(folder.exists(folder.texts) && !folder.exists(folder.textFile(id)))
    }

    /// A folder from before the mark, both when the session is read and when only the list is saved.
    @Test(arguments: [true, false])
    func `a folder that was in the backup leaves it`(bySaving: Bool) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try #require(!folder.isOutOfBackup)
        let store = TerminalStore(folder: folder.url)
        if bySaving { try store.saveAll([entry()], texts: [:]) } else { _ = store.load() }
        #expect(folder.isOutOfBackup)
    }

    @Test func `a text that cannot be deleted is tried twice at once, and again when asked`() async throws {
        let folder = StoreFolder(), attempts = Mutex<[String]>([]), id = TerminalID()
        defer { folder.cleanUp() }
        let store = TerminalStore(folder: folder.url) { place, name in
            attempts.withLock { $0.append(name) }
            return place.remove(name)
        }
        func remove() async -> Bool { await withCheckedContinuation { c in store.remove(id) { c.resume(returning: $0) } } }
        func retry() async -> Bool { await withCheckedContinuation { c in store.retryRemovals { c.resume(returning: $0) } } }
        let file = folder.textFile(id).lastPathComponent

        // Missing is as good as deleted.
        #expect(await remove())
        #expect(attempts.withLock { $0 } == [file])

        try store.saveAll([], texts: [id: Data("text".utf8)])
        folder.setWritable(false)
        attempts.withLock { $0 = [] }
        #expect(await !remove())
        #expect(attempts.withLock { $0 } == [file, file])
        #expect(await !retry())
        #expect(folder.text(id) == "text")

        folder.setWritable(true)
        #expect(await retry())
        #expect(!folder.exists(folder.textFile(id)))
        attempts.withLock { $0 = [] }
        #expect(await retry())
        #expect(attempts.withLock { $0 }.isEmpty)
    }

    @Test func `a terminal opened again with the same id keeps its new text`() async throws {
        let folder = StoreFolder(), id = TerminalID()
        defer { folder.cleanUp() }
        let store = TerminalStore(folder: folder.url)
        try store.saveAll([], texts: [id: Data("old".utf8)])
        folder.setWritable(false)
        #expect(await !withCheckedContinuation { c in store.remove(id) { c.resume(returning: $0) } })
        folder.setWritable(true)
        try store.saveAll([], texts: [id: Data("new".utf8)])
        #expect(await withCheckedContinuation { c in store.retryRemovals { c.resume(returning: $0) } })
        #expect(folder.text(id) == "new")
    }

    @Test func `a link in the place of the folder of texts is not followed to delete`() async throws {
        let folder = StoreFolder(), id = TerminalID()
        defer { folder.cleanUp() }
        let bait = folder.url.appending(path: "bait", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bait, withIntermediateDirectories: true)
        let file = bait.appending(path: folder.textFile(id).lastPathComponent)
        try Data("untouched".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(atPath: folder.url.path + "/text", withDestinationPath: bait.path)
        let store = TerminalStore(folder: folder.url)
        #expect(await !withCheckedContinuation { c in store.remove(id) { c.resume(returning: $0) } })
        #expect(try String(contentsOf: file, encoding: .utf8) == "untouched")
    }

    @Test func `the same text is not written again, and a link or a large file is not text`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let store = TerminalStore(folder: folder.url)
        func fileNumber() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: folder.textFile(a.id).path)[.systemFileNumber] as? Int
        }
        let before = try fileNumber()
        try store.saveAll([a, b], texts: [a.id: Data("text".utf8)])
        #expect(try fileNumber() == before)
        try store.saveAll([a, b], texts: [a.id: Data("more".utf8)])
        #expect(try fileNumber() != before)

        try Data(count: TerminalStore.textLimit + 1).write(to: folder.textFile(a.id))
        #expect(store.text(a.id) == nil)
        try FileManager.default.removeItem(at: folder.textFile(a.id))
        try FileManager.default.createSymbolicLink(at: folder.textFile(a.id), withDestinationURL: folder.textFile(b.id))
        #expect(store.text(a.id) == nil)
    }

    @Test func `without permission to write it fails and what was there stays`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let store = TerminalStore(folder: folder.url)
        folder.setWritable(false)
        #expect(throws: NexoError.storageFailed) { try store.saveAll([a], texts: [:]) }
        #expect(throws: NexoError.storageFailed) { try store.saveAll([a, b], texts: [a.id: Data("new".utf8)]) }
        folder.setWritable(true)
        #expect(store.load() == TerminalStore.Loaded(entries: [a, b]))
        #expect(folder.text(a.id) == "text")
    }

    // MARK: What the system refuses to read for a while

    enum Refused: CaseIterable {
        case list
        /// The list is gone or damaged, and the copy may be the only good one left.
        case copyOfMissing, copyOfDamaged
        /// Only the texts tell which terminals of the copy were still open.
        case texts
    }

    /// Leaves the session with one part that cannot be read, and tells which.
    private func refuse(_ part: Refused, in folder: StoreFolder) throws -> URL {
        switch part {
        case .list: break
        case .copyOfMissing: try FileManager.default.removeItem(at: folder.list)
        case .copyOfDamaged, .texts: try Data("{".utf8).write(to: folder.list)
        }
        let place = switch part {
        case .list: folder.list
        case .copyOfMissing, .copyOfDamaged: folder.previous
        case .texts: folder.texts
        }
        try #require(chmod(place.path, 0) == 0)
        return place
    }

    private func readAgain(_ place: URL, in folder: StoreFolder) {
        chmod(place.path, place == folder.texts ? 0o700 : 0o600)
    }

    @Test(arguments: Refused.allCases)
    func `a session that cannot be read now changes nothing on the disk, in any opening`(part: Refused) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let place = try refuse(part, in: folder)
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: folder.url.path))
        for _ in 0..<3 {
            let store = TerminalStore(folder: folder.url, pause: {})
            #expect(store.load() == TerminalStore.Loaded(previous: .unreadable, isUnread: true))
            // What a service with nothing open saves on its way out.
            try store.saveAll([], texts: [:])
            #expect(throws: NexoError.storageFailed) { try store.saveAll([entry("/private/tmp/new")], texts: [:]) }
            #expect(try Set(FileManager.default.contentsOfDirectory(atPath: folder.url.path)) == names)
        }
        readAgain(place, in: folder)
        #expect(folder.text(a.id) == "text" && folder.text(b.id) == "text")
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded(entries: [a, b]))
    }

    @Test(arguments: Refused.allCases)
    func `a failure that passes while it tries again is not even noticed`(part: Refused) throws {
        let folder = StoreFolder(), pauses = Mutex(0)
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let place = try refuse(part, in: folder)
        let store = TerminalStore(folder: folder.url, pause: {
            let count = pauses.withLock { count in
                count += 1
                return count
            }
            if count == 2 { chmod(place.path, part == .texts ? 0o700 : 0o600) }
        })
        #expect(store.load() == TerminalStore.Loaded(entries: [a, b]))
        #expect(pauses.withLock { $0 } == 2)
        #expect(store.text(a.id) == Data("text".utf8))
    }

    @Test func `it tries again only a few times, for the whole session`() throws {
        let folder = StoreFolder(), pauses = Mutex(0)
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        for text in [a, b].map({ folder.textFile($0.id) }) { try #require(chmod(text.path, 0) == 0) }
        let store = TerminalStore(folder: folder.url, pause: { pauses.withLock { $0 += 1 } })
        #expect(store.load().entries == [a, b])
        for id in [a.id, b.id, a.id] { #expect(store.text(id) == nil) }
        #expect(pauses.withLock { $0 } == TerminalStore.maxRetries)
    }

    /// The terminals opened meanwhile go to the list with the ones that were there, and no text goes away.
    @Test(arguments: Refused.allCases)
    func `once it can be read, saving keeps the last session next to what is open now`(part: Refused) throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let place = try refuse(part, in: folder)
        let store = TerminalStore(folder: folder.url, pause: {}), new = entry("/private/tmp/new")
        _ = store.load()
        #expect(throws: NexoError.storageFailed) { try store.saveAll([new], texts: [:]) }
        readAgain(place, in: folder)
        try store.saveAll([new], texts: [new.id: Data("new".utf8)])
        #expect(folder.listed == [a, b, new].map(\.id))
        try store.saveAll([], texts: [:])
        #expect(folder.listed == [a, b].map(\.id))
        try store.saveAll([new], texts: [:])
        #expect(TerminalStore(folder: folder.url).load() == TerminalStore.Loaded(entries: [a, b, new]))
        #expect([a, b, new].map { folder.text($0.id) } == ["text", "text", "new"])
    }

    /// Nexo would not read a longer list.
    @Test func `the last session is not pushed out by the terminals opened meanwhile`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        try #require(chmod(folder.list.path, 0) == 0)
        let store = TerminalStore(folder: folder.url, pause: {})
        _ = store.load()
        chmod(folder.list.path, 0o600)
        let many = (1..<TerminalStore.maxTerminals).map { entry("/private/tmp/\($0)") }
        #expect(throws: NexoError.storageFailed) { try store.saveAll(many, texts: [:]) }
        #expect(folder.listed == [a, b].map(\.id))
        try store.saveAll(Array(many.dropLast()), texts: [:])
        #expect(TerminalStore(folder: folder.url).load().entries == [a, b] + Array(many.dropLast()))
    }

    @Test func `a list that stops being readable later is not replaced`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        let store = TerminalStore(folder: folder.url, pause: {})
        _ = store.load()
        let before = try Data(contentsOf: folder.list)
        try #require(chmod(folder.list.path, 0) == 0)
        #expect(throws: NexoError.storageFailed) { try store.saveAll([a], texts: [:]) }
        chmod(folder.list.path, 0o600)
        #expect(try Data(contentsOf: folder.list) == before)
        try store.saveAll([a], texts: [:])
        #expect(folder.listed == [a.id] && folder.text(b.id) == "text")
    }

    @Test func `a text that cannot be read now goes above the one that comes after it`() throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        try #require(chmod(folder.textFile(a.id).path, 0) == 0)
        let store = TerminalStore(folder: folder.url, pause: {})
        #expect(store.load() == TerminalStore.Loaded(entries: [a, b]))
        #expect(store.text(a.id) == nil && store.text(b.id) == Data("text".utf8))
        #expect(throws: NexoError.storageFailed) { try store.saveAll([a, b], texts: [a.id: Data("mark".utf8)]) }

        chmod(folder.textFile(a.id).path, 0o600)
        #expect(folder.text(a.id) == "text")
        for text in ["mark", "mark\nmore"] {
            try store.saveAll([a, b], texts: [a.id: Data(text.utf8)])
            #expect(folder.text(a.id) == "text\n" + text)
        }
        // Together they never take more than what is read back.
        let long = Data(repeating: 0x61, count: TerminalStore.textLimit - 2)
        try store.saveAll([a, b], texts: [a.id: long])
        #expect(try Data(contentsOf: folder.textFile(a.id)).count <= TerminalStore.textLimit)
        #expect(TerminalStore(folder: folder.url).text(a.id)?.suffix(long.count) == long)
    }

    @Test func `closing a terminal whose text could not be read deletes it for good`() async throws {
        let folder = StoreFolder()
        defer { folder.cleanUp() }
        let (a, b, _) = try session(folder)
        try #require(chmod(folder.textFile(a.id).path, 0) == 0)
        let store = TerminalStore(folder: folder.url, pause: {})
        _ = store.load()
        #expect(store.text(a.id) == nil)
        #expect(await withCheckedContinuation { c in store.remove(a.id) { c.resume(returning: $0) } })
        try store.saveAll([a, b], texts: [a.id: Data("new".utf8)])
        #expect(folder.text(a.id) == "new")
    }
}
