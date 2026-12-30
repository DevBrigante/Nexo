#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
@testable import NexoHandoff

/// As the service gives them: open, without waiting for a pipe.
func opened(_ file: URL) throws -> FileHandle {
    let descriptor = open(file.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
    return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
}

extension HandoffSource.Kind {
    static func claude(file: URL, until: Int64? = nil) -> Self { .claude(open: { try opened(file) }, until: until) }
    static func antigravity(file: URL, until: Int64? = nil) -> Self { .antigravity(open: { try opened(file) }, until: until) }
}

extension ConversationReader {
    static func claude(
        _ file: URL, limits: HandoffLimits = .standard, expectedUID: uid_t = geteuid()
    ) throws(ConversationFailure) -> Conversation {
        try claude(OpenedRegularFile({ try opened(file) }, expectedUID: expectedUID), limits: limits)
    }

    static func antigravity(
        _ file: URL, speechBudget: Int = HandoffLimits.standard.maxPackageBytes, expectedUID: uid_t = geteuid()
    ) throws(ConversationFailure) -> Conversation {
        try antigravity(OpenedRegularFile({ try opened(file) }, expectedUID: expectedUID), speechBudget: speechBudget)
    }
}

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

    func createFIFO(_ name: String) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let rc = mkfifo(url.path, 0o600)
        precondition(rc == 0, "Failed to create FIFO for test")
        return url
    }
}
