import CoreGraphics
import Foundation
import NexoTestSupport
import Testing
@testable import NexoCanvas

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 400, _ height: CGFloat = 300) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

private let visible = CGRect(x: 0, y: 62, width: 1120, height: 718)

@Suite struct WireRuleTests {
    private let project = UUID(), a = UUID(), b = UUID()

    private func party(_ id: UUID, _ role: WireParty.Role = .asksAndAnswers, in other: UUID? = nil) -> WireParty {
        WireParty(terminal: id, project: other ?? project, role: role)
    }

    @Test func `two agents that ask and answer may be joined, and so may one that only asks`() {
        #expect(WireRefusal.of(party(a), to: party(b), among: []) == nil)
        #expect(WireRefusal.of(party(a, .onlyAsks), to: party(b), among: []) == nil)
        #expect([WireParty.Role.plainShell, .onlyAsks, .notLinked, .asksAndAnswers].map { party(a, $0).canAsk }
            == [false, true, false, true])
    }

    @Test func `each reason has its own answer`() {
        #expect(WireRefusal.of(party(a), to: party(a), among: []) == .sameTerminal)
        #expect(WireRefusal.of(party(a), to: party(b, in: UUID()), among: []) == .otherProject)
        #expect(WireRefusal.of(party(a), to: party(b, .plainShell), among: []) == .plainShell)
        #expect(WireRefusal.of(party(a), to: party(b, .onlyAsks), among: []) == .doesNotAnswer)
        #expect(WireRefusal.of(party(a), to: party(b, .notLinked), among: []) == .notLinked)
        #expect(WireRefusal.of(party(a, .plainShell), to: party(b), among: []) == .plainShell)
        #expect(WireRefusal.of(party(a, .notLinked), to: party(b), among: []) == .notLinked)
    }

    @Test func `there is one wire for the two, whoever asks and whatever is in them now`() {
        let wire = CanvasWire(source: a, target: b, curve: WireCurve(from: rect(0, 0), to: rect(600, 0)))
        #expect(WireRefusal.of(party(a), to: party(b), among: [wire]) == .alreadyConnected(wire.id))
        #expect(WireRefusal.of(party(b), to: party(a), among: [wire]) == .alreadyConnected(wire.id))
        #expect(WireRefusal.of(party(b), to: party(a, .plainShell), among: [wire]) == .alreadyConnected(wire.id))
        #expect(WireRefusal.of(party(b), to: party(UUID()), among: [wire]) == nil)
    }
}

@Suite struct WireShapeTests {
    /// The places of the two terminals in the design.
    @Test func `it hangs between the sides that face each other`() {
        let source = CGRect(x: 52, y: 102, width: 482, height: 405), target = CGRect(x: 637, y: 147, width: 428, height: 299)
        let path = WireCurve(from: source, to: target).path(from: source, to: target)
        #expect(path == WirePath(from: CGPoint(x: 534, y: 225), to: CGPoint(x: 637, y: 269), bendX: -6.5, bendY: 68))
        #expect(path.control == CGPoint(x: 579, y: 315) && path.middle == CGPoint(x: 582.25, y: 281))
        #expect(path.heading == .right)
    }

    @Test(arguments: [
        (rect(600, 0), WirePort.Side.right, WirePort.Side.left), (rect(-600, 0), .left, .right),
        (rect(100, 500), .bottom, .top), (rect(100, -500), .top, .bottom),
        // One over the other.
        (rect(50, 50), .right, .left), (rect(-50, 50), .left, .right),
    ])
    func `the sides are the nearest ones, and the sign points to the other terminal`(
        target: CGRect, start: WirePort.Side, end: WirePort.Side
    ) {
        let source = rect(0, 0), curve = WireCurve(from: source, to: target)
        #expect(curve.start.side == start && curve.end.side == end && curve.isValid)
        let path = curve.path(from: source, to: target)
        #expect(path.bounds.contains(path.middle))
        if !source.intersects(target) { #expect(path.heading == start) }
    }

    @Test func `on a short side it touches the middle`() {
        let port = WirePort(side: .right, offset: 123)
        #expect(port.point(on: rect(10, 20, 120, 110)) == CGPoint(x: 130, y: 75))
        #expect(WirePort(side: .top, offset: 123).point(on: rect(10, 20, 120, 110)) == CGPoint(x: 70, y: 20))
    }

    @Test func `a click near the curve is on it, and one near the straight line is not`() {
        let path = WirePath(from: .zero, to: CGPoint(x: 200, y: 0), bendX: 0, bendY: 120)
        #expect(path.isNear(CGPoint(x: 100, y: 60), within: 1) && path.isNear(CGPoint(x: 100, y: 67), within: 8))
        #expect(!path.isNear(CGPoint(x: 100, y: 0), within: 8) && !path.isNear(CGPoint(x: 100, y: 69), within: 8))
        #expect(path.isNear(.zero, within: 1) && path.isNear(CGPoint(x: 205, y: 0), within: 6))
        #expect(!path.isNear(CGPoint(x: 210, y: 0), within: 6))
    }

    /// Two frames that touch leave no room for it.
    @Test func `a wire without length is still a point`() {
        let path = WirePath(from: .zero, to: .zero, bendX: 0, bendY: 0)
        #expect(path.isNear(CGPoint(x: 2, y: 0), within: 3) && !path.isNear(CGPoint(x: 4, y: 0), within: 3))
    }
}

@MainActor
@Suite struct WireModelTests {
    private let a = UUID(), b = UUID(), c = UUID(), card = UUID()

