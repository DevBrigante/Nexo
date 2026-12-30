import Foundation
import NexoTestSupport
import Synchronization
import Testing
@testable import NexoCanvas

private struct Fixture {
    let base = TestFolder.new()
    let id = UUID()
    var layoutFile: LayoutFile { LayoutFile(base: base, id: id) }
    var folder: URL { base.appendingPathComponent("projects") }
    var current: URL { folder.appendingPathComponent("\(id.uuidString.lowercased()).json") }
    var previous: URL { URL(fileURLWithPath: current.path + ".previous") }
    var corrupted: URL { URL(fileURLWithPath: current.path + ".corrupted") }

    func document(_ count: Int = 1) -> CanvasDocument {
        CanvasDocument(id: id, nodes: (0..<count).map {
            CanvasNode(terminal: UUID(), frame: CGRect(x: $0 * 20, y: 62, width: 540, height: 342))
        })
    }

    func write(_ text: String, to url: URL? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url ?? current)
    }

    func json(version: Int = 1, id other: UUID? = nil, nodes: [String] = []) -> String {
        "{\"version\":\(version),\"id\":\"\((other ?? id).uuidString)\",\"nodes\":[\(nodes.joined(separator: ","))]}"
    }

    func cleanUp() {
        chmod(base.path, 0o700)
        chmod(folder.path, 0o700)
        try? FileManager.default.removeItem(at: base)
    }
}

/// `last` is the last digit of the terminal id.
private func node(
    _ last: Int = 1, x: String = "0", y: String = "62", width: String = "540", height: String = "342"
) -> String {
    let terminal = "00000000-0000-0000-0000-00000000000\(last)"
    return "{\"terminal\":\"\(terminal)\",\"x\":\(x),\"y\":\(y),\"width\":\(width),\"height\":\(height)}"
}

