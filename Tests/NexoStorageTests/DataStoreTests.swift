import CryptoKit
import Foundation
@testable import NexoStorage
import NexoTestSupport
import Testing
import Synchronization

private let sampleChat = "service/chats/00000000-0000-4000-8000-000000000001/00000000-0000-4000-8000-000000000002"

private struct DataFixture {
    let base: URL
    /// In a folder of its own: whoever opens the data locks the folder above it, and another test would wait for that.
    init(base: URL = TestFolder.new().appending(path: "data", directoryHint: .isDirectory)) { self.base = base }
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

    // MARK: Accounts

    var accounts: PrivateFolder { folder.subfolder("service").subfolder("accounts") }

    /// As a CLI keeps it, in the folder that Nexo made for that account.
    func signIn(_ account: String) throws { try accounts.subfolder(account).write("auth.json", Data("signed in: \(account)".utf8)) }

    /// Every sign-in in the backups, wherever it is.
    var savedSignIns: [String] {
        let all = FileManager.default.enumerator(atPath: backups.path)?.compactMap { $0 as? String } ?? []
        return all.filter { $0.hasSuffix("auth.json") }
    }

    func isSignedIn(_ account: String) -> Bool {
        accounts.subfolder(account).read("auth.json", limit: 100) == .data(Data("signed in: \(account)".utf8))
    }

    /// Turns a point into one from before the accounts stayed out.
    func addAccounts(_ names: [String], to point: String) throws {
        let folder = PrivateFolder(backups).subfolder(point)
        guard case .data(let bytes) = folder.read("receipt.json", limit: 1 << 20),
              var receipt = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              var contents = receipt["contents"] as? [String: String] else { throw CocoaError(.fileReadCorruptFile) }
        contents["service/accounts/"] = ""
        for name in names {
            let saved = Data("signed in: \(name)".utf8)
            try folder.subfolder("data").subfolder("service").subfolder("accounts").subfolder(name).write("auth.json", saved)
            var digest = SHA256()
            digest.update(data: saved)
            contents["service/accounts/\(name)/"] = ""
            contents["service/accounts/\(name)/auth.json"] = Data(digest.finalize()).base64EncodedString()
        }
        receipt["contents"] = contents
        try folder.write("receipt.json", JSONSerialization.data(withJSONObject: receipt))
    }
}

