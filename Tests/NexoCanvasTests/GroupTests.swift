import CoreGraphics
import Foundation
import NexoTestSupport
import Testing
@testable import NexoCanvas

private let nodeSize = CGSize(width: 180, height: 32)
private let viewport = CGSize(width: 1120, height: 780)

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 400, _ height: CGFloat = 300) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

private func id(_ last: Int) -> UUID {
    UUID(uuidString: "00000000-0000-0000-0000-0000000000\(String(last + 10))") ?? UUID()
}

private func inside(_ last: Int) -> CanvasGroup.Member { CanvasGroup.Member(terminal: id(last)) }
private func outside(_ last: Int) -> CanvasGroup.Member { CanvasGroup.Member(terminal: id(last), isOutside: true) }

@MainActor
@Suite struct GroupTests {
    /// In rows of four, with room between them.
    private func model(_ count: Int = 4) -> CanvasModel {
        CanvasModel(document: CanvasDocument(id: UUID(), nodes: (0..<count).map {
            CanvasNode(terminal: id($0), frame: rect(CGFloat($0 % 4) * 440, 100 + CGFloat($0 / 4) * 340))
        }))
    }

    @Test func `the node goes near the middle of those inside, over nothing`() throws {
        let m = model()
        let group = try #require(m.addGroup(name: "Filtros", members: [inside(0), inside(1), outside(3)], nodeSize: nodeSize))
        #expect(m.groups == [group] && group.inside == [id(0), id(1)] && group.outside == [id(3)])
        #expect(m.document.nodes.allSatisfy { !$0.frame.intersects(group.frame) })
        #expect(group.frame.size == nodeSize && abs(group.frame.midX - 420) <= 1)
        #expect(m.group(around: id(0)) == group && m.group(around: id(3)) == nil && m.group(group.id) == group)
        // Everything in view has the node in it.
        #expect(m.contentBounds()?.contains(group.frame) == true)
        let camera = try #require(m.cameraShowingAll(in: viewport))
        #expect(camera.shows(group.frame, in: CanvasMetrics.desk(in: viewport)))

        let next = try #require(m.addGroup(name: "Testes", members: [inside(2), inside(3)], nodeSize: nodeSize))
        #expect(!next.frame.intersects(group.frame))
    }

    @Test func `between two terminals with room, it goes in the middle`() {
        let place = CanvasModel.freePlace(of: nodeSize, near: CGPoint(x: 600, y: 200), among: [rect(0, 0), rect(800, 0)])
        #expect(place == rect(510, 184, 180, 32))
    }

    @Test func `the rules of the groups hold`() throws {
        let m = model(20)
        #expect(m.addGroup(name: "A", members: [inside(0), outside(1)], nodeSize: nodeSize) == nil)
        #expect(m.addGroup(name: "A", members: [inside(0), inside(0)], nodeSize: nodeSize) == nil)
        #expect(m.addGroup(name: "", members: [inside(0), inside(1)], nodeSize: nodeSize) == nil)
        #expect(m.addGroup(name: "A", members: [inside(0), inside(40)], nodeSize: nodeSize) == nil)
        #expect(m.addGroup(name: "A", members: (0..<9).map(inside), nodeSize: nodeSize) == nil)
        #expect(m.addGroup(name: "A", members: [inside(0), inside(1)] + (2..<11).map(outside), nodeSize: nodeSize) == nil)
        #expect(m.groups.isEmpty)

        let first = try #require(m.addGroup(name: "A", members: (0..<8).map(inside) + (8..<16).map(outside), nodeSize: nodeSize))
        // One is inside a single group, and may be outside of others.
        #expect(m.addGroup(name: "B", members: [inside(7), inside(8)], nodeSize: nodeSize) == nil)
        #expect(m.addGroup(first.id, name: "B", members: [inside(8), inside(9)], nodeSize: nodeSize) == nil)
        #expect(m.addGroup(name: "B", members: [inside(8), inside(9), outside(0)], nodeSize: nodeSize) != nil)
    }

    @Test func `the suggested name is the first number that is free`() {
        let m = model()
        #expect(m.suggestedGroupName == "Grupo 1")
        _ = m.addGroup(name: "Grupo 1", members: [inside(0), inside(1)], nodeSize: nodeSize)
        #expect(m.suggestedGroupName == "Grupo 2")
        _ = m.addGroup(name: "Grupo 3", members: [inside(2), inside(3)], nodeSize: nodeSize)
        #expect(m.suggestedGroupName == "Grupo 2")
    }

