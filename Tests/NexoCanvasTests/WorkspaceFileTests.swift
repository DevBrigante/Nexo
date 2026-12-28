import Foundation
@testable import NexoCanvas
import Testing

private struct Fixture {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var file: WorkspaceFile { WorkspaceFile(base: base) }
    var current: URL { base.appendingPathComponent("workspaces.json") }
    var previous: URL { URL(filePath: current.path + ".previous") }
    var corrupted: URL { URL(filePath: current.path + ".corrupted") }

    func write(_ text: String) throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: current)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: base) }
}

private func item(
    id: String = "00000000-0000-0000-0000-000000000001", folder: String = "/tmp/a", commit: String? = nil
) -> String {
    #"{"id":"\#(id)","folder":"\#(folder)"\#(commit.map { #","firstCommit":"\#($0)""# } ?? "")}"#
}

private func json(version: Int = 1, _ items: [String]) -> String {
    #"{"version":\#(version),"workspaces":[\#(items.joined(separator: ","))]}"#
}

@Suite struct WorkspaceFileTests {
    private let first = Workspace(id: UUID(), folder: "/tmp/site-pessoal")
    private let second = Workspace(id: UUID(), folder: "/tmp/-loja \"2\"; açaí")

    @Test func `the list comes back in order, in a closed file that keeps the previous copy`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        #expect(f.file.read() == .missing)
        var known = first
        known.firstCommit = String(repeating: "0a", count: 20)
        known.usesGit = true
        known.branch = "main"
        try f.file.write(WorkspaceList([known, second]))
        try f.file.write(WorkspaceList([second, known]))
        #expect(f.file.read() == .current(WorkspaceList([second, known])))
        for (url, mode) in [(f.base, 0o700), (f.current, 0o600), (f.previous, 0o600)] {
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == mode)
        }
        try Data("{broken".utf8).write(to: f.current)
        #expect(f.file.read() == .recovered(previous: WorkspaceList([known, second])))
        #expect(try String(contentsOf: f.corrupted, encoding: .utf8) == "{broken")
    }

    @Test func `the smallest valid file is read`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.write(json([item(commit: String(repeating: "f", count: 64))]))
        guard case .current(let list) = f.file.read() else {
            Issue.record("the list was refused")
            return
        }
        #expect(list.workspaces.map(\.folder) == ["/tmp/a"] && list.workspaces[0].usesGit == nil)
    }

    @Test(arguments: [
        json([item(), item(folder: "/tmp/b")]),
        json([item(), item(id: "00000000-0000-0000-0000-000000000002")]),
        json([item(folder: "tmp/a")]), json([item(folder: "")]), json([item(folder: #"/tmp/\u0000a"#)]),
        json([item(commit: "HEAD")]), json([item(commit: String(repeating: "f", count: 41))]),
        json([item(commit: String(repeating: "g", count: 40))]), json([item(id: "1")]), json(version: 0, []),
        json((0...1000).map { item(id: UUID().uuidString, folder: "/tmp/\($0)") }),
    ])
    func `a list that Nexo would not write is set aside`(text: String) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.write(text)
        #expect(f.file.read() == .recovered(previous: nil))
        #expect(try String(contentsOf: f.corrupted, encoding: .utf8) == text)
        #expect(!FileManager.default.fileExists(atPath: f.current.path))
    }

    @Test func `a file that cannot be read now is not a damaged one, and nothing takes its place`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.file.write(WorkspaceList([first]))
        let bytes = try Data(contentsOf: f.current)
        try #require(chmod(f.current.path, 0) == 0)
        #expect(f.file.read() == .unreadable(previous: nil))
        #expect(throws: WorkspaceError.noPermissionOrSpace) { try f.file.write(WorkspaceList([second])) }
        try #require(chmod(f.current.path, 0o600) == 0)
        #expect(try Data(contentsOf: f.current) == bytes)

        try f.file.write(WorkspaceList([second]))
        try #require(chmod(f.current.path, 0) == 0)
        #expect(f.file.read() == .unreadable(previous: WorkspaceList([first])))
        try #require(chmod(f.current.path, 0o600) == 0)
        #expect(f.file.read() == .current(WorkspaceList([second])))
    }

    @Test(arguments: [true, false])
    func `a previous copy that cannot be read now may be the only good one`(isDamaged: Bool) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.file.write(WorkspaceList([first]))
        try f.file.write(WorkspaceList([second]))
        if isDamaged { try f.write("{broken") } else { try FileManager.default.removeItem(at: f.current) }
        try #require(chmod(f.previous.path, 0) == 0)
        for _ in 0..<2 { #expect(f.file.read() == .unreadable(previous: nil)) }
        try #require(chmod(f.previous.path, 0o600) == 0)
        #expect(f.file.read() == .recovered(previous: WorkspaceList([first])))
    }

    @Test(arguments: ["{broken", nil])
    func `a previous copy of a newer version may be the only good one, and nothing changes`(current: String?) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let newer = #"{"version":2,"groups":[]}"#
        try f.write(newer)
        try FileManager.default.moveItem(at: f.current, to: f.previous)
        if let current { try f.write(current) }
        for _ in 0..<2 {
            #expect(f.file.read() == .newerVersion)
            #expect(throws: WorkspaceError.newerVersion) { try f.file.write(WorkspaceList([first])) }
        }
        #expect(try String(contentsOf: f.previous, encoding: .utf8) == newer)
        #expect((try? String(contentsOf: f.current, encoding: .utf8)) == current)
        #expect(!FileManager.default.fileExists(atPath: f.corrupted.path))
    }

    @Test func `a newer version and a link are left alone`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        let newer = #"{"version":2,"groups":[]}"#
        try f.write(newer)
        #expect(f.file.read() == .newerVersion)
        #expect(throws: WorkspaceError.newerVersion) { try f.file.write(WorkspaceList([first])) }
        #expect(try String(contentsOf: f.current, encoding: .utf8) == newer)

        let target = f.base.appendingPathComponent("target")
        try FileManager.default.moveItem(at: f.current, to: target)
        try FileManager.default.createSymbolicLink(at: f.current, withDestinationURL: target)
        #expect(f.file.read() == .recovered(previous: nil))
        #expect(try String(contentsOf: target, encoding: .utf8) == newer)
    }
}

