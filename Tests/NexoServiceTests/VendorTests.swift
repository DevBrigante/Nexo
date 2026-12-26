import Foundation
import Testing

/// The copy of SwiftTerm must always be easy to compare with the official one, and to leave behind.
@Suite struct VendorTests {
    private static let library = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "Vendor/SwiftTerm")

    @Test func `undoing the patch gives back the original files, and the notes name each of them`() throws {
        let fileManager = FileManager.default
        let copy = fileManager.temporaryDirectory.appending(path: "nexo-vendor-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: copy) }
        try fileManager.copyItem(at: Self.library, to: copy)

        let patch = copy.appending(path: "nexo.patch"), process = Process()
        process.executableURL = URL(filePath: "/usr/bin/patch")
        process.arguments = ["-R", "-p1", "-d", copy.path(percentEncoded: false), "-i", patch.path(percentEncoded: false)]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)

        let paths = try #require(fileManager.enumerator(atPath: copy.path(percentEncoded: false))).compactMap { $0 as? String }
        #expect(!paths.contains { $0.hasSuffix(".rej") })
        // This one is not in the official repository, where a plugin writes it.
        let changed = try paths.filter { $0.hasSuffix(".swift") && !$0.hasSuffix("/SwiftTermBuildInfo.swift") }.filter {
            try String(contentsOf: copy.appending(path: $0), encoding: .utf8).contains("// Nexo:")
        }
        #expect(changed.isEmpty)

        let notes = try String(contentsOf: copy.appending(path: "UPSTREAM.txt"), encoding: .utf8)
        let touched = try String(contentsOf: patch, encoding: .utf8).split(separator: "\n")
            .filter { $0.hasPrefix("+++ b/") }.compactMap { $0.split(separator: "/").last }
        #expect(!touched.isEmpty && touched.allSatisfy { notes.contains($0) })
        #expect(notes.contains("WideCharacterResizeTests") && notes.contains("CursorResizeTests"))
    }
}