private func mode(_ url: URL) -> mode_t {
    var info = stat()
    return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

@Suite struct LayoutFileTests {
    @Test func writesAndReadsInOrderWithClosedPermissions() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        #expect(c.layoutFile.read() == .missing)
        let d = c.document(3)
        try c.layoutFile.write(d)
        #expect(c.layoutFile.read() == .current(d))
        #expect(mode(c.base) == 0o700)
        #expect(mode(c.folder) == 0o700)
        #expect(mode(c.current) == 0o600)
    }

    @Test func nodeUsesFlatSortedKeys() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        try c.layoutFile.write(c.document())
        let text = try String(contentsOf: c.current, encoding: .utf8)
        let positions = try ["\"height\"", "\"terminal\"", "\"width\"", "\"x\"", "\"y\""].map {
            try #require(text.range(of: $0)).lowerBound
        }
        #expect(positions == positions.sorted())
    }

    @Test func secondWriteKeepsThePreviousOne() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let first = c.document(1)
        let second = c.document(2)
        try c.layoutFile.write(first)
        #expect(!exists(c.previous))
        try c.layoutFile.write(second)
        #expect(mode(c.previous) == 0o600)
        let copy = try JSONDecoder().decode(CanvasDocument.self, from: Data(contentsOf: c.previous))
        #expect(copy == first)
        #expect(c.layoutFile.read() == .current(second))
        #expect(try FileManager.default.contentsOfDirectory(atPath: c.folder.path).count == 2)

        try FileManager.default.removeItem(at: c.current)
        #expect(c.layoutFile.read() == .damaged(previous: first))
        try c.write("garbage")
        #expect(c.layoutFile.read() == .damaged(previous: first))
        // Reading changes nothing.
        #expect(try String(contentsOf: c.current, encoding: .utf8) == "garbage")
        #expect(!exists(c.corrupted))

        // What replaces the damaged file keeps it, and the copy stays the good one.
        try c.layoutFile.write(second)
        #expect(c.layoutFile.read() == .current(second))
        #expect(try String(contentsOf: c.corrupted, encoding: .utf8) == "garbage")
        #expect(mode(c.corrupted) == 0o600)
        #expect(try JSONDecoder().decode(CanvasDocument.self, from: Data(contentsOf: c.previous)) == first)
    }

    @Test func onlyRemovesGroupAndOtherBits() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        try c.write("x", to: c.folder.appendingPathComponent("other"))
        chmod(c.base.path, 0o755)
        chmod(c.folder.path, 0o777)
        try c.layoutFile.write(c.document())
        #expect(mode(c.base) == 0o700)
        #expect(mode(c.folder) == 0o700)
    }

    @Test func unwritableFolderFailsAndWritesAgainOnceRestored() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let d = c.document()
        try c.layoutFile.write(d)
        chmod(c.folder.path, 0o500)
        #expect(throws: LayoutError.noPermissionOrSpace) { try c.layoutFile.write(c.document(2)) }
        #expect(mode(c.folder) == 0o500)
        #expect(c.layoutFile.read() == .current(d))
        chmod(c.folder.path, 0o700)
        let updated = c.document(2)
        try c.layoutFile.write(updated)
        #expect(c.layoutFile.read() == .current(updated))
    }

    @Test func newerVersionIsNotTouched() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        try c.write("{\"version\":99,\"format\":\"other\"}")
        let before = try Data(contentsOf: c.current)
        #expect(c.layoutFile.read() == .newerVersion)
        #expect(throws: LayoutError.newerVersion) { try c.layoutFile.write(c.document()) }
        #expect(try Data(contentsOf: c.current) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: c.folder.path).count == 1)
    }

    /// So that a Nexo from before the areas, which reads up to version 1, leaves the file as it is.
    @Test func whatWasOfTheFirstVersionBecomesOfTheCurrentOneOnlyWhenWritten() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let text = c.json(version: 1, nodes: [node(1), node(2, x: "600")])
        try c.write(text)
        guard case .current(let read) = c.layoutFile.read() else {
            Issue.record("the layout was lost")
            return
        }
        #expect(read.nodes.map(\.frame.minX) == [0, 600] && read.nodes.allSatisfy(\.isTerminal))
        #expect(read.areas.isEmpty && read.activeArea == nil && read.groups.isEmpty)
        #expect(try String(contentsOf: c.current, encoding: .utf8) == text)
        try c.layoutFile.write(read)
        #expect(c.layoutFile.read() == .current(read))
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: c.current)) as? [String: Any])
        #expect(json["version"] as? Int == 5)
        // The one of before is still next to it.
        #expect(try String(contentsOf: c.previous, encoding: .utf8) == text)
    }

    @Test func whatIsNotATerminalKeepsItsPlace() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        var d = c.document()
        d.nodes.append(CanvasNode(id: UUID(), kind: .other("note"), frame: CGRect(x: 40, y: 90, width: 200, height: 120)))
        try c.layoutFile.write(d)
        #expect(c.layoutFile.read() == .current(d))
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: c.current)) as? [String: Any])
        let nodes = try #require(json["nodes"] as? [[String: Any]])
        #expect(nodes.map { Set($0.keys) } == [
            ["terminal", "x", "y", "width", "height"], ["id", "kind", "x", "y", "width", "height"],
        ])
    }

    @Test func aFileOfThePersonComesBackAsAPathAndNothingElse() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        var d = c.document()
        let places = ["docs/filters.md", "/Volumes/Notes/a \"b\";'c\nd.md"].map { FileReference($0) }
        for file in places {
            let frame = CGRect(x: 40, y: 90, width: 200, height: 120)
            d.nodes.append(CanvasNode(id: UUID(), kind: .other("markdown"), frame: frame, file: try #require(file)))
        }
        try c.layoutFile.write(d)
        #expect(c.layoutFile.read() == .current(d))
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: c.current)) as? [String: Any])
        let nodes = try #require(json["nodes"] as? [[String: Any]])
        #expect(nodes.map { $0["file"] as? String } == [nil] + places.map { $0?.path })
        #expect(Set(try #require(nodes.last).keys) == ["id", "kind", "file", "x", "y", "width", "height"])
        // One that would lead out of the project takes only its own place away.
        let text = try String(contentsOf: c.current, encoding: .utf8).replacingOccurrences(of: "docs", with: "..")
        try c.write(text)
        guard case .partial(let read, lost: 1) = c.layoutFile.read() else {
            Issue.record("only that one is lost")
            return
        }
        #expect(read.nodes.map(\.file) == [nil, places[1]])
    }

    @Test func aTerminalStaysWhateverHasItsId() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let terminal = node(2), note = terminal.replacingOccurrences(of: "\"terminal\"", with: "\"kind\":\"note\",\"id\"")
        try #require(note != terminal)
        for nodes in [[note, terminal], [terminal, note]] {
            try c.write(c.json(nodes: nodes))
            guard case .partial(let read, lost: 1) = c.layoutFile.read() else {
                Issue.record("only the other one is lost")
                return
            }
            #expect(read.nodes.map(\.isTerminal) == [true])
        }
    }

    @Test func aNewerPreviousCopyCountsAsNewer() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        try c.write("{\"version\":99}", to: c.previous)
        #expect(c.layoutFile.read() == .newerVersion)
        try c.write("garbage")
        #expect(c.layoutFile.read() == .newerVersion)
        #expect(throws: LayoutError.newerVersion) { try c.layoutFile.write(c.document()) }
    }

    @Test(arguments: ["json", "id", "version", "noNodes", "tooLarge"])
    func aDamagedFileStaysUntilAnotherReplacesIt(scenario: String) throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let text: String
        switch scenario {
        case "json": text = "{"
        case "id": text = c.json(id: UUID())
        case "version": text = c.json(version: 0)
        case "noNodes": text = "{\"version\":1,\"id\":\"\(c.id.uuidString)\"}"
        default: text = c.json() + String(repeating: " ", count: 8 * 1024 * 1024)
        }
        try c.write("old", to: c.corrupted)
        try c.write(text)
        #expect(c.layoutFile.read() == .damaged(previous: nil))
        #expect(try Data(contentsOf: c.current) == Data(text.utf8))
        #expect(try String(contentsOf: c.corrupted, encoding: .utf8) == "old")

        let d = c.document()
        try c.layoutFile.write(d)
        #expect(c.layoutFile.read() == .current(d))
        #expect(try Data(contentsOf: c.corrupted) == Data(text.utf8))
        #expect(!exists(c.previous))
    }

    /// Foundation's JSON5 reader ends the process on these bytes, instead of throwing.
    @Test(arguments: [0xF8, 0xFF] as [UInt8])
    func aByteThatIsNotTextIsOnlyDamage(bad: UInt8) throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let good = c.document()
        try c.layoutFile.write(good)
        let bytes = try Data(contentsOf: c.current)

        var damaged: [Data] = []
        for position in bytes.indices {
            var changed = bytes
            changed[position] = bad
            damaged.append(changed)
            damaged.append(bytes[..<position] + Data(repeating: bad, count: bytes.count - position))
        }
        for data in damaged {
            try data.write(to: c.current)
            try? FileManager.default.removeItem(at: c.previous)
            #expect(c.layoutFile.read() == .damaged(previous: nil))
            try bytes.write(to: c.previous)
            #expect(c.layoutFile.read() == .damaged(previous: good))
            try data.write(to: c.previous)
            #expect(c.layoutFile.read() == .damaged(previous: nil))
        }

        let last = try #require(damaged.last)
        try c.layoutFile.write(good)
        #expect(c.layoutFile.read() == .current(good))
        #expect(try Data(contentsOf: c.corrupted) == last)
    }

    @Test(arguments: [
        node(x: "1e999"), node(x: "-1000001"), node(y: "1000001"), node(width: "-5"), node(height: "0"), node(height: "-1"),
        node(width: "100001"), node(x: "NaN"), "{}", "7",
        // Repeated: the first one stays.
        node(2, x: "9"),
    ])
    func aDamagedPlaceTakesOnlyItselfAway(damaged: String) throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let text = c.json(nodes: [node(2), damaged, node(3, x: "40")])
        try c.write(text)
        let expected = try CanvasDocument(id: c.id, nodes: [(2, 0), (3, 40)].map { last, x in
            CanvasNode(
                terminal: try #require(UUID(uuidString: "00000000-0000-0000-0000-00000000000\(last)")),
                frame: CGRect(x: x, y: 62, width: 540, height: 342)
            )
        })
        #expect(c.layoutFile.read() == .partial(expected, lost: 1))
        #expect(try String(contentsOf: c.current, encoding: .utf8) == text)

        try c.layoutFile.write(expected)
        #expect(c.layoutFile.read() == .current(expected))
        #expect(try String(contentsOf: c.corrupted, encoding: .utf8) == text)
        #expect(!exists(c.previous))
    }

    @Test func theCameraComesBackWithFlatKeys() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        var d = c.document()
        d.camera = SavedCamera(
            camera: Camera(origin: CGPoint(x: -50.5, y: 30), scale: 0.42), viewport: CGSize(width: 1120, height: 780)
        )
        try c.layoutFile.write(d)
        #expect(c.layoutFile.read() == .current(d))
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: c.current)) as? [String: Any])
        #expect(json["version"] as? Int == 5)
        #expect(json["camera"] as? [String: Double] == ["x": -50.5, "y": 30, "scale": 0.42, "width": 1120, "height": 780])
    }

    @Test(arguments: [
        "\"scale\":0", "\"scale\":5", "\"scale\":0.09", "\"scale\":\"abc\"", "\"scale\":NaN", "\"scale\":null", "\"scale\":1e999",
        "\"x\":2000000", "\"y\":-1000001", "\"width\":0", "\"height\":-1", "\"width\":Infinity",
    ])
    func aBadCameraLeavesTheTerminals(bad: String) throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let key = try #require(bad.split(separator: ":").first)
        let good = ["\"x\":0", "\"y\":0", "\"scale\":1", "\"width\":1120", "\"height\":780"].filter { !$0.hasPrefix(key + ":") }
        let camera = "{" + (good + [bad]).joined(separator: ",") + "}"
        for camera in [camera, "7", "{}"] {
            try c.write(String(c.json(nodes: [node()]).dropLast()) + ",\"camera\":" + camera + "}")
            guard case .current(let read) = c.layoutFile.read() else {
                Issue.record("the layout was lost")
                return
            }
            #expect(read.camera == nil)
            #expect(read.nodes.map(\.frame) == [CGRect(x: 0, y: 62, width: 540, height: 342)])
        }
    }

    /// Before, it passed for damage: with another layout in its place, the good one was gone after two more changes.
    @Test(arguments: [true, false])
    func aFileThatCannotBeReadNowIsNotADamagedOne(isCopy: Bool) throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let first = c.document(), second = c.document(2)
        try c.layoutFile.write(first)
        try c.layoutFile.write(second)
        if isCopy { try c.write("garbage") }
        let place = isCopy ? c.previous : c.current
        let names = try Set(FileManager.default.contentsOfDirectory(atPath: c.folder.path))
        try #require(chmod(place.path, 0) == 0)
        for _ in 0..<2 { #expect(LayoutFile(base: c.base, id: c.id, pause: {}).read() == .unreadable) }
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: c.folder.path)) == names)

        // It works again after the second try.
        let pauses = Mutex(0)
        let layoutFile = LayoutFile(base: c.base, id: c.id, pause: {
            let count = pauses.withLock { count in
                count += 1
                return count
            }
            if count == 2 { chmod(place.path, 0o600) }
        })
        #expect(layoutFile.read() == (isCopy ? .damaged(previous: first) : .current(second)))
        #expect(pauses.withLock { $0 } == 2)
    }

    @Test func symbolicLinkIsNotFollowed() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let target = c.base.appendingPathComponent("target.json")
        try c.write(c.json(), to: c.folder.appendingPathComponent("other"))
        try c.write(c.json(), to: target)
        try FileManager.default.createSymbolicLink(at: c.current, withDestinationURL: target)
        #expect(c.layoutFile.read() == .damaged(previous: nil))
        try c.layoutFile.write(c.document())
        #expect(try String(contentsOf: target, encoding: .utf8) == c.json())
        #expect(!exists(c.previous))
        #expect(mode(c.current) == 0o600)
    }

    @Test func invalidDocumentDoesNotReplaceTheGoodOne() throws {
        let c = Fixture()
        defer { c.cleanUp() }
        let d = c.document()
        try c.layoutFile.write(d)
        #expect(throws: LayoutError.noPermissionOrSpace) { try c.layoutFile.write(CanvasDocument(id: UUID())) }
        #expect(c.layoutFile.read() == .current(d))
    }
}
