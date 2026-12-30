import Foundation
@testable import NexoStorage
import NexoTestSupport
import Synchronization
import Testing

@Suite struct FileWatchTests {
    private final class Count: Sendable {
        private let count = Mutex(0)
        var value: Int { count.withLock { $0 } }
        func add() { count.withLock { $0 += 1 } }

        func grows(past before: Int = 0) async -> Bool {
            for _ in 0..<2000 {
                if value > before { return true }
                try? await Task.sleep(for: .milliseconds(5))
            }
            return false
        }
    }

    private func folder() throws -> String {
        let made = TestFolder.new("watch")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        return try UserFile.real(made.path)
    }

    @Test func `tells of what is written, of another file in its place, and of one that goes and comes back`() async throws {
        let file = UserFile(folder: try folder(), name: "filters.md"), url = URL(filePath: file.path)
        defer { try? FileManager.default.removeItem(atPath: file.folder) }
        _ = try file.create(Data("a".utf8))
        let changes: [() throws -> Void] = [
            {
                let handle = try FileHandle(forWritingTo: url)
                try handle.write(contentsOf: Data("b".utf8))
                try handle.close()
            },
            { try Data("c".utf8).write(to: url, options: .atomic) },
            { try FileManager.default.removeItem(at: url) },
            { try Data("d".utf8).write(to: url) },
        ]
        for change in changes {
            let count = Count(), watch = FileWatch(file) { count.add() }
            #expect(watch != nil)
            try change()
            #expect(await count.grows())
            withExtendedLifetime(watch) {}
        }
    }

    @Test func `with nobody touching the file nothing happens, and it ends with who asked for it`() async throws {
        let file = UserFile(folder: try folder(), name: "filters.md"), count = Count()
        defer { try? FileManager.default.removeItem(atPath: file.folder) }
        _ = try file.create(Data("a".utf8))
        var watch = FileWatch(file) { count.add() }
        _ = try file.read(limit: 10)
        #expect(watch != nil && count.value == 0)
        watch = nil
        // One that is still watching knows when the change came.
        let other = Count(), later = FileWatch(file) { other.add() }
        try FileManager.default.removeItem(atPath: file.path)
        #expect(await other.grows() && count.value == 0)
        withExtendedLifetime(later) {}
    }

    @Test func `without the folder it tells when it may be back, from the nearest one that is there`() async throws {
        let root = try folder(), file = UserFile(folder: root + "/docs/deep", name: "filters.md"), manager = FileManager.default
        defer { try? manager.removeItem(atPath: root) }
        for missing in ["/docs", "/docs/deep"] {
            let count = Count(), watch = FileWatch(file) { count.add() }
            #expect(watch != nil && count.value == 0)
            try manager.createDirectory(atPath: root + missing, withIntermediateDirectories: false)
            #expect(await count.grows())
            withExtendedLifetime(watch) {}
        }
        let count = Count(), watch = FileWatch(file) { count.add() }
        try Data("a".utf8).write(to: URL(filePath: file.path))
        #expect(await count.grows())
        withExtendedLifetime(watch) {}
    }
}
