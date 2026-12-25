import Foundation
import Testing

@Suite("Boundaries between modules")
struct BoundaryTests {
    private static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let violations = [
        ("Sources/NexoService", "import AppKit"),
        ("Sources/NexoStorage", "import AppKit"),
        ("Sources/NexoCanvas", "@preconcurrency import SwiftUI"),
        ("Sources/NexoService", "import SwiftTerm"),
        ("Sources/NexoService", "let port = socket(AF_INET, SOCK_STREAM, 0)"),
        ("Sources/NexoService", "let option = \"--force\""),
        ("Sources/NexoUI", "let red = \"#FF0000\""),
        ("Sources/NexoUI", "let font = NSFont.systemFont(ofSize: 12)"),
        ("Sources/NexoUI", "label.textColor = .systemBlue"),
        ("Sources/NexoUI", "label.textColor = active ? .labelColor : .secondaryLabelColor"),
        ("Sources/NexoUI", "let color: NSColor = .red"),
        ("Sources/NexoUI", "fill(.white.withAlphaComponent(half))"),
        ("Sources/NexoUI", "label.textColor = .init(white: 1, alpha: 1)"),
        ("Sources/NexoUI", "label.font = .menuFont(ofSize: 13)"),
        ("Sources/NexoUI", "label.font = .labelFont(ofSize: size)"),
        ("Sources/NexoUI", "label.font = .preferredFont(forTextStyle: .body)"),
        ("Sources/NexoUI", "label.font = .init(name: name, size: size)"),
        ("Sources/NexoUI", "let line = CGRect(x: 0, y: top, width: bounds.width, height: 1)"),
        ("Sources/NexoUI", "let inner = bounds.insetBy(dx: 0.5, dy: 0.5)"),
        ("Sources/NexoUI", "let threshold: CGFloat = 4"),
        ("Sources/NexoUI", "let right = bounds.width - 1"),
        ("Sources/NexoUI", "let drop = size / 3"),
        ("Sources/NexoUI", "import SwiftUI; let tint = Color(white: half)"),
    ]

    private func copy(_ names: [String]) throws -> URL {
        let fileManager = FileManager.default
        let destination = fileManager.temporaryDirectory.appending(path: "nexo-boundaries-\(UUID().uuidString)")
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in names {
            try fileManager.copyItem(at: Self.root.appending(path: name), to: destination.appending(path: name))
        }
        return destination
    }

    /// Waits outside the threads the async tests share: blocking those delays every other test, and some have a deadline.
    private func run(_ folder: URL) async throws -> (code: Int32, output: String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(with: Result { try Self.runBlocking(folder) }) }
        }
    }

    private static func runBlocking(_ folder: URL) throws -> (code: Int32, output: String) {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [folder.appending(path: "scripts/check-boundaries.sh").path(percentEncoded: false)]
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    @Test("an intact copy passes")
    func intact() async throws {
        let folder = try copy(["Sources", "scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await run(folder)
        #expect(result.code == 0, "\(result.output)")
    }

    /// One run for all of them, each in its own file: the script starts many processes, and one run per line slows the other tests.
    @Test("every violation is reported, and nothing else")
    func violations() async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        var expected: Set<String> = []
        for (index, violation) in Self.violations.enumerated() {
            try FileManager.default.createDirectory(at: folder.appending(path: violation.0), withIntermediateDirectories: true)
            let file = "\(violation.0)/Violation\(index + 1).swift"
            try "// header\n\(violation.1)\n".write(to: folder.appending(path: file), atomically: true, encoding: .utf8)
            expected.insert("\(file):2")
        }

        let result = try await run(folder)
        #expect(result.code != 0)
        let reported = Set(result.output.split(separator: "\n").map { $0.split(separator: ":").prefix(2).joined(separator: ":") })
        #expect(reported == expected, "\(result.output)")
        for (_, line) in Self.violations {
            #expect(!result.output.contains(line))
        }
    }

    @Test("a single violation fails the check")
    func singleViolation() async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let module = folder.appending(path: "Sources/NexoService")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try "// header\nimport AppKit\n".write(to: module.appending(path: "Violation.swift"), atomically: true, encoding: .utf8)
        let result = try await run(folder)
        #expect(result.code != 0)
        #expect(result.output.contains("Sources/NexoService/Violation.swift:2:"), "\(result.output)")
    }

    @Test("a file that cannot be read fails the check")
    func unreadable() async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let module = folder.appending(path: "Sources/NexoService")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: module.appending(path: "Missing.swift"), withDestinationURL: folder.appending(path: "nowhere.swift")
        )
        let result = try await run(folder)
        #expect(result.code != 0, "\(result.output)")
    }
}
