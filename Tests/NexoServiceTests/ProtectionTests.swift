import Foundation
import NexoTestSupport
import Testing

/// The scripts that assemble the app, with small programs in the place of `Nexo` and `nexo-service`: only the release build
/// has the real ones without the options of the tests.
@Suite(.serialized, .timeLimit(.minutes(3))) final class ProtectionTests {
    private static let repository = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private let folder = TestFolder.new("protection")
    private var built: URL { folder.appending(path: "built", directoryHint: .isDirectory) }
    private var dist: URL { folder.appending(path: "dist/Nexo.app", directoryHint: .isDirectory) }

    /// Loads its resources, and says that this Mac refuses the socket.
    private static let window = """
    #include <string.h>
    int main(int c, char *v[]) { return c == 2 && !strcmp(v[1], "--check-service") ? 75 : 0; }
    """
    /// Refuses every option but the one in `ACCEPTS`.
    private static let service = """
    #include <string.h>
    int main(int c, char *v[]) {
        for (int i = 1; i < c; i++) if (!strcmp(v[i], ACCEPTS)) return 0;
        return c > 1 ? 64 : 0;
    }
    """

    /// What `build-app.sh` needs of the repository, with a `swift` that has already built.
    init() throws {
        let files = FileManager.default
        for path in ["built", "bin", "dist/Nexo.app", "Vendor/SwiftTerm", "Sources/NexoUI/Resources/Fonts"] {
            try files.createDirectory(at: folder.appending(path: path), withIntermediateDirectories: true)
        }
        try files.copyItem(at: Self.repository.appending(path: "scripts"), to: folder.appending(path: "scripts"))
        try "license".write(to: folder.appending(path: "Vendor/SwiftTerm/LICENSE"), atomically: true, encoding: .utf8)
        try "previous".write(to: dist.appending(path: "content"), atomically: true, encoding: .utf8)
        let swift = folder.appending(path: "bin/swift")
        try "#!/bin/sh\necho '\(built.path)'\n".write(to: swift, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swift.path)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    private func compile(_ source: String, _ name: String, accepting option: String = "") async throws {
        let file = folder.appending(path: "\(name).c")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let result = try await run("/usr/bin/xcrun", [
            "clang", "-DACCEPTS=\"\(option)\"", "-o", built.appending(path: name).path, file.path,
        ])
        try #require(result.code == 0)
    }

    /// The previous app is only a folder with one file.
    private func build(accepting option: String = "") async throws -> (code: Int32, output: String) {
        try await compile(Self.window, "Nexo")
        try await compile(Self.service, "nexo-service", accepting: option)
        let path = "\(folder.path)/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        return try await run("/bin/bash", [folder.appending(path: "scripts/build-app.sh").path], environment: ["PATH": path])
    }

    private func check() async throws -> (code: Int32, output: String) {
        try await run("/bin/bash", [folder.appending(path: "scripts/check-protection.sh").path, dist.path])
    }

    private func sign(_ path: String, _ options: [String] = []) async throws {
        let target = dist.appending(path: path).path
        try #require(try await run("/usr/bin/codesign", ["-f", "-s", "-"] + options + [target]).code == 0)
    }

    @Test func `a protected app is installed, and each missing protection is found`() async throws {
        let built = try await build()
        #expect(built.code == 0, "\(built.output)")
        #expect(!FileManager.default.fileExists(atPath: dist.appending(path: "content").path))
        // What was not proved is said, and is not called a pass.
        #expect(built.output.contains("socket não provado aqui") && !built.output.contains("protection: ok"))

        let runtime = ["--options", "runtime"], service = "Contents/MacOS/nexo-service"
        try await sign("", [])
        var result = try await check()
        #expect(result.code != 0 && result.output.contains("Nexo: signed without the hardened runtime"), "\(result.output)")

        try await sign(service, [])
        try await sign("", runtime)
        result = try await check()
        #expect(result.code != 0 && result.output.contains("nexo-service: signed without the hardened runtime"), "\(result.output)")

        let entitlements = folder.appending(path: "entitlements.plist")
        try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.cs.allow-dyld-environment-variables": true], format: .xml, options: 0
        ).write(to: entitlements)
        for (path, name) in [(service, "nexo-service"), ("", "Nexo")] {
            try await sign(path, runtime + ["--entitlements", entitlements.path])
            if !path.isEmpty { try await sign("", runtime) }
            result = try await check()
            #expect(result.code != 0 && result.output.contains("\(name): has entitlements"), "\(result.output)")
            try await sign(path, runtime)
        }
    }

    @Test(arguments: ["--descriptors", "--accept-from", "--store", "--shell", "--plugged-in", "--trust"])
    func `a service with an option of the tests is not installed, and the previous app stays`(option: String) async throws {
        let result = try await build(accepting: option)
        #expect(result.code != 0)
        #expect(result.output.contains("nexo-service: takes "), "\(result.output)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dist.path) == ["content"])
        #expect(try String(contentsOf: dist.appending(path: "content"), encoding: .utf8) == "previous")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dist.deletingLastPathComponent().path) == ["Nexo.app"])
    }
}
