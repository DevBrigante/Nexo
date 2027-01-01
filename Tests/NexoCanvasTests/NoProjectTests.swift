import Foundation
@testable import NexoCanvas
import NexoTestSupport
import Testing

@Suite struct NoProjectTests {
    private static let id = UUID(uuidString: "6E65786F-0000-4000-8000-000000000001")!
    private let home = "/tmp/nexo-home"

    @Test func `the canvas without a project has its own name and nothing of Git`() {
        let workspace = NoProject.workspace(Self.id, home: home)
        #expect(workspace.id == Self.id && workspace.folder == home)
        #expect(workspace.name == "Sem projeto" && workspace.usesGit == false && workspace.branch == nil)
        #expect(NoProject.otherID != Self.id)
    }

    @Test func `the project of the home folder leaves the list, and no other does`() {
        let other = Workspace(id: UUID(), folder: "/tmp/nexo-home/app"), chosen = Workspace(id: UUID(), folder: home)
        var list = WorkspaceList([Workspace(id: Self.id, folder: home), other])
        var isSeparate = list.separate(Self.id, from: home)
        #expect(isSeparate)
        #expect(list.workspaces == [other] && list.removed == nil)
        // One more slash is the same folder.
        list = WorkspaceList([other, Workspace(id: Self.id, folder: "/" + home)])
        isSeparate = list.separate(Self.id, from: home)
        #expect(isSeparate && list.workspaces == [other])
        // The person opened the home folder as a project: only the id tells the two apart.
        list = WorkspaceList([chosen, other])
        isSeparate = list.separate(Self.id, from: home)
        #expect(isSeparate && list.workspaces == [chosen, other])
    }

    @Test func `one that the person took away from the list does not come back as a project`() {
        var list = WorkspaceList([Workspace(id: Self.id, folder: home)])
        list.remove(Self.id)
        #expect(list.removedWorkspaces(at: home).count == 1)
        let isSeparate = list.separate(Self.id, from: home)
        #expect(isSeparate && list == WorkspaceList())
    }

    @Test func `the project of that id in another folder stays as it is`() {
        let moved = Workspace(id: Self.id, folder: "/tmp/nexo-home/app")
        var list = WorkspaceList([moved])
        let isSeparate = list.separate(Self.id, from: home)
        #expect(!isSeparate && list.workspaces == [moved])
    }
}

@Suite struct NoProjectFileTests {
    private struct Fixture {
        let base = TestFolder.new()
        var file: NoProjectFile { NoProjectFile(base: base) }
        var url: URL { base.appendingPathComponent("no-project.json") }

        func write(_ text: String, mode: Int = 0o600) throws {
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }

        func cleanUp() { try? FileManager.default.removeItem(at: base) }
    }

    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func `what the person did comes back from a file that is only of this user`(isWelcomeSeen: Bool, isLastOpen: Bool) throws {
        let f = Fixture(), state = NoProjectFile.State(isWelcomeSeen: isWelcomeSeen, isLastOpen: isLastOpen)
        defer { f.cleanUp() }
        #expect(f.file.read() == NoProjectFile.State())
        #expect(f.file.write(state))
        #expect(f.file.read() == state)
        for (url, mode) in [(f.base, 0o700), (f.url, 0o600)] {
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == mode)
        }
        // No folder and no name.
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: f.url)) as? [String: Any])
        #expect(Set(saved.keys) == ["version", "isWelcomeSeen", "isLastOpen"])
    }

    @Test(arguments: [
        "", "{", "[]", "true", #"{"version":1}"#, #"{"version":1,"isWelcomeSeen":true}"#,
        #"{"version":0,"isWelcomeSeen":true,"isLastOpen":true}"#, #"{"version":1,"isWelcomeSeen":"yes","isLastOpen":true}"#,
        #"{"version":1,"isWelcomeSeen":true,"isLastOpen":true,"folder":"/"}"#,
    ])
    func `a file with anything else says nothing, and a good one takes its place`(text: String) throws {
        let f = Fixture(), state = NoProjectFile.State(isWelcomeSeen: true)
        defer { f.cleanUp() }
        try f.write(text)
        #expect(f.file.read() == NoProjectFile.State())
        #expect(f.file.write(state) && f.file.read() == state)
    }

    @Test func `a file that another user could open says nothing`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.write(#"{"version":1,"isWelcomeSeen":true,"isLastOpen":true}"#, mode: 0o644)
        #expect(f.file.read() == NoProjectFile.State())
    }

    @Test func `the file of a newer version stays as it is`() throws {
        let f = Fixture(), text = #"{"version":2,"isWelcomeSeen":true,"isLastOpen":true,"more":1}"#
        defer { f.cleanUp() }
        try f.write(text)
        #expect(f.file.read() == NoProjectFile.State())
        #expect(!f.file.write(NoProjectFile.State(isLastOpen: true)))
        #expect(try String(contentsOf: f.url, encoding: .utf8) == text)
    }
}
