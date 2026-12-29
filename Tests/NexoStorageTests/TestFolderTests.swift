import Foundation
@testable import NexoTestSupport
import Testing

@Suite struct TestFolderTests {
    @Test func `each folder is new, and inside the one of this run`() {
        let a = TestFolder.new(), b = TestFolder.new()
        #expect(a != b)
        #expect(a.deletingLastPathComponent().lastPathComponent == "nexo-tests-\(getpid())")
        #expect(!FileManager.default.fileExists(atPath: a.path))
    }

    @Test func `only what a killed run left is removed`() throws {
        let place = TestFolder.new("sweep"), files = FileManager.default
        // It exits at once, and nobody else has its number yet.
        let gone = Process()
        gone.executableURL = URL(filePath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let abandoned = "nexo-tests-\(gone.processIdentifier)"
        let others = ["nexo-old-1", "nexo-tests-", "nexo-tests-0\(gone.processIdentifier)", "nexo-tests-x", "nexo-tests-\(getpid())", "nexo-tests-1"]
        for name in others + [abandoned] {
            try files.createDirectory(at: place.appending(path: "\(name)/inside"), withIntermediateDirectories: true)
        }
        // As a test about permissions leaves it.
        chmod(place.appending(path: "\(abandoned)/inside").path, 0)
        chmod(place.appending(path: abandoned).path, 0o500)
        TestFolder.removeAbandoned(in: place)
        #expect(try Set(files.contentsOfDirectory(atPath: place.path)) == Set(others))
    }
}
