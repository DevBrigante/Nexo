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

    /// With `carrying`, the program has the test library inside.
    private func compile(_ source: String, _ name: String, accepting option: String, carrying: Bool) async throws {
        let file = folder.appending(path: "\(name).c")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let library = carrying ? [folder.appending(path: "scripts/probes/injected.c").path] : []
        let result = try await run("/usr/bin/xcrun", [
            "clang", "-DACCEPTS=\"\(option)\"", "-o", built.appending(path: name).path, file.path,
        ] + library)
        try #require(result.code == 0)
    }

    /// Has the copy of the script ask a `csrutil` of the test. The real script has the absolute path, and no way to change it.
    /// Without `answer`, there is no `csrutil` at all.
    private func replaceCsrutil(answer: String?, code: Int = 0) throws {
        let script = folder.appending(path: "scripts/check-protection.sh"), fake = folder.appending(path: "csrutil")
        let parts = try String(contentsOf: script, encoding: .utf8).components(separatedBy: "$(/usr/bin/csrutil status ")
        try #require(parts.count == 2)
        try parts.joined(separator: "$('\(fake.path)' status ").write(to: script, atomically: true, encoding: .utf8)
        guard let answer else { return }
        try "#!/bin/sh\n[ \"$*\" = status ] || exit 9\nprintf '%s' '\(answer)'\nexit \(code)\n"
            .write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
    }

    /// Has the test library leave its mark only in these programs, and in the copy without the protection.
    private func replaceLibrary(loading programs: Set<String>) throws {
        let names = programs.union(["unprotected"]).sorted().map { "\"\($0)\"" }.joined(separator: ", ")
        try """
        #include <fcntl.h>
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>
        __attribute__((constructor)) static void loaded(void) {
            const char *mark = getenv("NEXO_PROBE_MARK"), *names[] = {\(names)};
            for (size_t i = 0; mark && i < sizeof names / sizeof *names; i++)
                if (!strcmp(getprogname(), names[i])) close(open(mark, O_WRONLY | O_CREAT, 0600));
        }
        """.write(to: folder.appending(path: "scripts/probes/injected.c"), atomically: true, encoding: .utf8)
    }

    /// The previous app is only a folder with one file.
    ///
    /// `loading` says in which programs the library counts as loaded. Both carry it, so whether this Mac also lets it in from
    /// outside, as one with SIP off does, changes nothing. With nil, the library is the real one, and this Mac decides.
    private func build(
        window: String = ProtectionTests.window, accepting option: String = "", loading: Set<String>? = []
    ) async throws -> (code: Int32, output: String) {
        if let loading { try replaceLibrary(loading: loading) }
        try await compile(window, "Nexo", accepting: "", carrying: loading != nil)
        try await compile(Self.service, "nexo-service", accepting: option, carrying: loading != nil)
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
        try expectPreviousApp()
    }

    private func expectPreviousApp() throws {
        #expect(try FileManager.default.contentsOfDirectory(atPath: dist.path) == ["content"])
        #expect(try String(contentsOf: dist.appending(path: "content"), encoding: .utf8) == "previous")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dist.deletingLastPathComponent().path) == ["Nexo.app"])
    }

    // MARK: System Integrity Protection

    private static let enabled = "System Integrity Protection status: enabled.\n"
    private static let disabled = "System Integrity Protection status: disabled.\n"
    private static let notProved = "bloqueio de bibliotecas NÃO PROVADO nesta máquina"

    @Test(arguments: ["nexo-service", "Nexo"])
    func `a library that loads with SIP enabled is a failure`(program: String) async throws {
        try replaceCsrutil(answer: Self.enabled)
        let result = try await build(loading: [program])
        #expect(result.code != 0)
        #expect(result.output.contains("\(program): a library of someone else loads (SIP: enabled)"), "\(result.output)")
        #expect(!result.output.contains(Self.notProved))
        try expectPreviousApp()
    }

    /// Only the exact answer counts as disabled.
    @Test(arguments: [
        (nil, 0), ("", 0), (disabled, 1), ("disabled", 0),
        (enabled + disabled, 0),
        ("System Integrity Protection status: unknown (Custom Configuration).\n\nConfiguration:\n\tDebugging Restrictions: disabled\n", 0),
    ] as [(String?, Int)])
    func `a library that loads with SIP in an unknown state is a failure`(answer: String?, code: Int) async throws {
        try replaceCsrutil(answer: answer, code: code)
        let result = try await build(loading: ["nexo-service"])
        #expect(result.code != 0)
        #expect(result.output.contains("nexo-service: a library of someone else loads (SIP: unknown"), "\(result.output)")
        #expect(!result.output.contains(Self.notProved))
        try expectPreviousApp()
    }

    /// Confirms the service. With `replaceStranger`, nothing but the libraries is left to prove.
    private static let confirming = """
    #include <stdio.h>
    #include <string.h>
    int main(int c, char *v[]) { if (c == 2 && !strcmp(v[1], "--check-service")) puts("ok"); return 0; }
    """

    /// The stranger gets what it should.
    private func replaceStranger() throws {
        try #"""
        #include <stdio.h>
        int main(void) {
            puts("{\"body\":{\"ok\":{\"terminals\":[],\"version\":9}},\"n\":1}");
            for (int i = 0; i < 2; i++) puts("{\"body\":{\"error\":\"versionMismatch\"},\"n\":1}");
            puts("closed");
        }
        """#.write(to: folder.appending(path: "scripts/probes/stranger.c"), atomically: true, encoding: .utf8)
    }

    /// The only test in which this Mac decides: the real library, the real `csrutil` and what the system really keeps out.
    @Test func `this Mac keeps the library out, or says that SIP is disabled`() async throws {
        try replaceStranger()
        let result = try await build(window: Self.confirming, loading: nil)
        #expect(result.code == 0, "\(result.output)")
        // It is one or the other. A long temporary folder leaves the socket out, and then it is neither.
        if !result.output.contains("socket não provado aqui") {
            #expect(result.output.contains("protection: ok") != result.output.contains(Self.notProved), "\(result.output)")
        }
    }

    @Test func `with SIP enabled a library that stays out is a pass`() async throws {
        try replaceCsrutil(answer: Self.enabled)
        try replaceStranger()
        let result = try await build(window: Self.confirming)
        #expect(result.code == 0 && !result.output.contains(Self.notProved), "\(result.output)")
        if !result.output.contains("socket não provado aqui") {
            #expect(result.output.contains("protection: ok"), "\(result.output)")
        }
    }

    @Test func `with SIP disabled the library is said not to be proved, and never a pass`() async throws {
        try replaceCsrutil(answer: Self.disabled)
        try replaceStranger()
        var result = try await build(window: Self.confirming, loading: ["Nexo", "nexo-service"])
        #expect(result.code == 0, "\(result.output)")
        #expect(result.output.contains(Self.notProved) && !result.output.contains("protection: ok"), "\(result.output)")

        // The fourth part still runs.
        try "int main(void) { return 0; }"
            .write(to: folder.appending(path: "scripts/probes/stranger.c"), atomically: true, encoding: .utf8)
        result = try await build(window: Self.confirming, loading: ["Nexo", "nexo-service"])
        if !result.output.contains("socket não provado aqui") {
            #expect(result.code != 0 && result.output.contains("another program gets more"), "\(result.output)")
        }
    }

    @Test func `with SIP disabled the signature and the options still count`() async throws {
        try replaceCsrutil(answer: Self.disabled)
        var result = try await build(accepting: "--store", loading: ["Nexo", "nexo-service"])
        #expect(result.code != 0 && result.output.contains("nexo-service: takes --store"), "\(result.output)")
        try expectPreviousApp()

        result = try await build(loading: ["Nexo", "nexo-service"])
        #expect(result.code == 0, "\(result.output)")
        try await sign("", [])
        result = try await check()
        #expect(result.code != 0 && result.output.contains("Nexo: signed without the hardened runtime"), "\(result.output)")
    }

    @Test func `the environment does not choose the csrutil of the real script`() async throws {
        let fake = folder.appending(path: "bin/csrutil"), asked = folder.appending(path: "asked")
        try "#!/bin/sh\ntouch '\(asked.path)'\necho '\(Self.disabled)'\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        // `build` has this folder first in `PATH`.
        let result = try await build()
        #expect(result.code == 0, "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: asked.path))
    }
}