@Suite struct DataStoreTests {
    @Test(arguments: [
        #"{"version":99}"#,
        #"{"version":1,"writtenBy":"0.10.0","minimumReader":"0.10.0"}"#,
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
        #expect(throws: DataStore.Problem.accessDenied) { try f.store(2).openWindow() }
        try #require(chmod(f.marker.path, 0o600) == 0)
        #expect(try Data(contentsOf: f.marker) == before)
        let other = f.base.appending(path: "other")
        try FileManager.default.moveItem(at: f.marker, to: other)
        try FileManager.default.createSymbolicLink(at: f.marker, withDestinationURL: other)
        #expect(throws: DataStore.Problem.unreadable) { try f.first.openService() }
        #expect(try Data(contentsOf: other) == before)
    }

    @Test(arguments: ["1.2", "1.2.0", "development"])
    func appVersions(_ version: String) throws {
        let f = DataFixture()
        let store = DataStore(base: f.base, appVersion: version)
        try store.openWindow().close()
        let marker = Data(#"{"version":1,"writtenBy":"1.2","minimumReader":"1.2.0"}"#.utf8)
        try f.folder.write(DataStore.marker, marker)
        try store.openWindow().close()
        #expect(try Data(contentsOf: f.marker) == marker)
        #expect(throws: DataStore.Problem.newer) { try f.first.openWindow() }
    }

    @Test func parentDirectory() throws {
        let parent = TestFolder.new()
        let f = DataFixture(base: parent.appending(path: "data"))
        try f.seed()
        try #require(chmod(parent.path, 0o500) == 0)
        defer { chmod(parent.path, 0o700) }
        try f.first.openWindow().close()
        try f.first.openService().close()
        #expect(PrivateFolder(parent).names() == ["data"])
        let fd = open(parent.path, O_RDONLY | O_DIRECTORY)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        var store = f.first
        store.openingTimeout = .zero
        #expect(throws: DataStore.Problem.unreadable) { try store.openWindow() }
    }

    @Test func aBusyFixtureDoesNotStopAnother() throws {
        let busy = DataFixture(), free = DataFixture()
        try busy.seed()
        let fd = open(busy.base.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        func launch(_ f: DataFixture) throws {
            var store = f.first
            store.openingTimeout = .zero
            try store.openWindow().close()
        }
        #expect(throws: DataStore.Problem.unreadable) { try launch(busy) }
        #expect(throws: Never.self) { try launch(free) }
    }

    @Test(arguments: [
        "workspaces.json", "workspaces.json.previous", "projects/a.json", "projects/a.json.previous",
        "service/terminals.json", "service/terminals.json.previous", "service/removals/a.json",
        "notes/00000000-0000-4000-8000-000000000001/a.json", "notes/00000000-0000-4000-8000-000000000001/a.json.previous",
        "drafts/00000000-0000-4000-8000-000000000001/a.json",
        "service/chat-settings.json", "service/chat-servers.json.previous", "\(sampleChat)/chat.json", "\(sampleChat)/draft.json",
        "\(sampleChat)/turns/a.json.previous",
    ], [true, false])
    func inspectHeaders(_ path: String, damagedMarker: Bool) throws {
        let f = DataFixture()
        try f.seed()
        if damagedMarker { try f.folder.write(DataStore.marker, Data([0xff])) }
        let file = f.base.appending(path: path)
        let version = path.hasPrefix("projects/") ? 6 : 2
        let newer = Data("{\"version\":\(version)}".utf8)
        try PrivateFolder(file.deletingLastPathComponent()).write(file.lastPathComponent, newer)
        let names = f.folder.names()
        #expect(throws: DataStore.Problem.newer) { try f.first.openWindow() }
        #expect(throws: DataStore.Problem.newer) { try f.first.openService() }
        #expect(f.folder.read(DataStore.marker, limit: 1) == (damagedMarker ? .data(Data([0xff])) : .missing))
        #expect(try Data(contentsOf: file) == newer)
        try #require(chmod(file.path, 0) == 0)
        defer { chmod(file.path, 0o600) }
        #expect(throws: DataStore.Problem.accessDenied) { try f.first.openWindow() }
        #expect(Set(names) == Set(f.folder.names()))
    }

    @Test(arguments: ["", "{", #"{"version":0}"#, #"{"version":1,"writtenBy":"0.2.0","minimumReader":"0.x.0"}"#])
    func markerRecovery(_ marker: String) throws {
        let f = DataFixture()
        try f.seed()
        let service = try f.first.openService()
        defer { try? service.close() }
        // The initial format needs no service replacement, with or without a readable marker.
        try FileManager.default.removeItem(at: f.marker)
        try f.first.openWindow().close()
        try f.folder.write(DataStore.marker, Data(marker.utf8))
        #expect(throws: DataStore.Problem.serviceRunning) { try f.store(2).openWindow() }
        try f.first.openWindow().close()
        let aside = try #require(f.folder.names().first { $0.hasSuffix(".corrupted") })
        #expect(f.folder.read(aside, limit: 256) == .data(Data(marker.utf8)))
        #expect(f.folder.read("workspaces.json", limit: 4) == .data(Data([0, 1, 2])))
        #expect(f.names.isEmpty)
    }

    @Test func recoveryWithUpgrade() throws {
        let f = DataFixture()
        try f.seed()
        let window = try f.first.openWindow()
        try Data([0xff]).write(to: f.marker)
        #expect(throws: DataStore.Problem.unreadable) { try f.store(2).openWindow() }
        #expect(f.names.isEmpty)
        try window.close()
        var store = f.store(2)
        store.disk.write = { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        #expect(throws: DataStore.Problem.noSpace) { try store.openWindow() }
        #expect(try Data(contentsOf: f.marker) == Data([0xff]))
        #expect(!f.folder.names().contains { $0.hasSuffix(".corrupted") })
        try f.store(2).openService().close()
        let name = try #require(f.names.first)
        let saved = PrivateFolder(f.backups).subfolder(name).subfolder("data")
        #expect(saved.read(DataStore.marker, limit: 1) == .data(Data([0xff])))
        #expect(throws: DataStore.Problem.newer) { try f.first.openWindow() }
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

    @Test func captureStartsUnderBothLocks() throws {
        let f = DataFixture(), count = Mutex(0)
        try f.seed()
        let capture: @Sendable () -> Void = { count.withLock { $0 += 1 } }
        let service = try f.first.openService()
        let window = try f.first.openWindow(willCapture: capture)
        #expect(throws: DataStore.Problem.serviceRunning) { try f.store(2).openWindow(willCapture: capture) }
        try service.close()
        #expect(throws: DataStore.Problem.unreadable) { try f.store(2).openWindow(willCapture: capture) }
        #expect(count.withLock { $0 } == 0)
        try window.close()
        try f.store(2).openWindow(willCapture: capture).close()
        #expect(count.withLock { $0 } == 1)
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
        let current = try #require(f.names.first { $0 != name })
        let kept = PrivateFolder(f.backups).subfolder(current).subfolder("data")
        #expect(kept.read("workspaces.json", limit: 10) == .data(Data([5])))
        #expect(kept.read("extra", limit: 1) == .data(Data()))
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
        let other = f.base.appending(path: "other")
        let pipe = f.base.appending(path: "projects/pending")
        let target = "../missing"
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target)
        try FileManager.default.linkItem(at: f.base.appending(path: "workspaces.json"), to: other)
        try #require(mkfifo(pipe.path, 0o600) == 0)
        try f.store(2).openWindow().close()
        let name = try #require(f.names.first)
        let data = f.backups.appending(path: name + "/data")
        let savedLink = data.appending(path: "projects/link")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: savedLink.path) == target)
        #expect(!FileManager.default.fileExists(atPath: data.appending(path: "projects/pending").path))
        try Data([4]).write(to: other)
        #expect(try Data(contentsOf: data.appending(path: "other")) == Data([0, 1, 2]))
        try f.store(2).restore(name)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target)
        #expect(try Data(contentsOf: other) == Data([0, 1, 2]))
        try FileManager.default.removeItem(at: savedLink)
        try FileManager.default.createSymbolicLink(atPath: savedLink.path, withDestinationPath: "changed")
        #expect(throws: DataStore.Problem.other) { try f.first.restore(name) }
    }

    @Test func finderMetadata() throws {
        let f = DataFixture()
        try f.seed()
        try f.folder.write(".DS_Store", Data([42]))
        try f.store(2).openWindow().close()
        let name = try #require(f.names.first)
        let point = PrivateFolder(f.backups).subfolder(name)
        #expect(point.subfolder("data").read(".DS_Store", limit: 5) == .missing)
        try point.write(".DS_Store", Data())
        try point.subfolder("data").subfolder("projects").write(".DS_Store", Data())
        try f.store(2).restore(name)
        #expect(f.folder.read(".DS_Store", limit: 5) == .missing)
    }

    @Test func preserveCurrentSet() throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        let name = try #require(f.names.first)
        try f.store(3).openWindow().close()
        let before = try Data(contentsOf: f.marker)
        var store = f.store(3)
        store.disk.write = { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        #expect(throws: DataStore.Problem.noSpace) { try store.restore(name) }
        #expect(try Data(contentsOf: f.marker) == before)
        #expect(f.names.count == 2)
        try f.store(3).restore(name)
        #expect(f.names.count == 3)
        #expect(!FileManager.default.fileExists(atPath: f.marker.path))
    }

    @Test(arguments: [true, false])
    func restoreStageIdentity(swapped: Bool) throws {
        let f = DataFixture()
        try f.seed()
        var store = f.store(2)
        try store.openWindow().close()
        let name = try #require(f.names.first)
        try f.folder.write("current", Data([9]))
        let swap = store.disk.swap
        store.disk.swap = { from, to in
            if swapped, swap(from, to) != 0 { return -1 }
            errno = EIO
            return -1
        }
        #expect(throws: DataStore.Problem.other) { try store.restore(name) }
        let backups = PrivateFolder(f.backups)
        let stages = backups.names().filter { $0.hasPrefix(".restore-") }
        #expect(stages.count == (swapped ? 1 : 0))
        let previous = try swapped ? backups.subfolder(#require(stages.first)) : f.folder
        #expect(previous.read("current", limit: 1) == .data(Data([9])))
    }

    @Test(arguments: [true, false])
    func restoreWithoutCurrentSet(folderAppears: Bool) throws {
        let f = DataFixture()
        try f.seed()
        var store = f.store(2)
        try store.openWindow().close()
        let name = try #require(f.names.first)
        try FileManager.default.removeItem(at: f.base)
        if folderAppears {
            store.disk.write = { file, bytes in
                try f.folder.prepare()
                try file.write(contentsOf: bytes)
            }
            #expect(throws: DataStore.Problem.self) { try store.restore(name) }
            #expect(f.folder.readNames() == [])
        } else {
            try store.restore(name)
            #expect(f.folder.read("workspaces.json", limit: 3) == .data(Data([0, 1, 2])))
            #expect(f.folder.subfolder("service").subfolder("text").read("a.txt", limit: 4) == .data(Data("demo".utf8)))
        }
        #expect(PrivateFolder(f.backups).names() == [name])
    }

    @Test func signInsStayOutOfTheBackups() throws {
        let f = DataFixture()
        try f.seed()
        try f.signIn("one")
        try f.store(2).openWindow().close()
        #expect(f.savedSignIns.isEmpty)
        let name = try #require(f.names.first)
        // The person removed one account and added another since then.
        try #require(f.accounts.removeSubfolder("one"))
        try f.signIn("two")
        try f.folder.write("workspaces.json", Data([5]))
        try f.store(2).restore(name)
        #expect(f.folder.read("workspaces.json", limit: 3) == .data(Data([0, 1, 2])))
        #expect(f.isSignedIn("two") && !f.isSignedIn("one"))
        #expect(f.savedSignIns.isEmpty)
        // Signing in changes nothing in the point that is already there.
        #expect(f.names.count == 2)
    }

    @Test func aPointThatHasSignInsDoesNotBringThemBack() throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        let name = try #require(f.names.first)
        try f.addAccounts(["one", "two"], to: name)
        try f.signIn("two")
        try f.signIn("three")
        try f.store(2).restore(name)
        #expect(f.folder.subfolder("service").subfolder("text").read("a.txt", limit: 4) == .data(Data("demo".utf8)))
        #expect(!f.isSignedIn("one") && f.isSignedIn("two") && f.isSignedIn("three"))
        #expect(f.savedSignIns.allSatisfy { $0.hasPrefix(name + "/") })
        // What is in it still has to be what was saved.
        try Data("other".utf8).write(to: f.backups.appending(path: name + "/data/service/accounts/one/auth.json"))
        #expect(throws: DataStore.Problem.other) { try f.store(2).restore(name) }
        #expect(f.isSignedIn("two") && f.isSignedIn("three"))
    }

    @Test func aPointWithoutTheServiceKeepsTheSignIns() throws {
        let f = DataFixture()
        try f.folder.write("workspaces.json", Data([0, 1, 2]))
        try f.store(2).openWindow().close()
        let name = try #require(f.names.first)
        try f.signIn("one")
        try f.store(2).restore(name)
        #expect(f.isSignedIn("one") && f.savedSignIns.isEmpty)
    }

    /// A swap that fails, one that the disk only says that failed, and a copy without room.
    @Test(arguments: 0...2) func aRestoreThatFailsLeavesTheSignInsInPlace(_ kind: Int) throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        let name = try #require(f.names.first)
        try f.signIn("one")
        try f.signIn("two")
        var store = f.store(2)
        let swap = store.disk.swap
        switch kind {
        case 0: store.disk.swap = { _, _ in errno = EIO; return -1 }
        case 1: store.disk.swap = { _ = swap($0, $1); errno = EIO; return -1 }
        default: store.disk.write = { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        }
        #expect(throws: DataStore.Problem.self) { try store.restore(name) }
        #expect(f.isSignedIn("one") && f.isSignedIn("two"))
        #expect(f.savedSignIns.isEmpty)
    }

    @Test func whatAnInterruptedRestoreHeldNeverTakesThePlaceOfAnother() throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        try f.signIn("one")
        let stuck = PrivateFolder(f.backups).subfolder(".restore-\(UUID().uuidString)").subfolder("service").subfolder("accounts")
        for name in ["one", "two"] { try stuck.subfolder(name).write("auth.json", Data("signed in: \(name)".utf8)) }
        try stuck.subfolder("one").write("auth.json", Data("older".utf8))
        try f.store(2).openService().close()
        #expect(f.isSignedIn("one") && f.isSignedIn("two"))
        #expect(stuck.names() == ["one"])
    }

    /// The accounts did not come back at first, and the service made new folders for them.
    @Test func aSignInComesBackToAFolderThatIsStillEmpty() throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        let stuck = PrivateFolder(f.backups).subfolder(".restore-\(UUID().uuidString)").subfolder("service").subfolder("accounts")
        for name in ["one", "two", "three"] {
            try stuck.subfolder(name).write("auth.json", Data("signed in: \(name)".utf8))
        }
        try f.accounts.subfolder("one").prepare()
        let outside = TestFolder.new()
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let accounts = f.base.appending(path: "service/accounts")
        try FileManager.default.createSymbolicLink(at: accounts.appending(path: "two"), withDestinationURL: outside)
        try f.accounts.subfolder("three").write("other.json", Data("newer".utf8))
        try f.store(2).openService().close()
        #expect(f.isSignedIn("one"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: accounts.appending(path: "two").path) == outside.path)
        #expect(f.accounts.subfolder("three").names() == ["other.json"])
        #expect(Set(stuck.names()) == ["two", "three"])
    }

    @Test func retentionAcrossClockChanges() throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        try f.store(3).openWindow().close()
        var latest = f.store(4)
        latest.disk.now = { Date(timeIntervalSince1970: 1) }
        try latest.openWindow().close()
        #expect(f.names.count == 2)
        #expect(f.names.contains { $0.hasPrefix("0.3.0-v3-") })
    }