@Suite struct WorkspaceListTests {
    @Test func `the project in use goes to the top, and an adopted one to the end`() {
        let a = UUID(), b = UUID(), c = UUID()
        var list = WorkspaceList([Workspace(id: a, folder: "/tmp/a"), Workspace(id: b, folder: "/tmp/b")])
        list.touch(b)
        #expect(list.workspaces.map(\.id) == [b, a])
        list.adopt(c, folder: "/tmp/c")
        list.adopt(a, folder: "/tmp/other")
        list.touch(UUID())
        #expect(list.workspaces.map(\.id) == [b, a, c])
        #expect(list.workspaces.map(\.folder) == ["/tmp/b", "/tmp/a", "/tmp/c"])
        #expect(list.workspaces.map(\.name) == ["b", "a", "c"])
    }

    @Test func `opening a folder makes one project, and opening it again finds the same`() {
        var list = WorkspaceList()
        let a = list.open(folder: "/tmp/a"), b = list.open(folder: "/tmp/b")
        #expect(a.id != b.id && list.workspaces == [b, a])
        #expect(list.open(folder: "/tmp/a") == a && list.workspaces == [a, b])
        // One adopted with a slash of its own is still in that folder.
        let lost = UUID()
        var other = WorkspaceList([Workspace(id: UUID(), folder: "/tmp/b")])
        other.adopt(lost, folder: "/tmp/b")
        other.relocate(other.workspaces[0].id, to: "/tmp/c")
        #expect(other.workspace(at: "/tmp/b")?.id == lost && other.open(folder: "/tmp/b").id == lost)
    }