    private func model() -> CanvasModel {
        CanvasModel(document: CanvasDocument(id: UUID(), nodes: [
            CanvasNode(terminal: a, frame: rect(0, 100)), CanvasNode(terminal: b, frame: rect(600, 100)),
            CanvasNode(terminal: c, frame: rect(1200, 100)), CanvasNode(id: card, kind: .other("card"), frame: rect(0, 600)),
        ]))
    }

    @Test func `it joins two terminals, once`() throws {
        let m = model(), wire = try #require(m.connect(a, to: b))
        #expect(m.document.wires == [wire] && wire.source == a && wire.target == b && !wire.goesBothWays)
        #expect(m.connect(a, to: b) == nil && m.connect(b, to: a) == nil && m.connect(a, to: a) == nil)
        #expect(m.connect(a, to: card) == nil && m.connect(a, to: UUID()) == nil)
        #expect(m.wire(between: b, and: a) == wire && m.wire(between: b, and: c) == nil)
        #expect(m.setGoesBothWays(true, on: wire.id) && !m.setGoesBothWays(true, on: wire.id))
        #expect(m.document.wires.map(\.goesBothWays) == [true])
        // Two with the same id could not be told apart, nor saved.
        #expect(m.connect(b, to: c, id: wire.id) == nil)
        #expect(m.disconnect(wire.id) && !m.disconnect(wire.id) && m.document.wires.isEmpty)
        #expect(m.connect(a, to: b, id: wire.id)?.id == wire.id)
    }

    @Test func `a terminal that closes takes its wires along, and no other`() throws {
        let m = model()
        _ = m.connect(a, to: b)
        let other = try #require(m.connect(b, to: c))
        m.remove(a)
        #expect(m.document.wires == [other])
        m.reconcile(alive: [(b, CGSize(width: 400, height: 300))], visibleArea: visible)
        #expect(m.document.wires.isEmpty)
    }

    /// The service could not bring it back for now.
    @Test func `while a terminal waits, its wire is only in the file`() throws {
        let m = model(), wire = try #require(m.connect(a, to: b)), size = CGSize(width: 400, height: 300)
        m.reconcile(alive: [(a, size)], visibleArea: visible, keepingPlaces: true)
        #expect(m.savedDocument.wires == [wire] && m.path(of: wire) == nil)
        m.reconcile(alive: [(a, size), (b, size)], visibleArea: visible)
        #expect(m.document.wires == [wire] && m.path(of: wire) != nil)
        m.reconcile(alive: [(a, size)], visibleArea: visible, settingAside: [b])
        #expect(m.savedDocument.wires == [wire])
    }

    @Test func `it follows the frames, also while they move`() throws {
        let m = model(), wire = try #require(m.connect(a, to: b)), before = try #require(m.path(of: wire))
        let moving = try #require(m.path(of: wire, moving: [a: rect(0, 160), b: rect(640, 100)]))
        #expect(moving.start == CGPoint(x: before.start.x, y: before.start.y + 60))
        #expect(moving.end == CGPoint(x: before.end.x + 40, y: before.end.y) && m.path(of: wire) == before)
        // To the other side of it.
        let crossed = try #require(m.path(of: wire, moving: [a: rect(1100, 100)]))
        #expect(crossed.start.x == 1100 && crossed.end.x == 1000)
    }

    /// No step makes or ends a wire: that is for the person to decide again.
    @Test func `undoing puts it back where it was, and never brings one back`() throws {
        let m = model(), wire = try #require(m.connect(a, to: b)), before = m.document
        _ = m.apply([a: rect(1100, 500)], as: .move)
        let after = m.document
        #expect(after.wires[0].curve.start.side == .left && after.wires[0].id == wire.id)
        _ = m.undo()
        #expect(m.document == before)
        _ = m.redo()
        #expect(m.document == after)
        m.disconnect(wire.id)
        _ = m.undo()
        #expect(m.document.wires.isEmpty && m.document.nodes == before.nodes)
    }
}

@Suite struct WireFileTests {
    private let base = TestFolder.new(), id = UUID()
    private var file: LayoutFile { LayoutFile(base: base, id: id) }
    private var url: URL { base.appending(path: "projects/\(id.uuidString.lowercased()).json") }

