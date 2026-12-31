import Foundation
import NexoProtocol
import NexoTestSupport
import Testing

/// The scripts that assemble the app, with small programs in the place of `Nexo`, `nexo-service`, `nexo-mcp` and `nexo-cli`: only
/// the release build has the real ones without the options of the tests.
@Suite(.serialized, .timeLimit(.minutes(3))) final class ProtectionTests {
    private static let repository = URL(filePath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private let folder = TestFolder.new("protection")
    private var built: URL { folder.appending(path: "built", directoryHint: .isDirectory) }
    private var dist: URL { folder.appending(path: "dist/Nexo.app", directoryHint: .isDirectory) }
    private var sparkleDir: URL { folder.appending(path: "sparkle-fake", directoryHint: .isDirectory) }
    private var stranger: URL { folder.appending(path: "scripts/probes/stranger.c") }
    /// One line for each time `swift` runs.
    private var swiftRuns: URL { folder.appending(path: "swift-runs") }
    private var signals: URL { folder.appending(path: "scripts/check-signals.sh") }
    private var sparklePrepared = false

    private static let fakeSparkleLicense = "fake-sparkle-license\n"
    private static let fakeSparkleLicenseSHA = "2e43de1880b37a26f7d7693c4c018c0107c6e26e2e225eb1e8615457411e8ef6"
    private static let realSparkleLicenseSHA = "389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe"
    private static let updaterStub = """
    #include <sysexits.h>
    int main(int c, char *v[]) {
        (void)v;
        if (c > 1) return EX_USAGE;
        return EX_NOPERM;
    }
    """

    /// Loads its resources and confirms the service. With the stranger of `init`, nothing but the libraries is left to prove.
    private static let window = """
    #include <stdio.h>
    #include <string.h>
    int main(int c, char *v[]) { if (c == 2 && !strcmp(v[1], "--check-service")) puts("ok"); return 0; }
    """
    /// Refuses every option but the one in `ACCEPTS`.
    private static let service = """
    #include <string.h>
    int main(int c, char *v[]) {
        for (int i = 1; i < c; i++) if (!strcmp(v[i], ACCEPTS)) return 0;
        return c > 1 ? 64 : 0;
    }
    """
    private static let unrecognized = "O Nexo não reconheceu este agente em nenhum dos seus terminais. Nada foi enviado."
    private static let notRunning = "O Nexo não está aberto, ou não aceita pedidos de agentes."

    /// Has no options, and tells whoever asks only this.
    private static func helper(saying text: String = unrecognized, option code: Int = 64) -> String {
        #"""
        #include <stdio.h>
        int main(int c, char *v[]) {
            if (c > 1) return \#(code);
            for (int next = getchar(); next != '\n'; next = getchar()) if (next == EOF) return 1;
            puts("{\"id\":1,\"jsonrpc\":\"2.0\",\"result\":{\"content\":[{\"text\":\"\#(text)\",\"type\":\"text\"}],\"isError\":true}}");
            fflush(stdout);
            while (getchar() != EOF) {}
            return 0;
        }
        """#
    }

    /// What `build-app.sh` needs of the repository, with a `swift` that has already built and a stranger that gets what it
    /// should.
    init() throws {
        let files = FileManager.default
        for path in [
            "built", "bin", "dist/Nexo.app", "Vendor/SwiftTerm",
            "Sources/NexoUI/Resources/Fonts", "Sources/NexoUI/Resources/Icons", "Sources/NexoUpdater", "Resources",
        ] {
            try files.createDirectory(at: folder.appending(path: path), withIntermediateDirectories: true)
        }
        try files.copyItem(at: Self.repository.appending(path: "scripts"), to: folder.appending(path: "scripts"))
        try files.copyItem(
            at: Self.repository.appending(path: "Resources/AppIcon"),
            to: folder.appending(path: "Resources/AppIcon")
        )
        try Self.updaterStub.write(
            to: folder.appending(path: "Sources/NexoUpdater/NexoUpdater.m"), atomically: true, encoding: .utf8
        )
        try files.copyItem(
            at: Self.repository.appending(path: "Sources/NexoUpdater/Ed25519Verify.swift"),
            to: folder.appending(path: "Sources/NexoUpdater/Ed25519Verify.swift")
        )
        try replace(Self.realSparkleLicenseSHA, with: Self.fakeSparkleLicenseSHA)
        // The small service listens to nothing. The tests of the signals put the real script back.
        try "exit 0\n".write(to: signals, atomically: true, encoding: .utf8)
        // This folder is no clone.
        try "echo 7\n".write(to: folder.appending(path: "scripts/build-number.sh"), atomically: true, encoding: .utf8)
        try "license".write(to: folder.appending(path: "Vendor/SwiftTerm/LICENSE"), atomically: true, encoding: .utf8)
        try "previous".write(to: dist.appending(path: "content"), atomically: true, encoding: .utf8)
        let swift = folder.appending(path: "bin/swift")
        try "#!/bin/sh\necho >> '\(swiftRuns.path)'\necho '\(built.path)'\n".write(to: swift, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swift.path)
        let xcrun = folder.appending(path: "bin/xcrun")
        try #"""
        #!/bin/sh
        if [ "${1:-}" = actool ]; then
            shift
            compile="" app_icon="" partial=""
            while [ $# -gt 0 ]; do
                case "$1" in
                    --compile) compile=$2; shift 2 ;;
                    --app-icon) app_icon=$2; shift 2 ;;
                    --output-partial-info-plist) partial=$2; shift 2 ;;
                    *) shift ;;
                esac
            done
            printf 'car:%s\n' "$app_icon" > "$compile/Assets.car"
            printf 'icns:%s\n' "$app_icon" > "$compile/$app_icon.icns"
            if [ -n "$partial" ]; then
                printf '%s\n' \
                    '<?xml version="1.0" encoding="UTF-8"?>' \
                    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
                    "<plist version=\"1.0\"><dict><key>CFBundleIconName</key><string>$app_icon</string></dict></plist>" \
                    > "$partial"
            fi
            exit 0
        fi
        exec /usr/bin/xcrun "$@"
        """#.write(to: xcrun, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcrun.path)
        try #"""
        #include <stdio.h>
        int main(void) {
            const char *hello = "{\"body\":{\"ok\":{\"terminals\":[],\"version\":\#(protocolVersion)}},\"n\":1}";
            puts(hello);
            for (int i = 0; i < 2; i++) puts("{\"body\":{\"error\":\"versionMismatch\"},\"n\":1}");
            puts("closed");
            puts(hello);
        }
        """#.write(to: stranger, atomically: true, encoding: .utf8)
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

    /// In the copy of the script. The real one has the absolute paths, and no way to change them.
    private func replace(_ text: String, with other: String) throws {
        let script = folder.appending(path: "scripts/check-protection.sh")
        let parts = try String(contentsOf: script, encoding: .utf8).components(separatedBy: text)
        try #require(parts.count == 2)
        try parts.joined(separator: other).write(to: script, atomically: true, encoding: .utf8)
    }

    /// Has the script ask a `csrutil` of the test. Without `answer`, there is no `csrutil` at all.
    private func replaceCsrutil(answer: String?, code: Int = 0) throws {
        let fake = folder.appending(path: "csrutil")
        try replace("$(/usr/bin/csrutil status ", with: "$('\(fake.path)' status ")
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

    /// Builds a minimal synthetic Sparkle.framework with real Mach-O binaries so `build-app.sh` and `check-protection.sh`
    /// exercise real `codesign`, `otool -L`, and entitlement rules offline.
    private func prepareFakeSparkle() async throws {
        guard !sparklePrepared else { return }
        let files = FileManager.default
        let fw = sparkleDir.appending(path: "Sparkle.framework")
        let versionB = fw.appending(path: "Versions/B")
        let updaterApp = versionB.appending(path: "Updater.app/Contents")
        for dir in [
            versionB.appending(path: "Resources"),
            updaterApp.appending(path: "MacOS"),
        ] {
            try files.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Self.fakeSparkleLicense.write(to: sparkleDir.appending(path: "LICENSE"), atomically: true, encoding: .utf8)

        let fwPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>org.sparkle-project.Sparkle</string>
        <key>CFBundleName</key><string>Sparkle</string>
        <key>CFBundleExecutable</key><string>Sparkle</string>
        <key>CFBundlePackageType</key><string>FMWK</string>
        <key>CFBundleVersion</key><string>2.11.2</string>
        </dict></plist>
        """
        try fwPlist.write(to: versionB.appending(path: "Resources/Info.plist"), atomically: true, encoding: .utf8)

        let updaterPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>org.sparkle-project.Sparkle.Updater</string>
        <key>CFBundleName</key><string>Updater</string>
        <key>CFBundleExecutable</key><string>Updater</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleVersion</key><string>2.11.2</string>
        <key>LSUIElement</key><true/>
        </dict></plist>
        """
        try updaterPlist.write(to: updaterApp.appending(path: "Info.plist"), atomically: true, encoding: .utf8)

        let libSource = folder.appending(path: "fake-sparkle-lib.c")
        try "int sparkle_stub_symbol(void) { return 0; }\n".write(to: libSource, atomically: true, encoding: .utf8)
        let binSource = folder.appending(path: "fake-sparkle-bin.c")
        try "int main(void) { return 0; }\n".write(to: binSource, atomically: true, encoding: .utf8)

        let libResult = try await run("/usr/bin/xcrun", [
            "clang", "-dynamiclib", "-install_name", "@rpath/Sparkle.framework/Versions/B/Sparkle",
            "-o", versionB.appending(path: "Sparkle").path, libSource.path,
        ])
        try #require(libResult.code == 0, "\(libResult.output)")
        for out in [versionB.appending(path: "Autoupdate"), updaterApp.appending(path: "MacOS/Updater")] {
            let res = try await run("/usr/bin/xcrun", ["clang", "-o", out.path, binSource.path])
            try #require(res.code == 0, "\(res.output)")
        }

        try files.createSymbolicLink(atPath: fw.appending(path: "Versions/Current").path, withDestinationPath: "B")
        try files.createSymbolicLink(atPath: fw.appending(path: "Sparkle").path, withDestinationPath: "Versions/Current/Sparkle")
        try files.createSymbolicLink(atPath: fw.appending(path: "Resources").path, withDestinationPath: "Versions/Current/Resources")
        sparklePrepared = true
    }

    /// The previous app is only a folder with one file.
    ///
    /// `loading` says in which programs the library counts as loaded. All of them carry it, so whether this Mac also lets it in from
    /// outside, as one with SIP off does, changes nothing. With nil, the library is the real one, and this Mac decides.
    private func build(
        window: String = ProtectionTests.window, service: String = ProtectionTests.service, helper: String = ProtectionTests.helper(),
        command: String = ProtectionTests.service, accepting option: String = "", loading: Set<String>? = [], environment: [String: String] = [:], channels: [String] = ["production"],
        updaterSource: String? = nil
    ) async throws -> (code: Int32, output: String) {
        try await prepareFakeSparkle()
        if let updaterSource {
            try updaterSource.write(
                to: folder.appending(path: "Sources/NexoUpdater/NexoUpdater.m"), atomically: true, encoding: .utf8
            )
        }
        if let loading { try replaceLibrary(loading: loading) }
        try await compile(window, "Nexo", accepting: "", carrying: loading != nil)
        try await compile(service, "nexo-service", accepting: option, carrying: loading != nil)
        try await compile(helper, "nexo-mcp", accepting: "", carrying: loading != nil)
        try await compile(command, "nexo-cli", accepting: "", carrying: loading != nil)
        let path = "\(folder.path)/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let env = environment
            .merging(["PATH": path, "NEXO_SPARKLE_DIR": sparkleDir.path]) { _, new in new }
        return try await run(
            "/bin/bash", [folder.appending(path: "scripts/build-app.sh").path] + channels,
            environment: env
        )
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
        #expect(!built.output.contains(Self.noSocket))

        let runtime = ["--options", "runtime"], programs = ["nexo-service", "nexo-mcp", "nexo-cli"].map { (path: "Contents/MacOS/\($0)", name: $0) }
        try await sign("", [])
        var result = try await check()
        #expect(result.code != 0 && result.output.contains("Nexo: signed without the hardened runtime"), "\(result.output)")

        for (path, name) in programs {
            try await sign(path, [])
            try await sign("", runtime)
            result = try await check()
            #expect(result.code != 0 && result.output.contains("\(name): signed without the hardened runtime"), "\(result.output)")
            try await sign(path, runtime)
        }

        let entitlements = folder.appending(path: "entitlements.plist")
        try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.cs.allow-dyld-environment-variables": true], format: .xml, options: 0
        ).write(to: entitlements)
        for (path, name) in programs + [(path: "", name: "Nexo")] {
            try await sign(path, runtime + ["--entitlements", entitlements.path])
            if !path.isEmpty { try await sign("", runtime) }
            result = try await check()
            #expect(result.code != 0 && result.output.contains("\(name): has entitlements"), "\(result.output)")
            try await sign(path, runtime)
        }

        // Core binaries must also reject disable-library-validation.
        let libValEntitlement = folder.appending(path: "libval.plist")
        try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.cs.disable-library-validation": true], format: .xml, options: 0
        ).write(to: libValEntitlement)
        try await sign("", runtime + ["--entitlements", libValEntitlement.path])
        result = try await check()
        #expect(result.code != 0 && result.output.contains("Nexo: has entitlements"), "\(result.output)")
        try await sign("", runtime)
    }

    @Test func `updater helper entitlements, Sparkle isolation, and XPC removal are strictly enforced`() async throws {
        let built = try await build()
        #expect(built.code == 0, "\(built.output)")

        let runtime = ["--options", "runtime"]
        let updaterRel = "Contents/Helpers/NexoUpdater.app"
        let updaterEntitlements = folder.appending(path: "scripts/updater-entitlements.plist")

        // 1. Updater without its single allowed entitlement is rejected.
        try await sign(updaterRel, runtime)
        try await sign("", runtime)
        var result = try await check()
        #expect(result.code != 0 && result.output.contains("NexoUpdater: missing required entitlement"), "\(result.output)")

        // 2. Updater with any extra entitlement is rejected.
        let extraEntitlements = folder.appending(path: "extra-entitlements.plist")
        try PropertyListSerialization.data(
            fromPropertyList: [
                "com.apple.security.cs.disable-library-validation": true,
                "com.apple.security.cs.allow-dyld-environment-variables": true,
            ],
            format: .xml,
            options: 0
        ).write(to: extraEntitlements)
        try await sign(updaterRel, runtime + ["--entitlements", extraEntitlements.path])
        try await sign("", runtime)
        result = try await check()
        #expect(result.code != 0 && result.output.contains("NexoUpdater: unexpected entitlements"), "\(result.output)")

        // Restore valid updater signature.
        try await sign(updaterRel, runtime + ["--entitlements", updaterEntitlements.path])
        try await sign("", runtime)

        // 3. Sparkle Autoupdate with any entitlement is rejected.
        let autoupdateRel = "\(updaterRel)/Contents/Frameworks/Sparkle.framework/Versions/B/Autoupdate"
        try await sign(autoupdateRel, runtime + ["--entitlements", updaterEntitlements.path])
        try await sign("\(updaterRel)/Contents/Frameworks/Sparkle.framework", runtime)
        try await sign(updaterRel, runtime + ["--entitlements", updaterEntitlements.path])
        try await sign("", runtime)
        result = try await check()
        #expect(result.code != 0 && result.output.contains("Sparkle Autoupdate: has entitlements"), "\(result.output)")

        // Restore clean Autoupdate signature.
        try await sign(autoupdateRel, runtime)
        try await sign("\(updaterRel)/Contents/Frameworks/Sparkle.framework", runtime)
        try await sign(updaterRel, runtime + ["--entitlements", updaterEntitlements.path])
        try await sign("", runtime)

        // 4. XPCServices inside Sparkle.framework is rejected.
        let xpcDir = dist.appending(path: "\(updaterRel)/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices")
        try FileManager.default.createDirectory(at: xpcDir, withIntermediateDirectories: true)
        result = try await check()
        #expect(result.code != 0 && result.output.contains("Sparkle.framework: contains XPCServices"), "\(result.output)")
        try FileManager.default.removeItem(at: xpcDir)

        // 5. Any extra Mach-O inside the bundle carrying an entitlement is rejected dynamically.
        let hiddenBin = dist.appending(path: "Contents/Resources/extra-macho")
        try FileManager.default.copyItem(at: dist.appending(path: "Contents/MacOS/nexo-cli"), to: hiddenBin)
        try await sign("Contents/Resources/extra-macho", runtime + ["--entitlements", updaterEntitlements.path])
        try await sign("", runtime)
        result = try await check()
        #expect(result.code != 0 && result.output.contains("Contents/Resources/extra-macho: has entitlements"), "\(result.output)")
        try FileManager.default.removeItem(at: hiddenBin)
        try await sign("", runtime)

        // 6. Core binary linking Sparkle is rejected.
        let linkedWindow = folder.appending(path: "nexo-links-sparkle.c")
        try """
        extern int sparkle_stub_symbol(void);
        int main(void) { return sparkle_stub_symbol(); }
        """.write(to: linkedWindow, atomically: true, encoding: .utf8)
        let compileLinked = try await run("/usr/bin/xcrun", [
            "clang", "-F", sparkleDir.path, "-framework", "Sparkle",
            "-o", dist.appending(path: "Contents/MacOS/Nexo").path, linkedWindow.path,
        ])
        try #require(compileLinked.code == 0, "\(compileLinked.output)")
        try await sign("", runtime)
        result = try await check()
        #expect(result.code != 0 && result.output.contains("Nexo: links Sparkle"), "\(result.output)")
    }

    @Test func `an updater helper that accepts arguments is not installed`() async throws {
        let result = try await build(updaterSource: "int main(void) { return 0; }\n")
        #expect(result.code != 0 && result.output.contains("NexoUpdater: takes an option"), "\(result.output)")
        try expectPreviousApp()
    }

    @Test func `staging and debug bundles never carry the updater helper or Sparkle`() async throws {
        try replaceCsrutil(answer: Self.enabled)
        let result = try await build(channels: ["staging", "debug"])
        #expect(result.code == 0, "\(result.output)")
        let apps = dist.deletingLastPathComponent()
        for name in ["Nexo Homologação.app", "Nexo Debug.app"] {
            let helperPath = apps.appending(path: "\(name)/Contents/Helpers/NexoUpdater.app").path
            #expect(!FileManager.default.fileExists(atPath: helperPath))
        }
    }

    @Test(arguments: ["--descriptors", "--accept-from", "--store", "--shell", "--plugged-in", "--trust", "--agents"])
    func `a service with an option of the tests is not installed, and the previous app stays`(option: String) async throws {
        let result = try await build(accepting: option)
        #expect(result.code != 0)
        #expect(result.output.contains("nexo-service: takes "), "\(result.output)")
        try expectPreviousApp()
    }

    /// The previous context of the terminals is only for who runs in one of them.
    @Test(arguments: [
        (helper(option: 0), "nexo-mcp: takes an option"),
        (helper(saying: "contexto"), "a program outside its terminals is not refused"),
        // It is asked again, but not forever.
        (helper(saying: notRunning), "a program outside its terminals is not refused"),
        ("int main(int c, char *v[]) { return c > 1 ? 64 : 1; }", "nexo-mcp: did not answer"),
    ])
    func `a helper that takes an option or gets more than a refusal is not installed`(helper: String, failure: String) async throws {
        let result = try await build(helper: helper)
        #expect(result.code != 0 && result.output.contains(failure), "\(result.output)")
        try expectPreviousApp()
    }

    @Test func `a command of the terminals that takes an unknown option is not installed`() async throws {
        let result = try await build(command: "int main(void) { return 0; }")
        #expect(result.code != 0 && result.output.contains("nexo-cli: takes an option"), "\(result.output)")
        try expectPreviousApp()
    }

    private func expectPreviousApp() throws {
        #expect(try FileManager.default.contentsOfDirectory(atPath: dist.path) == ["content"])
        #expect(try String(contentsOf: dist.appending(path: "content"), encoding: .utf8) == "previous")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dist.deletingLastPathComponent().path) == ["Nexo.app"])
    }

    // MARK: The channels

    private func installed(_ name: String) throws -> (info: [String: Any], programs: [Data]) {
        let contents = dist.deletingLastPathComponent().appending(path: "\(name).app/Contents")
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: contents.appending(path: "Info.plist")), format: nil)
        let programs = try ["nexo-service", "nexo-mcp", "nexo-cli"].map { try Data(contentsOf: contents.appending(path: "MacOS/\($0)")) }
        return (try #require(info as? [String: Any]), programs)
    }

    @Test func `the apps of two channels come from the same build`() async throws {
        try replaceCsrutil(answer: Self.enabled)
        let result = try await build(channels: ["production", "staging"])
        #expect(result.code == 0, "\(result.output)")
        #expect(result.output.components(separatedBy: "protection: ok").count == 3, "\(result.output)")
        // One builds, and the other only asks where.
        #expect(try Data(contentsOf: swiftRuns).count == 2)

        let production = try installed("Nexo"), staging = try installed("Nexo Homologação")
        #expect(production.info["CFBundleIdentifier"] as? String == "local.nexo.desktop")
        #expect(staging.info["CFBundleIdentifier"] as? String == "local.nexo.staging")
        #expect(production.info["CFBundleIconName"] as? String == "Nexo")
        #expect(production.info["CFBundleIconFile"] as? String == "Nexo")
        #expect(staging.info["CFBundleIconName"] as? String == "NexoStaging")
        #expect(staging.info["CFBundleIconFile"] as? String == "NexoStaging")
        #expect([production, staging].allSatisfy { $0.info["CFBundleVersion"] as? String == "7" })
        #expect(production.programs == staging.programs)
        let apps = dist.deletingLastPathComponent()
        for (appName, iconName) in [("Nexo.app", "Nexo"), ("Nexo Homologação.app", "NexoStaging")] {
            let resources = apps.appending(path: "\(appName)/Contents/Resources")
            #expect(FileManager.default.fileExists(atPath: resources.appending(path: "Assets.car").path))
            #expect(FileManager.default.fileExists(atPath: resources.appending(path: "\(iconName).icns").path))
        }
    }

    @Test func `without a channel it is the one of debug, and the app of production stays`() async throws {
        let result = try await build(channels: [])
        #expect(result.code == 0, "\(result.output)")
        let debug = try installed("Nexo Debug")
        #expect(debug.info["CFBundleIdentifier"] as? String == "local.nexo.debug")
        #expect(debug.info["CFBundleIconName"] as? String == "NexoDebug")
        #expect(debug.info["CFBundleIconFile"] as? String == "NexoDebug")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dist.path) == ["content"])
    }

    @Test func `missing app icon fails with a clear message before building`() async throws {
        try FileManager.default.removeItem(at: folder.appending(path: "Resources/AppIcon/Nexo.icon"))
        let result = try await build(channels: ["production"])
        #expect(result.code != 0)
        #expect(result.output.contains("app icon not found for production"), "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: swiftRuns.path))
        try expectPreviousApp()
    }

    @Test func `wrong channel icon in Info.plist fails with a clear message`() async throws {
        let script = folder.appending(path: "scripts/info-plist.sh")
        let modified = try String(contentsOf: script, encoding: .utf8)
            .replacingOccurrences(of: "icon=\"Nexo\"", with: "icon=\"NexoStaging\"")
        try modified.write(to: script, atomically: true, encoding: .utf8)
        let result = try await build(channels: ["production"])
        #expect(result.code != 0)
        #expect(result.output.contains("wrong CFBundleIconName for production"), "\(result.output)")
        try expectPreviousApp()
    }

    @Test func `actool failure and missing icon outputs stay visible and keep the previous app`() async throws {
        let xcrun = folder.appending(path: "bin/xcrun")
        try """
        #!/bin/sh
        if [ "${1:-}" = actool ]; then
            echo "actool diagnostic: invalid icon.json" >&2
            exit 1
        fi
        exec /usr/bin/xcrun "$@"
        """.write(to: xcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcrun.path)
        var result = try await build(channels: ["production"])
        #expect(result.code != 0)
        #expect(result.output.contains("actool diagnostic: invalid icon.json"), "\(result.output)")
        #expect(result.output.contains("actool failed for production"), "\(result.output)")
        try expectPreviousApp()

        // Succeeds with exit 0 but omits .icns.
        try #"""
        #!/bin/sh
        if [ "${1:-}" = actool ]; then
            shift
            compile=""
            while [ $# -gt 0 ]; do
                if [ "$1" = --compile ]; then compile=$2; shift 2; else shift; fi
            done
            printf 'car\n' > "$compile/Assets.car"
            exit 0
        fi
        exec /usr/bin/xcrun "$@"
        """#.write(to: xcrun, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcrun.path)
        result = try await build(channels: ["production"])
        #expect(result.code != 0)
        #expect(result.output.contains("actool did not produce Nexo.icns for production"), "\(result.output)")
        try expectPreviousApp()
    }

    @Test func `an unknown channel builds nothing`() async throws {
        let result = try await build(channels: ["production", "beta"])
        #expect(result.code != 0 && result.output.contains("unknown channel: beta"), "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: swiftRuns.path))
        try expectPreviousApp()
    }

    @Test func `an app that takes itself for another channel is not installed`() async throws {
        let result = try await build(window: """
        #include <string.h>
        int main(int c, char *v[]) { return c == 3 && !strcmp(v[1], "--check-channel") && !strcmp(v[2], "production"); }
        """)
        #expect(result.code != 0 && result.output.contains("is not the one of production"), "\(result.output)")
        try expectPreviousApp()
    }

    @Test(arguments: [(["production", "production"], "channel asked for twice: production"), (["../x"], "unknown channel: ../x")])
    func `a repeated channel, or one that is a path, writes nothing`(channels: [String], failure: String) async throws {
        let result = try await build(channels: channels)
        #expect(result.code != 0 && result.output.contains(failure), "\(result.output)")
        #expect(!FileManager.default.fileExists(atPath: swiftRuns.path))
        try expectPreviousApp()
    }

    enum SecondFailure: CaseIterable { case check, move }

    /// The first one is good, and still does not take its place alone.
    @Test(arguments: SecondFailure.allCases)
    func `when the second channel fails, both previous apps stay`(failure: SecondFailure) async throws {
        try replaceCsrutil(answer: Self.enabled)
        let apps = dist.deletingLastPathComponent(), names = ["Nexo Homologação.app", "Nexo.app"]
        try FileManager.default.copyItem(at: dist, to: apps.appending(path: names[0]))
        let result: (code: Int32, output: String), reason: String
        switch failure {
        case .check:
            reason = "is not the one of staging"
            result = try await build(window: """
            #include <stdio.h>
            #include <string.h>
            int main(int c, char *v[]) {
                if (c == 2 && !strcmp(v[1], "--check-service")) puts("ok");
                return c == 3 && !strcmp(v[1], "--check-channel") && !strcmp(v[2], "staging");
            }
            """, channels: ["production", "staging"])
        case .move:
            reason = "could not install the new apps; the previous ones were kept"
            // By then the one of production is already in its place.
            let move = folder.appending(path: "bin/mv")
            try "#!/bin/sh\ncase \"$1\" in dist/.staging.*Homologa*) exit 1 ;; esac\nexec /bin/mv \"$@\"\n"
                .write(to: move, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: move.path)
            result = try await build(channels: ["production", "staging"])
        }
        #expect(result.code != 0 && result.output.contains(reason), "\(result.output)")
        #expect(result.output.contains("protection: ok"), "\(result.output)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: apps.path).sorted() == names)
        for name in names {
            #expect(try FileManager.default.contentsOfDirectory(atPath: apps.appending(path: name).path) == ["content"])
        }
    }

    // MARK: The socket

    private static let noSocket = "socket não provado aqui"

    enum NoProof: CaseIterable { case refused, longFolder }

    /// Here nothing says whether another program reaches the terminals.
    @Test(arguments: NoProof.allCases)
    func `without the proof of the socket, the previous app stays`(reason: NoProof) async throws {
        let result: (code: Int32, output: String)
        switch reason {
        case .refused:
            result = try await build(window: """
            #include <string.h>
            int main(int c, char *v[]) { return c == 2 && !strcmp(v[1], "--check-service") ? 75 : 0; }
            """)
        case .longFolder:
            let long = folder.appending(path: String(repeating: "long", count: 20), directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: long, withIntermediateDirectories: false)
            try replace("[ -w /tmp ]", with: "[ -w /nowhere ]")
            result = try await build(environment: ["TMPDIR": long.path])
        }
        #expect(result.code != 0)
        #expect(result.output.contains(Self.noSocket), "\(result.output)")
        // It is not said to be unprotected, because nothing failed.
        let answer = "the socket of the assembled app could not be checked here; the previous one was kept"
        #expect(result.output.contains(answer) && !result.output.contains("is not protected"), "\(result.output)")
        #expect(!result.output.contains("protection: ok"))
        try expectPreviousApp()
    }

    private static let hasSocket: Bool = {
        // On CI it is never skipped.
        if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" { return true }
        let address = ServiceAddress(base: TestFolder.newForSocket())
        defer { try? FileManager.default.removeItem(at: address.base) }
        return !address.refusesSocket
    }()

    /// What the service does with the keys of a stranger.
    enum Keys: String, CaseIterable {
        case endsTheConnection = "close(peer); continue;"
        case saysNothing = "continue;"
        case leaves = "return 0;"
    }

    /// A socket where the service has its own, and what goes on there until `serve` returns.
    private static func socketCode(_ keys: Keys) -> String {
        #"""
        #include <signal.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <sys/socket.h>
        #include <sys/stat.h>
        #include <sys/un.h>
        #include <unistd.h>
        static int openSocket(void) {
            struct sockaddr_un address = {.sun_family = AF_UNIX};
            const char *home = getenv("NEXO_HOME");
            char folder[104];
            snprintf(folder, sizeof folder, "%s/service", home);
            mkdir(home, 0700);
            mkdir(folder, 0700);
            snprintf(address.sun_path, sizeof address.sun_path, "%s/nexo.sock", folder);
            int listener = socket(AF_UNIX, SOCK_STREAM, 0);
            return bind(listener, (struct sockaddr *)&address, sizeof address) || listen(listener, 8) ? -1 : listener;
        }
        static int serve(int listener) {
            for (;;) {
                int peer = accept(listener, 0, 0);
                unsigned char header[5] = {0};
                char body[256] = {0};
                recv(peer, header, sizeof header, MSG_WAITALL);
                recv(peer, body, header[3], MSG_WAITALL);
                if (header[4] == 2) { \#(keys.rawValue) }
                const char *answer = strstr(body, "hello")
                    ? "{\"body\":{\"ok\":{\"terminals\":[],\"version\":\#(protocolVersion)}},\"n\":1}"
                    : "{\"body\":{\"error\":\"versionMismatch\"},\"n\":1}";
                unsigned char size[5] = {0, 0, 0, (unsigned char)strlen(answer), 1};
                write(peer, size, sizeof size);
                write(peer, answer, strlen(answer));
                close(peer);
            }
        }

        """#
    }

    /// Confirms the service, and leaves one of its own at the socket, for 20 seconds at most.
    private static func serving(_ keys: Keys) -> String {
        socketCode(keys) + """
        int main(int c, char *v[]) {
            if (c != 2 || strcmp(v[1], "--check-service")) return 0;
            int listener = openSocket();
            if (listener < 0) return 1;
            puts("ok");
            fflush(stdout);
            if (fork()) return 0;
            alarm(20);
            return serve(listener);
        }
        """
    }

    /// With the real stranger. One that hears nothing was not refused.
    @Test(.enabled(if: hasSocket, "the system refused the Unix socket"), arguments: Keys.allCases)
    func `only a service that ends the connection of a stranger, and goes on, is a pass`(keys: Keys) async throws {
        try restore("scripts/probes/stranger.c")
        let result = try await build(window: Self.serving(keys))
        if keys == .endsTheConnection {
            #expect(result.code == 0, "\(result.output)")
        } else {
            #expect(result.code != 0 && result.output.contains("did not answer another program"), "\(result.output)")
            try expectPreviousApp()
        }
    }

    /// The one of the repository, in the place of the one of `init`.
    private func restore(_ path: String) throws {
        let copy = folder.appending(path: path)
        try FileManager.default.removeItem(at: copy)
        try FileManager.default.copyItem(at: Self.repository.appending(path: path), to: copy)
    }

    // MARK: The signals

    /// What the service does with SIGTERM and with SIGUSR1. By itself it leaves with 0 after `idle` seconds. A minute is never
    /// during the check, so how fast this Mac is does not change the answer.
    @Test(.enabled(if: hasSocket, "the system refused the Unix socket"), arguments: [
        ("leave", "leave", 60, nil),
        ("SIG_IGN", "leave", 60, "does not end on SIGTERM"), ("leave", "SIG_IGN", 60, "does not end on SIGUSR1"),
        ("SIG_DFL", "leave", 60, "ends with 143 on SIGTERM"), ("leave", "crash", 60, "ends with 1 on SIGUSR1"),
        // It ends in time and with 0, but not because of the signals.
        ("SIG_IGN", "SIG_IGN", 1, "leaves by itself too soon"),
    ] as [(String, String, Int, String?)])
    func `only a service that ends on both signals is installed`(
        term: String, usr1: String, idle: Int, failure: String?
    ) async throws {
        try restore("scripts/probes/stranger.c")
        try restore("scripts/check-signals.sh")
        let launched = folder.appending(path: "launched")
        let service = Self.socketCode(.endsTheConnection) + """
        static void leave(int number) { _exit(0); }
        __attribute__((unused)) static void crash(int number) { _exit(1); }
        int main(int c, char *v[]) {
            if (c > 1) return 64;
            FILE *launched = fopen("\(launched.path)", "a");
            fprintf(launched, "%d\\n", getpid());
            fclose(launched);
            signal(SIGTERM, \(term));
            signal(SIGUSR1, \(usr1));
            signal(SIGALRM, leave);
            alarm(\(idle));
            int listener = openSocket();
            return listener < 0 ? 1 : serve(listener);
        }
        """
        let result = try await build(window: Self.serving(.endsTheConnection), service: service)
        if let failure {
            #expect(result.code != 0 && result.output.contains("nexo-service: \(failure)"), "\(result.output)")
            #expect(result.output.contains("does not end when asked to; the previous one was kept"), "\(result.output)")
            try expectPreviousApp()
        } else {
            #expect(result.code == 0 && result.output.contains("signals: ok"), "\(result.output)")
        }
        let processes = try String(contentsOf: launched, encoding: .utf8).split(separator: "\n").compactMap { pid_t($0) }
        #expect(processes.count >= 3)
        #expect(processes.allSatisfy { kill($0, 0) != 0 }, "a service was left behind")
    }

    // MARK: System Integrity Protection

    private static let enabled = "System Integrity Protection status: enabled.\n"
    private static let disabled = "System Integrity Protection status: disabled.\n"
    private static let notProved = "bloqueio de bibliotecas NÃO PROVADO nesta máquina"

    @Test(arguments: ["nexo-service", "nexo-mcp", "nexo-cli", "Nexo"])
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

    /// The only test in which this Mac decides: the real library, the real `csrutil` and what the system really keeps out.
    @Test func `this Mac keeps the library out, or says that SIP is disabled`() async throws {
        let result = try await build(loading: nil)
        #expect(result.code == 0, "\(result.output)")
        #expect(result.output.contains("protection: ok") != result.output.contains(Self.notProved), "\(result.output)")
    }

    @Test func `with SIP enabled a library that stays out is a pass`() async throws {
        try replaceCsrutil(answer: Self.enabled)
        let result = try await build()
        #expect(result.code == 0 && !result.output.contains(Self.notProved), "\(result.output)")
        #expect(result.output.contains("protection: ok"), "\(result.output)")
    }

    @Test func `with SIP disabled the library is said not to be proved, and never a pass`() async throws {
        try replaceCsrutil(answer: Self.disabled)
        var result = try await build(loading: ["Nexo", "nexo-service", "nexo-mcp", "nexo-cli"])
        #expect(result.code == 0, "\(result.output)")
        #expect(result.output.contains(Self.notProved) && !result.output.contains("protection: ok"), "\(result.output)")

        // The fourth part still runs.
        try "int main(void) { return 0; }".write(to: stranger, atomically: true, encoding: .utf8)
        result = try await build(loading: ["Nexo", "nexo-service", "nexo-mcp", "nexo-cli"])
        #expect(result.code != 0 && result.output.contains("another program gets more"), "\(result.output)")
    }

    @Test func `with SIP disabled the signature and the options still count`() async throws {
        try replaceCsrutil(answer: Self.disabled)
        var result = try await build(accepting: "--store", loading: ["Nexo", "nexo-service", "nexo-mcp", "nexo-cli"])
        #expect(result.code != 0 && result.output.contains("nexo-service: takes --store"), "\(result.output)")
        try expectPreviousApp()

        result = try await build(loading: ["Nexo", "nexo-service", "nexo-mcp", "nexo-cli"])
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
