import Foundation
@testable import NexoStorage
import NexoTestSupport
import Testing

private struct DataFixture {
    let base = TestFolder.new()
    var folder: PrivateFolder { PrivateFolder(base) }
    var marker: URL { base.appending(path: DataStore.marker) }
    var backups: URL { RestorePoints(base: base, disk: .init()).root }
    var names: [String] { PrivateFolder(backups).names().filter { !$0.hasPrefix(".") } }
    var first: DataStore { store(1) }

    func store(_ format: Int) -> DataStore {
        DataStore(base: base, appVersion: "0.\(format).0", format: format, minimumReader: "0.\(format).0")
    }

    func seed() throws {
        try folder.write("workspaces.json", Data([0, 1, 2]))
        try folder.subfolder("service").subfolder("text").write("a.txt", Data("demo".utf8))
        try folder.subfolder("projects").write("a.json.previous", Data([0xff]))
    }
}

@Suite struct DataStoreTests {
    @Test(arguments: [
        #"{"version":99}"#,
        #"{"version":1,"writtenBy":"0.10.0","minimumReader":"0.10.0"}"#,
        #"{"version":1,"writtenBy":"0.2.0","minimumReader":"0.x.0"}"#,
        #"{"version":0}"#, "{", "",
    ])
    func versionBoundary(marker: String) throws {
        let f = DataFixture()
        try f.seed()
        try f.folder.write(DataStore.marker, Data(marker.utf8))
        let files = [f.base, f.marker, f.base.appending(path: "workspaces.json"), f.base.appending(path: "service")]
        func dates() throws -> [Date?] { try files.map { try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate } }
        let before = try dates()
        #expect(throws: DataStore.Problem.self) { try f.first.openWindow() }
        #expect(throws: DataStore.Problem.self) { try f.first.openService() }
        #expect(try dates() == before)
        #expect(try Data(contentsOf: f.marker) == Data(marker.utf8))
        #expect(f.folder.read("workspaces.json", limit: 5) == .data(Data([0, 1, 2])))
        #expect(f.folder.subfolder("service").names() == ["text"])
        #expect(f.names.isEmpty)
    }

    @Test func protectedMarker() throws {
        let f = DataFixture()
        try f.seed()
        try f.first.openWindow().close()
        let before = try Data(contentsOf: f.marker)
        try #require(chmod(f.marker.path, 0) == 0)
        #expect(throws: DataStore.Problem.unreadable) { try f.store(2).openWindow() }
        try #require(chmod(f.marker.path, 0o600) == 0)
        #expect(try Data(contentsOf: f.marker) == before)
        let other = f.base.appending(path: "other")
        try FileManager.default.moveItem(at: f.marker, to: other)
        try FileManager.default.createSymbolicLink(at: f.marker, withDestinationURL: other)
        #expect(throws: DataStore.Problem.unreadable) { try f.first.openService() }
        #expect(try Data(contentsOf: other) == before)
    }

    @Test func firstOpen() throws {
        for kind in 0...2 {
            let f = DataFixture()
            if kind == 1 { try f.folder.prepare() }
            if kind == 2 { try f.seed() }
            let store = kind == 2 ? f.first : f.store(2)
            try store.openWindow().close()
            try store.openService().close()
            #expect(!FileManager.default.fileExists(atPath: f.backups.path))
            #expect(FileManager.default.fileExists(atPath: f.marker.path))
        }
    }

    @Test func serviceAndWindowLocks() throws {
        let f = DataFixture()
        try f.seed()
        let service = try f.first.openService()
        let before = try Data(contentsOf: f.marker)
        #expect(throws: DataStore.Problem.serviceRunning) { try f.store(2).openWindow() }
        #expect(throws: DataStore.Problem.serviceRunning) { try f.store(2).openService() }
        let window = try f.first.openWindow()
        try service.close()
        #expect(throws: DataStore.Problem.self) { try f.store(2).openService() }
        #expect(try Data(contentsOf: f.marker) == before)
        #expect(f.names.isEmpty)
        try window.close()
        try f.store(2).openService().close()
        #expect(f.names.count == 1)
        #expect(throws: DataStore.Problem.newer) { try f.first.openWindow() }
    }

    @Test func concurrentLaunch() async throws {
        let f = DataFixture()
        try f.seed()
        let store = f.store(2)
        async let one = Task.detached { try store.openWindow() }.value
        async let two = Task.detached { try store.openWindow() }.value
        async let three = Task.detached { try store.openService() }.value
        let handles = try await [one, two, three]
        for handle in handles { try handle.close() }
        #expect(f.names.count == 1)
    }