    private func cleanUp() { try? FileManager.default.removeItem(at: base) }

    private func uuid(_ last: Int) -> UUID { UUID(uuidString: "00000000-0000-0000-0000-00000000000\(last)")! }

    /// Three terminals in a row, and a place of another kind.
    private var nodes: [CanvasNode] {
        (1...3).map { CanvasNode(terminal: uuid($0), frame: rect(CGFloat($0) * 600, 80)) }
            + [CanvasNode(id: uuid(4), kind: .other("card"), frame: rect(0, 900))]
    }

    private func wire(_ last: Int, _ source: Int, _ target: Int, both: Bool = false) -> CanvasWire {
        CanvasWire(
            id: uuid(last), source: uuid(source), target: uuid(target), goesBothWays: both,
            curve: WireCurve(from: nodes[source - 1].frame, to: nodes[target - 1].frame)
        )
    }

    private func json(of wire: CanvasWire) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(wire)) as? [String: Any])
    }

    /// A file with these terminals and with whatever is in `wires`.
    private func write(_ wires: Any, version: Int = 3) throws {
        try file.write(CanvasDocument(id: id, nodes: nodes))
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["wires"] = wires
        json["version"] = version
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    @Test func `they come back as they were`() throws {
        defer { cleanUp() }
        let document = CanvasDocument(id: id, nodes: nodes, wires: [wire(7, 1, 2), wire(8, 3, 2, both: true)])
        try file.write(document)
        #expect(file.read() == .current(document))
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["version"] as? Int == 5)
    }

    @Test(arguments: [1, 2]) func `a file from before them opens the same`(version: Int) throws {
        defer { cleanUp() }
        try write(NSNull(), version: version)
        #expect(file.read() == .current(CanvasDocument(id: id, nodes: nodes)))
    }

    @Test func `a wire that makes no sense takes only itself away, and no place counts as lost`() throws {
        defer { cleanUp() }
        let good = wire(7, 1, 2), other = wire(8, 2, 3)
        func bad(_ change: (inout [String: Any]) -> Void) throws -> [String: Any] {
            var json = try json(of: wire(9, 1, 3))
            change(&json)
            return json
        }
        let wires: [Any] = try [
            json(of: good), "nothing", 7,
            // The other way around it is still the same two.
            json(of: wire(9, 2, 1)),
            // With the id of the first one.
            json(of: wire(7, 1, 3)),
            bad { $0["target"] = uuid(1).uuidString }, bad { $0["target"] = uuid(5).uuidString },
            bad { $0["target"] = uuid(4).uuidString }, bad { $0["curve"] = nil }, bad { $0["goesBothWays"] = "yes" },
            bad { $0["curve"] = ["bendX": 0, "bendY": 1e9, "start": ["side": "left", "offset": 0], "end": ["side": "right", "offset": 0]] },
            bad { $0["curve"] = ["bendX": 0, "bendY": 0, "start": ["side": "left", "offset": -1], "end": ["side": "right", "offset": 0]] },
            bad { $0["curve"] = ["bendX": 0, "bendY": 0, "start": ["side": "front", "offset": 0], "end": ["side": "right", "offset": 0]] },
            json(of: other),
        ]
        try write(wires)
        #expect(file.read() == .current(CanvasDocument(id: id, nodes: nodes, wires: [good, other])))
        try write("none")
        #expect(file.read() == .current(CanvasDocument(id: id, nodes: nodes)))
    }

    @Test func `what could not be read again is not written over a good file`() throws {
        defer { cleanUp() }
        let good = CanvasDocument(id: id, nodes: nodes, wires: [wire(7, 1, 2)])
        try file.write(good)
        var stray = wire(8, 1, 3)
        stray.curve.bendX = .nan
        for wires in [[wire(7, 1, 2), wire(7, 2, 3)], [wire(7, 1, 2), wire(8, 2, 1)], [wire(7, 1, 4)], [stray]] {
            #expect(throws: LayoutError.noPermissionOrSpace) {
                try file.write(CanvasDocument(id: id, nodes: nodes, wires: wires))
            }
        }
        #expect(throws: LayoutError.noPermissionOrSpace) {
            try file.write(CanvasDocument(id: id, nodes: Array(nodes.dropFirst()), wires: [wire(7, 1, 2)]))
        }
        #expect(file.read() == .current(good))
    }
}
