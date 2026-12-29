import Foundation
import NexoTestSupport
import Testing

/// One at a time: each one copies the sources and starts dozens of programs.
@Suite("Boundaries between modules", .serialized)
struct BoundaryTests {
    private static let root = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// The script starts some processes for each file it reads. Many copies of all the code, checked at the same time, leave
    /// no processor for the other tests.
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

    @Test("every violation is reported", arguments: [
        ("Sources/NexoService/Violation.swift", "import AppKit"),
        ("Sources/NexoStorage/Violation.swift", "import AppKit"),
        ("Sources/NexoProcess/Violation.swift", "import AppKit"),
        ("Sources/NexoProcess/Violation.swift", "import SwiftTerm"),
        ("Sources/NexoCanvas/Violation.swift", "@preconcurrency import SwiftUI"),
        ("Sources/NexoService/Violation.swift", "import SwiftTerm"),
        ("Sources/NexoService/Violation.swift", "let port = socket(AF_INET, SOCK_STREAM, 0)"),
        ("Sources/NexoService/Violation.swift", "let option = \"--force\""),
        ("Sources/NexoService/Violation.swift", "let process = Process()"),
        ("Sources/NexoUI/Violation.swift", "try Foundation.Process.run(url, arguments: [])"),
        ("Sources/NexoUI/Violation.swift", "let red = \"#FF0000\""),
        ("Sources/NexoUI/Violation.swift", "let font = NSFont.systemFont(ofSize: 12)"),
        ("Sources/NexoUI/Violation.swift", "label.textColor = .systemBlue"),
        ("Sources/NexoUI/Violation.swift", "label.textColor = active ? .labelColor : .secondaryLabelColor"),
        ("Sources/NexoUI/Violation.swift", "let color: NSColor = .red"),
        ("Sources/NexoUI/Violation.swift", "fill(.white.withAlphaComponent(half))"),
        ("Sources/NexoUI/Violation.swift", "label.textColor = .init(white: 1, alpha: 1)"),
        ("Sources/NexoUI/Violation.swift", "label.font = .menuFont(ofSize: 13)"),
        ("Sources/NexoUI/Violation.swift", "label.font = .labelFont(ofSize: size)"),
        ("Sources/NexoUI/Violation.swift", "label.font = .preferredFont(forTextStyle: .body)"),
        ("Sources/NexoUI/Violation.swift", "label.font = .init(name: name, size: size)"),
        ("Sources/NexoUI/Violation.swift", "let line = CGRect(x: 0, y: top, width: bounds.width, height: 1)"),
        ("Sources/NexoUI/Violation.swift", "let inner = bounds.insetBy(dx: 0.5, dy: 0.5)"),
        ("Sources/NexoUI/Violation.swift", "let threshold: CGFloat = 4"),
        ("Sources/NexoUI/Violation.swift", "let right = bounds.width - 1"),
        ("Sources/NexoUI/Violation.swift", "let drop = size / 3"),
    ])
    func violation(file: String, line: String) async throws {
        let folder = try copy(["scripts", "Package.swift"])
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: file)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "// header\n\(line)\n".write(to: target, atomically: true, encoding: .utf8)

        let result = try await check(folder)
        #expect(result.code != 0)
        #expect(result.output.contains("\(file):2:"), "\(result.output)")
        #expect(!result.output.contains(line))
    }
}