    @Test func `a known first commit does not change, and the rest is the last thing Git said`() {
        let first = String(repeating: "0a", count: 20), other = String(repeating: "0b", count: 20)
        var list = WorkspaceList()
        let id = list.open(folder: "/tmp/a").id
        list.update(id, usesGit: true, branch: "main", firstCommit: nil)
        list.update(id, usesGit: true, branch: "main", firstCommit: first)
        list.update(id, usesGit: true, branch: nil, firstCommit: other)
        list.relocate(id, to: "/tmp/b")
        list.update(UUID(), usesGit: false, branch: nil, firstCommit: nil)
        #expect(list.workspaces.count == 1 && list.workspace(id)?.folder == "/tmp/b")
        #expect(list.workspace(id)?.firstCommit == first && list.workspace(id)?.usesGit == true)
        #expect(list.workspace(id)?.branch == nil)
    }

    @Test func `an adopted project in the folder of another still fits in the list`() throws {
        var list = WorkspaceList([Workspace(id: UUID(), folder: "/private/tmp")])
        list.adopt(UUID(), folder: "/private/tmp")
        list.adopt(UUID(), folder: "/private/tmp")
        #expect(list.workspaces.count == 3 && list.isValid)
        for workspace in list.workspaces {
            #expect(workspace.name == "tmp")
            #expect(try FileManager.default.contentsOfDirectory(atPath: workspace.folder)
                == FileManager.default.contentsOfDirectory(atPath: "/private/tmp"))
        }
    }

    @Test func `a project that goes to the folder of another still fits in the list`() {
        var list = WorkspaceList([Workspace(id: UUID(), folder: "/tmp/a"), Workspace(id: UUID(), folder: "/tmp/b")])
        list.relocate(list.workspaces[1].id, to: "/tmp/a")
        #expect(list.isValid && list.workspaces.map(\.name) == ["a", "a"])
        list.relocate(list.workspaces[0].id, to: "/tmp/a")
        #expect(list.workspaces[0].folder == "/tmp/a")
    }

    @Test func `one project over the limit does not stop the list from being saved, nor takes the place of another`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        var list = WorkspaceList((1...999).map { Workspace(id: UUID(), folder: "/tmp/\($0)") })
        #expect(!list.isFull)
        list.open(folder: "/tmp/1000")
        #expect(list.isFull && list.fitting(besides: nil) == list)
        try f.file.write(list)

        let saved = list, alive = UUID()
        list.adopt(alive, folder: "/tmp/alive")
        #expect(list.workspaces.count == 1001 && list.fitting(besides: saved) == saved)
        // Also when it is the one in use.
        list.touch(alive)
        list.touch(saved.workspaces[999].id)
        let fitting = list.fitting(besides: saved)
        #expect(fitting.workspaces.map(\.id) == [saved.workspaces[999].id] + saved.workspaces.dropLast().map(\.id))
        try f.file.write(fitting)
        #expect(f.file.read() == .current(fitting))
    }

    @Test func `matching searches name and path without accents or case`() {
        let app = Workspace(id: UUID(), folder: "/tmp/app-pedidos")
        let sao = Workspace(id: UUID(), folder: "/tmp/Clientes/São João")
        let apiX = Workspace(id: UUID(), folder: "/tmp/x/api")
        let apiY = Workspace(id: UUID(), folder: "/tmp/y/api")
        let list = WorkspaceList([app, sao, apiX, apiY])

        #expect(list.matching("") == [app, sao, apiX, apiY])
        #expect(list.matching("   ") == [app, sao, apiX, apiY])
        #expect(list.matching("sao") == [sao])
        #expect(list.matching("JOÃO") == [sao])
        #expect(list.matching("clientes") == [sao])
        #expect(list.matching("API") == [apiX, apiY])
        #expect(list.matching("/x/") == [apiX])
        #expect(list.matching("zzz").isEmpty)
    }
}
