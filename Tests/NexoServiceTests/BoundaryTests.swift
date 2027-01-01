import Foundation
import NexoTestSupport
import Testing

/// One at a time: the script starts some processes for each rule, and they take the processor from the other tests.
@Suite("Boundaries between modules", .serialized)
struct BoundaryTests {
    private static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let violations = [
        ("Sources/NexoService", "import AppKit"),
        ("Sources/NexoStorage", "import AppKit"),
        ("Sources/NexoProcess", "import AppKit"),
        ("Sources/NexoProcess", "import SwiftTerm"),
        ("Sources/NexoHandoff", "import AppKit"),
        ("Sources/NexoChatStorage", "import AppKit"),
        ("Sources/NexoChatStorage", "import SwiftTerm"),
        ("Sources/NexoMCP", "import AppKit"),
        ("Sources/NexoMCP", "import SwiftTerm"),
        ("Sources/nexo-mcp", "import AppKit"),
        ("Sources/NexoCodex", "import AppKit"),
        ("Sources/NexoCodex", "import SwiftTerm"),
        ("Sources/nexo-cli", "import AppKit"),
        ("Sources/NexoCanvas", "@preconcurrency import SwiftUI"),
        ("Sources/NexoService", "import SwiftTerm"),
        ("Sources/NexoService", "let port = socket(AF_INET, SOCK_STREAM, 0)"),
        ("Sources/NexoService", "let session = URLSession.shared"),
        ("Sources/NexoUI", "let session = URLSession.shared"),
        ("Sources/NexoFeedback", "let session = URLSession.shared"),
        ("Sources/NexoFeedback", "import AppKit"),
        ("Sources/NexoFeedback", "import SwiftTerm"),
        ("Sources/NexoService", "let option = \"--force\""),
        ("Sources/NexoService", "let process = Process()"),
        ("Sources/NexoUI", "try Foundation.Process.run(url, arguments: [])"),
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
        let destination = TestFolder.new("boundaries")
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in names {
            try fileManager.copyItem(at: Self.root.appending(path: name), to: destination.appending(path: name))
        }
        return destination
    }

    private func check(_ folder: URL) async throws -> (code: Int32, output: String) {
        try await run("/bin/bash", [folder.appending(path: "scripts/check-boundaries.sh").path(percentEncoded: false)])
    }

    @Test("an intact copy passes")
    func intact() async throws {
        let folder = try copy(["Sources", "scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try await check(folder)
        #expect(result.code == 0, "\(result.output)")
    }

    /// One run for all of them, each in its own file: one run per line would start hundreds of processes.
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

        let result = try await check(folder)
        #expect(result.code != 0)
        let reported = Set(result.output.split(separator: "\n").map { $0.split(separator: ":").prefix(2).joined(separator: ":") })
        #expect(reported == expected, "\(result.output)")
        for (_, line) in Self.violations {
            #expect(!result.output.contains(line))
        }
    }

    @Test("only the file that sends a feedback reaches the internet, and only by HTTPS")
    func feedbackTransport() async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let module = folder.appending(path: "Sources/NexoFeedback")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        let file = module.appending(path: "FeedbackTransport.swift")
        try "let session = URLSession(configuration: .ephemeral)\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(try await check(folder).code == 0)
        try "import Network\nlet port = socket(AF_INET, SOCK_STREAM, 0)\n".write(to: file, atomically: true, encoding: .utf8)
        let result = try await check(folder)
        #expect(result.code != 0 && result.output.contains("FeedbackTransport.swift:1") && result.output.contains("FeedbackTransport.swift:2"))
    }

    @Test("a single violation fails the check")
    func singleViolation() async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let module = folder.appending(path: "Sources/NexoService")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        try "// header\nimport AppKit\n".write(to: module.appending(path: "Violation.swift"), atomically: true, encoding: .utf8)
        let result = try await check(folder)
        #expect(result.code != 0)
        #expect(result.output.contains("Sources/NexoService/Violation.swift:2:"), "\(result.output)")
    }

    @Test("a rule with no file to look at passes")
    func noFiles() async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let module = folder.appending(path: "Sources/NexoService")
        try FileManager.default.createDirectory(at: module, withIntermediateDirectories: true)
        var result = try await check(folder)
        #expect(result.code == 0, "\(result.output)")

        // Now only the rules of the window have none.
        try "import Foundation\n".write(to: module.appending(path: "Clean.swift"), atomically: true, encoding: .utf8)
        result = try await check(folder)
        #expect(result.code == 0, "\(result.output)")
    }

    /// The color goes through both lists of files, the one of the window and the one of those that use SwiftUI.
    @Test("a file with spaces in its name is one file")
    func spaces() async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = "Sources/NexoUI/With two spaces.swift", target = folder.appending(path: file)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "import SwiftUI\n".write(to: target, atomically: true, encoding: .utf8)
        var result = try await check(folder)
        #expect(result.code == 0, "\(result.output)")

        try "import SwiftUI\nlet tint = Color(white: half)\n".write(to: target, atomically: true, encoding: .utf8)
        result = try await check(folder)
        #expect(result.code != 0)
        #expect(result.output == "\(file):2: SwiftUI color outside Appearance\n")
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
        let result = try await check(folder)
        #expect(result.code != 0, "\(result.output)")
    }
}
