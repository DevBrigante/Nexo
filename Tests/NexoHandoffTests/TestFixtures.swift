#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

struct TempFixture {
    let directory: URL

    init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nexo-handoff-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.directory = base
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }

    func writeFile(_ name: String, content: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(content.utf8).write(to: url)
        return url
    }

    func writeJSONLines(_ name: String, lines: [String], trailingNewline: Bool = true) throws -> URL {
        var content = lines.joined(separator: "\n")
        if trailingNewline {
            content.append("\n")
        }
        return try writeFile(name, content: content)
    }

    func createSymlink(_ name: String, to target: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        return url
    }

    func createSparseFile(_ name: String, size: Int) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        precondition(fd >= 0, "Failed to create sparse test file")
        defer { close(fd) }
        let status = ftruncate(fd, off_t(size))
        precondition(status == 0, "Failed to size sparse test file")
        return url
    }
}