    @Test func restorePoint() throws {
        let f = DataFixture()
        try f.seed()
        let original = ["workspaces.json", "projects/a.json.previous", "service/text/a.txt"]
        let bytes = try original.map { try Data(contentsOf: f.base.appending(path: $0)) }
        try f.store(2).openWindow().close()
        let name = try #require(f.names.first)
        #expect(name.hasPrefix("0.1.0-v1-"))
        let point = f.backups.appending(path: name)
        #if os(macOS)
        #expect(getxattr(f.backups.path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, 0) > 0)
        #endif
        let paths = try #require(FileManager.default.enumerator(at: point, includingPropertiesForKeys: nil))
        for case let url as URL in paths {
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            #expect(info.st_mode & 0o7777 == (info.st_mode & S_IFMT == S_IFDIR ? 0o700 : 0o600))
        }
        try f.folder.write("workspaces.json", Data([5]))
        try f.folder.write("extra", Data())
        try f.store(2).restore(name)
        #expect(try original.map { try Data(contentsOf: f.base.appending(path: $0)) } == bytes)
        #expect(Set(f.folder.names()) == ["service", "projects", "workspaces.json"])
        try f.folder.write("extra", Data())
        try Data([6]).write(to: point.appending(path: "data/workspaces.json"))
        #expect(throws: DataStore.Problem.self) { try f.store(2).restore(name) }
        #expect(f.folder.names().contains("extra"))
    }

    @Test func retention() throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        let first = try #require(f.names.first)
        let foreign = f.backups.appending(path: first + "-other")
        try FileManager.default.copyItem(at: f.backups.appending(path: first), to: foreign)
        let partial = PrivateFolder(f.backups).subfolder(".unfinished")
        try partial.write("extra", Data())
        for format in 3...4 { try f.store(format).openWindow().close() }
        #expect(!f.names.contains(first))
        #expect(f.names.contains(foreign.lastPathComponent))
        #expect(f.names.count == 3)
        #expect(partial.names() == ["extra"])
    }

    @Test func linkedData() throws {
        let f = DataFixture()
        try f.seed()
        let link = f.base.appending(path: "projects/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f.base)
        #expect(throws: DataStore.Problem.self) { try f.store(2).openWindow() }
        #expect(!FileManager.default.fileExists(atPath: f.marker.path))
        #expect(f.names.isEmpty)
    }

    @Test(arguments: [ENOSPC, EACCES, EIO])
    func copyWrite(code: Int32) throws {
        let f = DataFixture()
        try f.seed()
        var store = f.store(2)
        store.disk.write = { file, data in
            try file.write(contentsOf: data.prefix(1))
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        #expect(throws: DataStore.Problem.system(code)) { try store.openWindow() }
        #expect(!FileManager.default.fileExists(atPath: f.marker.path))
        #expect(f.names.isEmpty)
        #expect(f.folder.read("workspaces.json", limit: 5) == .data(Data([0, 1, 2])))
    }

    @Test func checkedCopy() throws {
        let f = DataFixture()
        try f.seed()
        var store = f.store(2)
        store.disk.write = { file, data in try file.write(contentsOf: data.count <= 5 ? Data([42]) : data) }
        #expect(throws: DataStore.Problem.self) { try store.openService() }
        #expect(f.names.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: f.marker.path))
    }

    @Test func markerCommit() throws {
        let f = DataFixture()
        try f.seed()
        try f.first.openWindow().close()
        let before = try Data(contentsOf: f.marker)
        var store = f.store(2)
        store.disk.rename = { from, to in
            if to.hasSuffix(DataStore.marker) { errno = ENOSPC; return -1 }
            return Darwin.rename(from, to)
        }
        #expect(throws: DataStore.Problem.noSpace) { try store.openWindow() }
        #expect(try Data(contentsOf: f.marker) == before)
        #expect(f.folder.read("workspaces.json", limit: 5) == .data(Data([0, 1, 2])))
        let published = try #require(f.names.first)
        try f.folder.write(".\(UUID()).tmp", Data([1]))
        try f.store(2).openWindow().close()
        #expect(f.names == [published])
        #expect(throws: DataStore.Problem.newer) { try f.first.openService() }
    }
}
