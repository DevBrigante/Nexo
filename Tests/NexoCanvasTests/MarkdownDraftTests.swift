import Foundation
@testable import NexoStorage
import NexoTestSupport
import Testing
@testable import NexoCanvas

@Suite struct MarkdownDraftTests {
    private struct Desk {
        let base = TestFolder.new("drafts"), project = UUID(), id = UUID()
        var folder: DraftsFolder { DraftsFolder(base: base, project: project) }
        var place: URL { base.appending(path: "drafts/\(project.uuidString.lowercased())") }
        var file: URL { place.appending(path: "\(id.uuidString.lowercased()).json") }
        var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? []).sorted() }

        func draft(_ text: String = "\u{FEFF}mine\r\n", isExpected: Bool = false) throws -> Draft {
            Draft(
                id: id, file: try #require(FileReference("docs/filters.md")), data: Data(text.utf8),
                base: Draft.Digest(Data("theirs".utf8)), isExpected: isExpected
            )
        }

        func put(_ text: String) throws {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        func cleanUp() {
            chmod(file.path, 0o600)
            try? FileManager.default.removeItem(at: base)
        }
    }

    @Test(arguments: [true, false])
    func `comes back as it was, closed to others, and goes away`(isExpected: Bool) throws {
        let desk = Desk(), draft = try desk.draft(isExpected: isExpected)
        defer { desk.cleanUp() }
        #expect(desk.folder.read() == DraftsFolder.Reading())
        try desk.folder.write(desk.draft("older"))
        try desk.folder.write(draft)
        #expect(desk.folder.read()?.drafts == [desk.id: draft])
        var info = stat()
        #expect(lstat(desk.file.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        #expect(lstat(desk.place.path, &info) == 0 && info.st_mode & 0o777 == 0o700)
        #expect(desk.folder.remove(desk.id) && desk.folder.remove(desk.id) && desk.names.isEmpty)
    }

    @Test func `the largest file there may be fits in one`() throws {
        let desk = Desk()
        defer { desk.cleanUp() }
        let draft = try desk.draft(String(repeating: "\u{1}\"", count: MarkdownText.byteLimit / 2))
        try desk.folder.write(draft)
        #expect(desk.folder.read()?.drafts[desk.id] == draft)
    }

    @Test(arguments: ["garbage", "{\"version\":0}", "{\"version\":1}"])
    func `one that says nothing stays next to the new one`(text: String) throws {
        let desk = Desk()
        defer { desk.cleanUp() }
        try desk.put(text)
        #expect(desk.folder.read()?.damaged == [desk.id] && desk.names.count == 1)
        try desk.folder.write(desk.draft())
        try desk.put(text)
        #expect(desk.folder.remove(desk.id))
        let name = desk.file.lastPathComponent
        #expect(desk.names == [name + ".corrupted", name + ".corrupted-2"])
        #expect(try String(contentsOf: desk.place.appending(path: name + ".corrupted"), encoding: .utf8) == text)
    }

    @Test func `one of a newer Nexo, or that the system does not let it read, is left as it is`() throws {
        let desk = Desk()
        defer { desk.cleanUp() }
        try desk.put("{\"version\":99}")
        #expect(desk.folder.read()?.newer == [desk.id])
        #expect(throws: DraftsFolder.NotSaved.self) { try desk.folder.write(desk.draft()) }
        #expect(!desk.folder.remove(desk.id) && desk.names.count == 1)
        chmod(desk.file.path, 0)
        #expect(desk.folder.read()?.unreadable == [desk.id] && desk.folder.read()?.unknown == [desk.id])
        #expect(throws: DraftsFolder.NotSaved.self) { try desk.folder.write(desk.draft()) }
        #expect(!desk.folder.remove(desk.id) && desk.names.count == 1)
    }

    @Test func `only the same bytes are the same file`() {
        #expect(Draft.Digest(Data("é".utf8)) == Draft.Digest(Data("é".utf8)))
        #expect(Draft.Digest(Data("é".utf8)) != Draft.Digest(Data("e\u{301}".utf8)))
    }
}