    @Test func `who is in it changes, and the middle of the node stays`() throws {
        let m = model(), group = try #require(m.addGroup(name: "A", members: [inside(0), inside(1)], nodeSize: nodeSize))
        let members = [inside(0), inside(1), inside(2)], wider = CGSize(width: 200, height: 32)
        let isChanged = m.setGroup(group.id, name: "A", members: members, nodeSize: wider)
        let after = try #require(m.group(group.id))
        #expect(isChanged && after.members == members && after.frame.size == wider)
        #expect(after.frame.midX == group.frame.midX && after.frame.midY == group.frame.midY)
        // The same again, one too few, and one that is not there.
        #expect(!m.setGroup(group.id, name: "A", members: members, nodeSize: wider))
        #expect(!m.setGroup(group.id, name: "A", members: [inside(0)], nodeSize: wider))
        #expect(!m.setGroup(UUID(), name: "A", members: members, nodeSize: wider))
        #expect(m.group(group.id) == after)
        #expect(m.removeGroup(group.id) && !m.removeGroup(group.id) && m.groups.isEmpty)
    }

    @Test func `a terminal that closes leaves its groups, and the last but one takes the group along`() throws {
        let m = model()
        let group = try #require(
            m.addGroup(name: "A", members: [inside(0), inside(1), inside(2), outside(3)], nodeSize: nodeSize)
        )
        m.remove(id(3))
        #expect(m.group(group.id)?.members == [inside(0), inside(1), inside(2)])
        m.remove(id(2))
        #expect(m.group(group.id)?.members == [inside(0), inside(1)])
        #expect(m.apply([group.id: group.frame.offsetBy(dx: 40, dy: 0)], as: .move) != nil)
        m.remove(id(1))
        #expect(m.groups.isEmpty && !m.canUndo)
    }

    @Test func `while a terminal waits, its place in the group does too`() throws {
        let m = model(3), group = try #require(m.addGroup(name: "A", members: [inside(0), inside(1)], nodeSize: nodeSize))
        let size = CGSize(width: 400, height: 300), visible = CGRect(x: 0, y: 62, width: 1120, height: 718)
        m.reconcile(alive: [(id(0), size)], visibleArea: visible, keepingPlaces: true)
        #expect(m.savedDocument.groups == [group])
        m.reconcile(alive: [(id(0), size), (id(1), size)], visibleArea: visible)
        #expect(m.groups == [group])
        m.reconcile(alive: [(id(0), size)], visibleArea: visible)
        #expect(m.groups.isEmpty)
    }

    @Test func `moving the node is a step to undo, and the presses of an arrow are a single one`() throws {
        let m = model(), group = try #require(m.addGroup(name: "A", members: [inside(0), inside(1)], nodeSize: nodeSize))
        let dragged = group.frame.offsetBy(dx: 100, dy: 60)
        #expect(m.apply([group.id: dragged], as: .move)?.after == [group.id: dragged])
        for _ in 0..<5 { _ = m.nudge(group: group.id, by: CGVector(dx: 10, dy: 0)) }
        #expect(m.group(group.id)?.frame == dragged.offsetBy(dx: 50, dy: 0))
        _ = m.undo()
        #expect(m.group(group.id)?.frame == dragged)
        _ = m.redo()
        #expect(m.group(group.id)?.frame == dragged.offsetBy(dx: 50, dy: 0))
        // After a step back or forward, the next press is another step.
        _ = m.nudge(group: group.id, by: CGVector(dx: 0, dy: 10))
        _ = m.undo()
        #expect(m.group(group.id)?.frame == dragged.offsetBy(dx: 50, dy: 0))
        _ = m.undo()
        _ = m.undo()
        #expect(m.group(group.id)?.frame == group.frame && !m.canUndo)
        #expect(m.nudge(group: group.id, by: CGVector(dx: 5_000_000, dy: 0)) == nil)
        #expect(m.nudge(group: UUID(), by: CGVector(dx: 1, dy: 0)) == nil)
    }

    @Test func `the keyboard reaches the node, and starts from a terminal`() throws {
        let m = model(2), group = try #require(m.addGroup(name: "A", members: [inside(0), inside(1)], nodeSize: nodeSize))
        #expect(m.next(after: nil, forward: true, viewport: viewport) == id(1))
        var reached: Set<UUID> = [], at: UUID? = id(0)
        for _ in 0..<3 {
            at = m.next(after: at, forward: true, viewport: viewport)
            if let at { reached.insert(at) }
        }
        #expect(reached == [id(0), id(1), group.id] && at == id(0))
        let isBelow = group.frame.midY > 250
        #expect(m.neighbor(of: id(0), to: isBelow ? .down : .up, viewport: viewport) == group.id)
        #expect(m.neighbor(of: group.id, to: .left, viewport: viewport) == id(0))
    }

    /// The places of the design.
    @Test func `the lines come out of the side that faces the node, and get to it from above or from below`() {
        let node = CGRect(x: 520, y: 524, width: 164, height: 32)
        let left = CanvasGroup.path(from: CGRect(x: 52, y: 102, width: 482, height: 405), to: node)
        #expect(left.start == CGPoint(x: 534, y: 304.5) && left.end == CGPoint(x: 597, y: 524) && left.heading == .right)
        let right = CanvasGroup.path(from: CGRect(x: 637, y: 147, width: 428, height: 299), to: node)
        #expect(right.start == CGPoint(x: 637, y: 296.5) && right.end == CGPoint(x: 607, y: 524) && right.heading == .left)
        let under = CanvasGroup.path(from: CGRect(x: 104, y: 540, width: 428, height: 196), to: node)
        #expect(under.start == CGPoint(x: 532, y: 638) && under.end == CGPoint(x: 597, y: 556))
        #expect(under.control.y == 638 && under.heading == .right)
        // One over the node, and one by its side.
        let over = CanvasGroup.path(from: rect(400, 100), to: node)
        #expect(over.start == CGPoint(x: 602, y: 400) && over.end == CGPoint(x: 602, y: 524) && over.heading == .bottom)
        let beside = CanvasGroup.path(from: rect(0, 390), to: node)
        #expect(beside.start == CGPoint(x: 400, y: 540) && beside.end == CGPoint(x: 520, y: 540))
    }
}

