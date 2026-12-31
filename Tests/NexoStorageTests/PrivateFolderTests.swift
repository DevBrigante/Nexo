import Foundation
@testable import NexoStorage
import NexoTestSupport
import Testing

private struct Fixture {
    let base = TestFolder.new()
    var url: URL { base.appendingPathComponent("inner") }
    var folder: PrivateFolder { PrivateFolder(base).subfolder("inner") }

    func file(_ name: String) -> URL { url.appendingPathComponent(name) }

    func cleanUp() {
        chmod(url.path, 0o700)
        try? FileManager.default.removeItem(at: base)
    }
}

private func mode(_ url: URL) -> mode_t {
    var info = stat()
    return lstat(url.path, &info) == 0 ? info.st_mode & 0o7777 : 0
}

@Suite struct PrivateFolderTests {
    @Test func `writes and reads back, closed to others`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        #expect(f.folder.read("a", limit: 10) == .missing)
        try f.folder.write("a", Data("one".utf8))
        try f.folder.write("a", Data("two".utf8))
        #expect(f.folder.read("a", limit: 3) == .data(Data("two".utf8)))
        #expect(f.folder.read("a", limit: 2) == .invalid)
        #expect(mode(f.base) == 0o700)
        #expect(mode(f.url) == 0o700)
        #expect(mode(f.file("a")) == 0o600)
        #expect(f.folder.names() == ["a"])
    }

    @Test(arguments: [0o644, 0o640, 0o604, 0o620, 0o602, 0o610, 0o601, 0o666, 0o700, 0o500] as [mode_t])
    func `one that another user could open, or that runs, is not read as our own`(open: mode_t) throws {
        let f = Fixture()
        defer { f.cleanUp() }
        #expect(f.folder.readOwn("a", limit: 10) == .missing)
        try f.folder.write("a", Data("one".utf8))
        #expect(f.folder.readOwn("a", limit: 3) == .data(Data("one".utf8)) && f.folder.readOwn("a", limit: 2) == .invalid)
        chmod(f.file("a").path, open)
        #expect(f.folder.readOwn("a", limit: 10) == .invalid && f.folder.read("a", limit: 10) == .data(Data("one".utf8)))
        chmod(f.file("a").path, 0o400)
        #expect(f.folder.readOwn("a", limit: 10) == .data(Data("one".utf8)))
        try FileManager.default.createSymbolicLink(at: f.file("link"), withDestinationURL: f.file("a"))
        try FileManager.default.createDirectory(at: f.file("folder"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        #expect(f.folder.readOwn("link", limit: 10) == .invalid && f.folder.readOwn("folder", limit: 1 << 20) == .invalid)
    }

    @Test func `a folder already open to others loses that access`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.folder.prepare()
        chmod(f.base.path, 0o755)
        chmod(f.url.path, 0o777)
        try f.folder.write("a", Data())
        #expect(mode(f.base) == 0o700)
        #expect(mode(f.url) == 0o700)
    }

    @Test func `a link is not followed, in place of the file or of the folder`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.folder.write("target", Data("untouched".utf8))
        try FileManager.default.createSymbolicLink(at: f.file("link"), withDestinationURL: f.file("target"))
        #expect(f.folder.read("link", limit: 100) == .invalid)
        try f.folder.write("link", Data("new".utf8))
        #expect(f.folder.read("target", limit: 100) == .data(Data("untouched".utf8)))
        #expect(f.folder.read("link", limit: 100) == .data(Data("new".utf8)))

        try FileManager.default.createSymbolicLink(at: f.base.appendingPathComponent("other"), withDestinationURL: f.url)
        let linked = PrivateFolder(f.base).subfolder("other")
        #expect(linked.read("target", limit: 100) == .unreadable)
        #expect(throws: PrivateFolder.WriteError.self) { try linked.write("target", Data()) }
        #expect(!linked.remove("target"))
        linked.excludeFromBackup()
        #expect(getxattr(f.url.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) < 0)
        linked.removeLeftovers()
        #expect(f.folder.read("target", limit: 100) == .data(Data("untouched".utf8)))
    }

    @Test func `a failed write keeps the file and leaves nothing behind`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.folder.write("a", Data("good".utf8))
        chmod(f.url.path, 0o500)
        #expect(throws: PrivateFolder.WriteError.self) { try f.folder.write("a", Data("other".utf8)) }
        chmod(f.url.path, 0o700)
        // Nothing can replace a folder with things inside, and by then the temporary file already exists.
        try FileManager.default.createDirectory(at: f.file("b/c"), withIntermediateDirectories: true)
        #expect(throws: PrivateFolder.WriteError.self) { try f.folder.write("b", Data("other".utf8)) }
        #expect(f.folder.read("a", limit: 100) == .data(Data("good".utf8)))
        #expect(Set(f.folder.names()) == ["a", "b"])
    }

    @Test func `what an interrupted write left is removed, and nothing else`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.folder.write("a.txt", Data())
        try Data("fake text".utf8).write(to: f.file(".\(UUID().uuidString).tmp"))
        f.folder.removeLeftovers()
        #expect(f.folder.names() == ["a.txt"])
    }

    @Test func `removing tells whether the file is gone, and one that is not there is`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        #expect(f.folder.remove("a"))
        try f.folder.write("a", Data("fake text".utf8))
        chmod(f.url.path, 0o500)
        #expect(!f.folder.remove("a"))
        #expect(f.folder.names() == ["a"])
        chmod(f.url.path, 0o700)
        #expect(f.folder.remove("a") && f.folder.remove("a"))
        #expect(f.folder.names() == [])
    }

    @Test func `a damaged file is set aside, closed to others`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.folder.prepare()
        try Data("{".utf8).write(to: f.file("a"))
        chmod(f.file("a").path, 0o644)
        f.folder.setAside("a")
        #expect(f.folder.read("a", limit: 10) == .missing)
        #expect(f.folder.read("a.corrupted", limit: 10) == .data(Data("{".utf8)))
        #expect(mode(f.file("a.corrupted")) == 0o600)
    }

    @Test func `the folder can be left out of the backup`() throws {
        let f = Fixture()
        defer { f.cleanUp() }
        try f.folder.prepare()
        let mark = "com.apple.metadata:com_apple_backup_excludeItem"
        #expect(getxattr(f.url.path, mark, nil, 0, 0, 0) < 0)
        f.folder.excludeFromBackup()
        #expect(getxattr(f.url.path, mark, nil, 0, 0, 0) > 0)
    }
}
