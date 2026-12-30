import Foundation
@testable import NexoStorage
import NexoTestSupport
import Synchronization
import Testing

/// A folder as one of a project, by its real path.
private struct Desk {
    let folder: String

    init() throws {
        let made = TestFolder.new("project")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        folder = try UserFile.real(made.path)
    }

    func url(_ name: String) -> URL { URL(filePath: folder).appending(path: name) }
    func file(_ name: String = "filters.md") -> UserFile { UserFile(folder: folder, name: name) }
    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() }
    func text(_ name: String = "filters.md") -> String? { (try? Data(contentsOf: url(name))).map { String(decoding: $0, as: UTF8.self) } }

    @discardableResult
    func put(_ text: String, in name: String = "filters.md") throws -> UserFile {
        try Data(text.utf8).write(to: url(name))
        return file(name)
    }

    func info(_ name: String = "filters.md") -> stat {
        var info = stat()
        lstat(url(name).path, &info)
        return info
    }

    func cleanUp() {
        chmod(folder, 0o700)
        try? FileManager.default.removeItem(atPath: folder)
    }
}

private let old = Data("old".utf8), new = Data("newer".utf8), temporary = ".nexo-test.tmp"

private func problem<T>(_ body: () throws(UserFile.Problem) -> T) -> UserFile.Problem? {
    do throws(UserFile.Problem) {
        _ = try body()
        return nil
    } catch {
        return error
    }
}

@Suite struct UserFileTests {
    @Test func `reading changes nothing, and the new version takes the place of the one that was read`() throws {
        let desk = try Desk(), file = try desk.put("old")
        defer { desk.cleanUp() }
        chmod(file.path, 0o640)
        #expect(setxattr(file.path, "user.label", "red", 3, 0, 0) == 0)
        let before = desk.info(), read = try file.read(limit: 10)
        #expect(read.data == old && read.isWritable)
        #expect(desk.info().st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec && desk.info().st_ino == before.st_ino)
        let written = try file.replace(old, with: new, temporary: temporary)
        #expect(desk.text() == "newer" && desk.names == ["filters.md"])
        #expect(desk.info().st_mode == before.st_mode && desk.info().st_gid == before.st_gid)
        #expect(getxattr(file.path, "user.label", nil, 0, 0, 0) == 3)
        #expect(desk.info().st_birthtimespec.tv_nsec == before.st_birthtimespec.tv_nsec)
        #expect(try file.read(limit: 10) == written && written.identity != read.identity)
    }