@Suite struct GroupFileTests {
    private let base = TestFolder.new(), project = UUID()
    private var file: LayoutFile { LayoutFile(base: base, id: project) }
    private var nodes: [CanvasNode] {
        (0..<4).map { CanvasNode(terminal: id($0), frame: rect(CGFloat($0) * 440, 100)) }
    }

    private func group(_ last: Int, _ members: [CanvasGroup.Member], name: String = "Filtros") -> CanvasGroup {
        CanvasGroup(id: id(last), name: name, members: members, frame: CGRect(x: 10, y: 20.5, width: 180, height: 32))
    }

    private func json(of group: CanvasGroup) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(group)) as? [String: Any])
    }

    /// The file of the good document, with something else in place of a part of it.
    private func write(_ changes: [String: Any?], over document: CanvasDocument? = nil) throws {
        try file.write(document ?? CanvasDocument(id: project, nodes: nodes))
        let url = base.appendingPathComponent("projects/\(project.uuidString.lowercased()).json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        for (key, value) in changes { json[key] = value }
        try JSONSerialization.data(withJSONObject: json).write(to: url)
    }

    @Test func `the groups come back as they were`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let document = CanvasDocument(
            id: project, nodes: nodes, groups: [group(70, [inside(0), inside(1), outside(3)]), group(71, [inside(2), inside(3)])]
        )
        try file.write(document)
        #expect(file.read() == .current(document))
    }

    @Test func `a file of version 3 opens with its wires and no groups, and the one of a newer Nexo is left alone`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let curve = WireCurve(from: nodes[0].frame, to: nodes[1].frame)
        let wire = CanvasWire(id: id(60), source: id(0), target: id(1), curve: curve)
        let wires = try JSONSerialization.jsonObject(with: JSONEncoder().encode([wire]))
        try write(["version": 3, "wires": wires, "groups": nil])
        #expect(file.read() == .current(CanvasDocument(id: project, nodes: nodes, wires: [wire])))
        try write(["version": 6])
        #expect(file.read() == .newerVersion)
        #expect(throws: LayoutError.newerVersion) { try file.write(CanvasDocument(id: project, nodes: nodes)) }
    }

    /// What the person has on the canvas in a file of the version 4, the one before the groups.
    private func withNotes(groups: [CanvasGroup] = []) throws -> CanvasDocument {
        let notes = try [("note", nil), ("markdown", try #require(FileReference("docs/filters.md")))].enumerated().map { place, note in
            CanvasNode(id: id(50 + place), kind: .other(note.0), frame: rect(CGFloat(place) * 440, 500, 320, 240), file: note.1)
        }
        let curve = WireCurve(from: nodes[0].frame, to: nodes[1].frame)
        // The notes are among the terminals, and the order is the one of the canvas.
        return CanvasDocument(
            id: project, nodes: [nodes[0], notes[0], nodes[1], notes[1], nodes[2], nodes[3]],
            wires: [CanvasWire(id: id(60), source: id(0), target: id(1), curve: curve)], groups: groups
        )
    }

    @Test func `a file of version 4 opens with its notes and no groups, and becomes of this one only when written`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let document = try withNotes()
        try write(["version": 4, "groups": nil], over: document)
        let url = base.appendingPathComponent("projects/\(project.uuidString.lowercased()).json"), before = try Data(contentsOf: url)
        #expect(file.read() == .current(document))
        #expect(try Data(contentsOf: url) == before)
        try file.write(document)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(json["version"] as? Int == 5 && file.read() == .current(document))
    }

    @Test func `a file of version 5 has the groups and the notes, and a bad one of either leaves the other`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let good = group(70, [inside(0), inside(1), outside(3)]), document = try withNotes(groups: [good])
        try write(["version": 5], over: document)
        #expect(file.read() == .current(document))
        // A note is never in a group, whatever the file says.
        try write(["groups": [json(of: group(70, [inside(0), inside(51)]))]], over: document)
        #expect(file.read() == .current(try withNotes()))

        let nodes = document.nodes.filter { $0.file == nil }
        let places = try JSONSerialization.jsonObject(with: JSONEncoder().encode(document.nodes)) as? [[String: Any]]
        try write(["nodes": try #require(places).map { place in
            var place = place
            if place["file"] != nil { place["file"] = "../filters.md" }
            return place
        }], over: document)
        #expect(file.read() == .partial(
            CanvasDocument(id: project, nodes: nodes, wires: document.wires, groups: [good]), lost: 1
        ))
    }

    @Test func `a group that makes no sense takes only itself away`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let good = group(70, [inside(0), inside(1)])
        func changed(_ key: String, _ value: Any) throws -> Any {
            var json = try json(of: group(80, [inside(2), inside(3)]))
            json[key] = value
            return json
        }
        let groups: [Any] = try [
            json(of: good), 7, [:] as [String: Any],
            changed("name", ""), changed("name", String(repeating: "a", count: 101)), changed("width", 0),
            changed("x", 2_000_000), changed("members", [] as [Any]), changed("id", "x"),
            // The same id, and a terminal that is already inside another.
            json(of: group(70, [inside(2), inside(3)])), json(of: group(81, [inside(1), inside(2)])),
            // Without the one that is not in the file, only one is left.
            json(of: group(82, [inside(2), inside(30)])),
        ]
        try write(["groups": groups])
        #expect(file.read() == .current(CanvasDocument(id: project, nodes: nodes, groups: [good])))
        for groups in ["x", ["a": 1]] as [Any] {
            try write(["groups": groups])
            #expect(file.read() == .current(CanvasDocument(id: project, nodes: nodes)))
        }
    }

    @Test func `a group goes on without a terminal whose place was lost`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        try write(["groups": [json(of: group(70, [inside(0), inside(1), inside(30), outside(31)]))]])
        #expect(file.read() == .current(CanvasDocument(id: project, nodes: nodes, groups: [group(70, [inside(0), inside(1)])])))
    }

    @Test func `what the file would refuse is not written`() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let good = CanvasDocument(id: project, nodes: nodes, groups: [group(70, [inside(0), inside(1)])])
        try file.write(good)
        for groups in [
            [group(70, [inside(0)])], [group(70, [inside(0), inside(1)]), group(71, [inside(1), inside(2)])],
            [group(70, [inside(0), inside(30)])], [group(70, [inside(0), inside(1)]), group(70, [inside(2), inside(3)])],
        ] {
            #expect(throws: LayoutError.noPermissionOrSpace) {
                try file.write(CanvasDocument(id: project, nodes: nodes, groups: groups))
            }
        }
        #expect(file.read() == .current(good))
    }
}