    @Test func durablePoint() throws {
        let f = DataFixture()
        try f.seed()
        let calls = Mutex(0)
        var store = f.store(2)
        store.disk.fullSync = { _ in
            calls.withLock { $0 += 1 }
            errno = EIO
            return -1
        }
        #expect(throws: DataStore.Problem.other) { try store.openWindow() }
        #expect(calls.withLock { $0 } == 1)
        #expect(!FileManager.default.fileExists(atPath: f.marker.path))
        try f.store(2).openWindow().close()
        #expect(f.names.count == 1)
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

    @Test(arguments: [ENOSPC, EDQUOT])
    func initialMarkerSpace(_ code: Int32) throws {
        let f = DataFixture()
        try f.seed()
        let names = Set(f.folder.names())
        var store = f.first
        store.disk.write = { file, bytes in
            try file.write(contentsOf: bytes.prefix(1))
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        #expect(throws: DataStore.Problem.openingNoSpace) { try store.openWindow() }
        #expect(Set(f.folder.names()) == names)
        try f.first.openWindow().close()
        #expect(FileManager.default.fileExists(atPath: f.marker.path))
    }

    @Test func markerCommit() throws {
        let f = DataFixture()
        try f.seed()
        try f.signIn("one")
        try f.first.openWindow().close()
        let before = try Data(contentsOf: f.marker)
        var store = f.store(2)
        store.disk.rename = { from, to in
            if to.hasSuffix(DataStore.marker) { errno = ENOSPC; return -1 }
            return Darwin.rename(from, to)
        }
        #expect(throws: DataStore.Problem.openingNoSpace) { try store.openWindow() }
        #expect(try Data(contentsOf: f.marker) == before)
        #expect(f.folder.read("workspaces.json", limit: 5) == .data(Data([0, 1, 2])))
        let published = try #require(f.names.first)
        try f.folder.write(".\(UUID()).tmp", Data([1]))
        try f.store(2).openWindow().close()
        #expect(f.names == [published])
        #expect(throws: DataStore.Problem.newer) { try f.first.openService() }
    }
}

/// Only this suite uses these environment keys to pass a fixture to the child process.
@Suite(.serialized) struct DataProcessTests {
    @Test func captureAndRestore() async throws {
        let f = DataFixture()
        try f.seed()
        setenv("NEXO_TEST_DATA_SET", f.base.path, 1)
        defer { unsetenv("NEXO_TEST_DATA_SET") }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let path = try #require(ProcessInfo.processInfo.environment["NEXO_TEST_DATA_SET"])
            var store = DataFixture(base: URL(filePath: path)).store(2)
            store.disk.write = { file, bytes in
                try file.write(contentsOf: bytes.prefix(1))
                kill(getpid(), SIGKILL)
            }
            try store.openWindow().close()
        }
        let backups = PrivateFolder(f.backups)
        let partial = try #require(backups.names().first { $0.hasPrefix(".capture-") })
        #expect(f.names.isEmpty && !FileManager.default.fileExists(atPath: f.marker.path))
        try f.store(2).openWindow().close()
        #expect(!backups.names().contains(partial))
        let point = try #require(f.names.first)
        try f.folder.write("extra", Data([9]))
        setenv("NEXO_TEST_RESTORE_POINT", point, 1)
        defer { unsetenv("NEXO_TEST_RESTORE_POINT") }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let env = ProcessInfo.processInfo.environment
            let path = try #require(env["NEXO_TEST_DATA_SET"])
            var store = DataFixture(base: URL(filePath: path)).store(2)
            store.disk.swap = { from, to in
                let result = renamex_np(from, to, UInt32(RENAME_SWAP))
                if result == 0 { kill(getpid(), SIGKILL) }
                return result
            }
            try store.restore(try #require(env["NEXO_TEST_RESTORE_POINT"]))
        }
        #expect(f.folder.read("extra", limit: 1) == .missing)
        let stage = try #require(backups.names().first { $0.hasPrefix(".restore-") })
        try f.store(2).openWindow().close()
        #expect(backups.subfolder(stage).read("extra", limit: 1) == .data(Data([9])))
    }

    /// The process ends right before the swap, or right after it.
    @Test(arguments: [false, true]) func aRestoreThatIsKilledReturnsTheSignIns(swapped: Bool) async throws {
        let f = DataFixture()
        try f.seed()
        try f.store(2).openWindow().close()
        try f.signIn("one")
        try f.signIn("two")
        setenv("NEXO_TEST_DATA_SET", f.base.path, 1)
        setenv("NEXO_TEST_RESTORE_POINT", try #require(f.names.first), 1)
        setenv("NEXO_TEST_SWAPPED", swapped ? "1" : "0", 1)
        defer { for name in ["NEXO_TEST_DATA_SET", "NEXO_TEST_RESTORE_POINT", "NEXO_TEST_SWAPPED"] { unsetenv(name) } }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            let env = ProcessInfo.processInfo.environment
            var store = DataFixture(base: URL(filePath: try #require(env["NEXO_TEST_DATA_SET"]))).store(2)
            let isAfter = env["NEXO_TEST_SWAPPED"] == "1"
            store.disk.swap = { from, to in
                if isAfter { _ = renamex_np(from, to, UInt32(RENAME_SWAP)) }
                kill(getpid(), SIGKILL)
                return -1
            }
            try store.restore(try #require(env["NEXO_TEST_RESTORE_POINT"]))
        }
        // The service is the one that uses them.
        try f.store(2).openService().close()
        #expect(f.isSignedIn("one") && f.isSignedIn("two"))
        #expect(f.savedSignIns.isEmpty)
        let stages = PrivateFolder(f.backups).names().filter { $0.hasPrefix(".restore-") }
        #expect(stages.count == 1)
    }

    /// The process ends after the folder of the account lost its name, and before what is in it was deleted.
    @Test func aRemovalThatIsKilledIsFinishedLater() async throws {
        let f = DataFixture()
        try f.seed()
        try PrivateFolder(f.backups).prepare()
        let held = PrivateFolder(f.backups).subfolder(".restore-\(UUID().uuidString)").subfolder("service").subfolder("accounts")
        for name in ["one", "two"] { try held.subfolder(name).write("auth.json", Data("signed in: \(name)".utf8)) }
        setenv("NEXO_TEST_DATA_SET", f.base.path, 1)
        defer { unsetenv("NEXO_TEST_DATA_SET") }
        await #expect(processExitsWith: .signal(SIGKILL)) {
            var disk = PrivateFolder.Disk()
            disk.rename = { from, to in
                _ = Darwin.rename(from, to)
                kill(getpid(), SIGKILL)
                return -1
            }
            let path = try #require(ProcessInfo.processInfo.environment["NEXO_TEST_DATA_SET"])
            _ = RestorePoints(base: URL(filePath: path), disk: disk).removeAccount("one")
        }
        #expect(held.names().contains { $0.hasPrefix(".removed-") } && !held.names().contains("one"))
        #expect(f.savedSignIns.count == 2)
        #expect(RestorePoints(base: f.base, disk: .init()).removeAccount("one"))
        #expect(held.names() == ["two"])
        #expect(f.savedSignIns.count == 1)
    }
}