    @Test func `what another program wrote stays`() throws {
        let desk = try Desk(), file = try desk.put("theirs")
        defer { desk.cleanUp() }
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .changed)
        try desk.put("odd")
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .changed)
        #expect(desk.text() == "odd" && desk.names == ["filters.md"])
    }

    @Test(arguments: [true, false])
    func `also when it is written at the last moment`(knowsSwap: Bool) throws {
        let desk = try Desk()
        var file = try desk.put("old")
        defer { desk.cleanUp() }
        if !knowsSwap { file.disk.swap = { _, _, _ in errno = ENOTSUP; return -1 } }
        file.disk.willReplace = { _ = try? desk.put("theirs") }
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .changed)
        #expect(desk.text() == "theirs" && desk.names == ["filters.md"])
        // Or taken away.
        try desk.put("old")
        file.disk.willReplace = { try? FileManager.default.removeItem(at: desk.url("filters.md")) }
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .missing)
        #expect(desk.names.isEmpty)
    }

    @Test func `a disk that cannot exchange two files still gets the new version`() throws {
        let desk = try Desk()
        var file = try desk.put("old")
        defer { desk.cleanUp() }
        file.disk.swap = { _, _, _ in errno = ENOTSUP; return -1 }
        _ = try file.replace(old, with: new, temporary: temporary)
        #expect(desk.text() == "newer" && desk.names == ["filters.md"])
    }

    @Test func `a full disk, or one that cannot keep what the file has, leaves the file and nothing else`() throws {
        let desk = try Desk()
        var file = try desk.put("old")
        defer { desk.cleanUp() }
        file.disk.write = { handle, data in
            try handle.write(contentsOf: data.prefix(2))
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .noSpace)
        #expect(problem { () throws(UserFile.Problem) in
            var other = desk.file("other.md")
            other.disk = file.disk
            return try other.create(new)
        } == .noSpace)
        file = desk.file()
        file.disk.copyAttributes = { _, _ in false }
        // With the permissions that a new one of ours has, only the answer tells.
        chmod(file.path, 0o600)
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .failed)
        #expect(desk.text() == "old" && desk.names == ["filters.md"])
    }

    @Test func `a file that is only to read is not replaced`() throws {
        let desk = try Desk(), file = try desk.put("old")
        defer { desk.cleanUp() }
        chmod(file.path, 0o444)
        #expect(try !file.read(limit: 10).isWritable)
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .readOnly)
        chmod(file.path, 0o644)
        // The folder closed to changes.
        chmod(desk.folder, 0o500)
        #expect(try !file.read(limit: 10).isWritable)
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .readOnly)
        chmod(desk.folder, 0o700)
        // The other name would keep the old version.
        #expect(link(file.path, desk.url("other.md").path) == 0)
        #expect(try !file.read(limit: 10).isWritable)
        #expect(problem { () throws(UserFile.Problem) in try file.replace(old, with: new, temporary: temporary) } == .readOnly)
        #expect(desk.text() == "old" && desk.names == ["filters.md", "other.md"])
    }

    @Test func `what cannot be read says why`() throws {
        let desk = try Desk(), file = try desk.put("old")
        defer { desk.cleanUp() }
        #expect(problem { () throws(UserFile.Problem) in try file.read(limit: 2) } == .tooLarge)
        #expect(problem { () throws(UserFile.Problem) in try desk.file("none.md").read(limit: 10) } == .missing)
        chmod(file.path, 0)
        #expect(problem { () throws(UserFile.Problem) in try file.read(limit: 10) } == .denied)
        try FileManager.default.createDirectory(at: desk.url("folder.md"), withIntermediateDirectories: false)
        #expect(problem { () throws(UserFile.Problem) in try desk.file("folder.md").read(limit: 10) } == .missing)
        // Nobody writes in this one, and opening it must not wait for that.
        #expect(mkfifo(desk.url("pipe.md").path, 0o600) == 0)
        #expect(problem { () throws(UserFile.Problem) in try desk.file("pipe.md").read(limit: 10) } == .missing)
    }

    @Test func `a link is only followed when the person chose it`() throws {
        let desk = try Desk(), outside = try Desk()
        defer {
            desk.cleanUp()
            outside.cleanUp()
        }
        try outside.put("private")
        #expect(symlink(outside.url("filters.md").path, desk.url("link.md").path) == 0)
        #expect(symlink(outside.folder, desk.url("docs").path) == 0)
        #expect(problem { () throws(UserFile.Problem) in try desk.file("link.md").read(limit: 10) } == .missing)
        #expect(problem { () throws(UserFile.Problem) in
            try UserFile(in: desk.folder, "docs/filters.md").read(limit: 10)
        } == .missing)
        let chosen = try UserFile(following: desk.url("docs/filters.md").path)
        #expect(try chosen == outside.file() && chosen.read(limit: 10).data == Data("private".utf8))
    }

    @Test(arguments: ["", "../filters.md", "docs//filters.md", "docs/./filters.md", "docs/..", "/filters.md"])
    func `a path never leaves its folder`(path: String) throws {
        let desk = try Desk()
        defer { desk.cleanUp() }
        #expect(problem { () throws(UserFile.Problem) in try UserFile(in: desk.folder, path) } == .badName)
    }

    @Test(arguments: ["with space.md", "a\"b';$(x).md", "-dash.md", "two\nlines.md", "ação.md"])
    func `any name works, and goes from one to another`(name: String) throws {
        let desk = try Desk(), file = try desk.file(name)
        defer { desk.cleanUp() }
        let made = try file.create(old)
        #expect(try file.identity() == made.identity)
        let renamed = try file.renamed(to: "plain.md")
        #expect(try desk.names == ["plain.md"] && renamed.identity() == made.identity)
        _ = try renamed.renamed(to: name)
        #expect(desk.names == [name] && desk.text(name) == "old")
    }

    @Test(arguments: [true, false])
    func `nothing takes the name of another file`(knowsMove: Bool) throws {
        let desk = try Desk()
        var file = try desk.put("old")
        defer { desk.cleanUp() }
        if !knowsMove { file.disk.move = { _, _, _ in errno = ENOTSUP; return -1 } }
        try desk.put("theirs", in: "other.md")
        #expect(problem { () throws(UserFile.Problem) in try file.renamed(to: "other.md") } == .taken)
        #expect(problem { () throws(UserFile.Problem) in try file.create(new) } == .taken)
        #expect(desk.text() == "old" && desk.text("other.md") == "theirs" && desk.names.count == 2)
        var renamed = try file.renamed(to: "Filters.md")
        #expect(desk.names == ["Filters.md", "other.md"] && desk.text("Filters.md") == "old")
        renamed = UserFile(folder: desk.folder, name: "third.md")
        renamed.disk = file.disk
        _ = try renamed.create(new)
        #expect(desk.text("third.md") == "newer" && desk.names.count == 3)
    }

    @Test func `what another window left halfway goes only when nothing of it is lost`() throws {
        let desk = try Desk(), file = try desk.put("old")
        defer { desk.cleanUp() }
        #expect(file.leftover(temporary, limit: 10) { _ in true } == nil)
        try desk.put("theirs", in: temporary)
        #expect(file.leftover(temporary, limit: 10) { $0 == old }?.data == Data("theirs".utf8))
        #expect(file.leftover(temporary, limit: 5) { _ in true } == nil && desk.text(temporary) == "theirs")
        #expect(file.leftover(temporary, limit: 10) { $0 == Data("theirs".utf8) } == nil && desk.names == ["filters.md"])
        try desk.put("theirs", in: temporary)
        file.keepLeftover(temporary, as: ".other")
        #expect(desk.text(".other") == "theirs" && desk.text(temporary) == nil)
        try desk.put("more", in: temporary)
        file.keepLeftover(temporary, as: ".other")
        #expect(desk.text(".other") == "theirs" && desk.text(temporary) == "more")
    }
}
