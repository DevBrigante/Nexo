#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
@testable import NexoUI
import Testing

@Suite(.timeLimit(.minutes(2)))
struct AgentConnectionLogicTests {
    // MARK: Test Fixture

    private final class TempSandbox: @unchecked Sendable {
        let root: URL
        let home: URL
        let dataBase: URL
        let binDir: URL
        let logFile: URL
        let helperURL: URL

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appending(path: "nexo-agent-test-\(UUID().uuidString)", directoryHint: .isDirectory)
            home = root.appending(path: "home with spaces", directoryHint: .isDirectory)
            dataBase = home
                .appending(path: "Library", directoryHint: .isDirectory)
                .appending(path: "Application Support", directoryHint: .isDirectory)
                .appending(path: "Nexo", directoryHint: .isDirectory)
            binDir = root.appending(path: "bin", directoryHint: .isDirectory)
            logFile = root.appending(path: "invocations.log", directoryHint: .notDirectory)
            helperURL = root
                .appending(path: "Nexo.app/Contents/MacOS/nexo-mcp", directoryHint: .notDirectory)

            let fm = FileManager.default
            try fm.createDirectory(at: home, withIntermediateDirectories: true)
            try fm.createDirectory(at: dataBase, withIntermediateDirectories: true)
            try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: helperURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = try Self.writeExecutableAtomically(
                at: helperURL,
                content: "#!/bin/sh\nexit 0\n"
            )
        }

        deinit {
            // Ensure any chmod 0500/0000 items used in failure tests become readable/writable before cleanup.
            restorePermissions(under: root)
            try? FileManager.default.removeItem(at: root)
        }

        func paths(
            channel: AgentChannelIdentity = .production,
            helperPath: String? = nil,
            appVersion: String = "1.2.3",
            trailingSlashHome: Bool = false
        ) -> AgentChannelPaths {
            let homePath = AgentTextSanitizer.stripTrailingSlash(home.path(percentEncoded: false))
            return AgentChannelPaths(
                channel: channel,
                dataBase: dataBase,
                home: trailingSlashHome ? homePath + "/" : homePath,
                mcpHelperPath: helperPath ?? helperURL.path(percentEncoded: false),
                appVersion: appVersion
            )
        }

        func runner() -> SystemAgentCLIRunner {
            SystemAgentCLIRunner(fixedSearchPaths: [AgentTextSanitizer.stripTrailingSlash(binDir.path(percentEncoded: false))])
        }

        @discardableResult
        func installScript(named name: String, in directory: URL? = nil, body: String) throws -> URL {
            let dir = directory ?? binDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appending(path: name, directoryHint: .notDirectory)
            return try Self.writeExecutableAtomically(
                at: file,
                content: "#!/bin/sh\nexport PATH=\"/usr/bin:/bin:$PATH\"\n" + body + "\n"
            )
        }

        private static func writeExecutableAtomically(at file: URL, content: String) throws -> URL {
            let targetPath = AgentTextSanitizer.stripTrailingSlash(file.path(percentEncoded: false))
            let tempPath = targetPath + ".\(UUID().uuidString).tmp"
            let script = Data(content.utf8)
            // Use O_CLOEXEC + fsync + close before atomic rename so parallel spawns never hit ETXTBSY on Linux.
            let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o755)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            script.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    #if canImport(Darwin)
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    #else
                    let n = Glibc.write(fd, base.advanced(by: written), raw.count - written)
                    #endif
                    if n <= 0 { break }
                    written += n
                }
            }
            _ = fchmod(fd, 0o755)
            _ = fsync(fd)
            guard close(fd) == 0 else {
                _ = unlink(tempPath)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard rename(tempPath, targetPath) == 0 else {
                _ = unlink(tempPath)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return file
        }

        func writeFile(_ url: URL, text: String) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }

        func readLog() -> [String] {
            guard let text = try? String(contentsOf: logFile, encoding: .utf8) else { return [] }
            return text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty }
        }

        /// Writes real Claude Code 2.1.358 settings + known_marketplaces without trailing slashes.
        func writeClaudeInstalledFiles(paths: AgentChannelPaths, enabled: Bool = true) throws {
            let pluginPath = paths.claudePluginPath
            let name = paths.channel.claudeMarketplaceName
            let spec = paths.channel.claudePluginSpec
            let settingsJSON = """
            {"extraKnownMarketplaces":{"\(name)":{"source":{"source":"directory","path":"\(pluginPath)"}}},"enabledPlugins":{"\(spec)":\(enabled ? "true" : "false")}}
            """
            let knownJSON = """
            {"\(name)":{"source":{"source":"directory","path":"\(pluginPath)"},"installLocation":"\(pluginPath)"}}
            """
            try writeFile(paths.claudeSettingsFile, text: settingsJSON + "\n")
            try writeFile(paths.claudeKnownMarketplacesFile, text: knownJSON + "\n")
        }

        /// Writes real agy 1.6.5 installed plugin copy + import_manifest.json.
        func writeAntigravityInstalledFiles(paths: AgentChannelPaths) throws {
            try AgentPluginWriter.writeAntigravityPlugin(paths: paths)
            let installed = paths.antigravityInstalledPluginFolder
            try FileManager.default.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: installed.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: installed)
            }
            try FileManager.default.copyItem(at: paths.antigravityPluginDirectory, to: installed)
            let manifest = """
            {"imports":[{"name":"\(paths.channel.pluginName)","source":"antigravity","importedAt":"2026-01-01T00:00:00Z","components":["mcpServers"]}]}
            """
            try writeFile(paths.antigravityImportManifestFile, text: manifest + "\n")
        }

        private func restorePermissions(under directory: URL) {
            let rootPath = AgentTextSanitizer.stripTrailingSlash(directory.path(percentEncoded: false))
            chmod(rootPath, 0o700)
            guard let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: nil, options: []
            ) else { return }
            for case let url as URL in enumerator {
                var info = stat()
                let path = AgentTextSanitizer.stripTrailingSlash(url.path(percentEncoded: false))
                if lstat(path, &info) == 0 {
                    let kind = info.st_mode & S_IFMT
                    if kind == S_IFDIR {
                        chmod(path, 0o700)
                    } else if kind == S_IFREG {
                        chmod(path, 0o600)
                    }
                }
            }
        }
    }

    // MARK: Sanitizer & Version Policy

    @Test func `sanitizer strips ANSI escapes, control chars, bidi overrides, trailing slashes, and quotes shell paths`() {
        let dirty = "\u{1B}[31mimport_manifest.json:\u{1B}[0m \u{1B}]0;evil title\u{07}permission\t\u{202E}denied\r\nline 2"
        #expect(AgentTextSanitizer.sanitize(dirty) == "import_manifest.json: permission denied line 2")
        #expect(AgentTextSanitizer.stripTrailingSlash("/tmp/foo///") == "/tmp/foo")
        #expect(AgentTextSanitizer.stripTrailingSlash("/") == "/")
        #expect(AgentTextSanitizer.posixSingleQuoted("/Apps/Bob's Nexo.app/nexo-mcp")
            == "'/Apps/Bob'\\''s Nexo.app/nexo-mcp'")
        #expect(AgentTextSanitizer.shellDisplayPath("/tmp/sample-user/Library/Application Support/Nexo/plugins/claude/", home: "/tmp/sample-user/")
            == "~/Library/Application\\ Support/Nexo/plugins/claude")
        #expect(AgentTextSanitizer.shellDisplayPath("/tmp/sample-user-other/app/", home: "/tmp/sample-user")
            == "/tmp/sample-user-other/app")
    }

    @Test func `version policy classifies supported, too old, and unrecognized versions`() {
        #expect(AgentVersionPolicy.evaluate(.claudeCode, versionOutput: "2.1.358 (Claude Code)") == .supported(.init(major: 2, minor: 1, patch: 358)))
        #expect(AgentVersionPolicy.evaluate(.claudeCode, versionOutput: "1.9.0") == .tooOld(.init(major: 1, minor: 9, patch: 0)))
        #expect(AgentVersionPolicy.evaluate(.claudeCode, versionOutput: "3.0.0") == .unrecognized("3.0.0"))
        #expect(AgentVersionPolicy.evaluate(.antigravity, versionOutput: "agy 1.6.5") == .supported(.init(major: 1, minor: 6, patch: 5)))
        #expect(AgentVersionPolicy.evaluate(.antigravity, versionOutput: "0.9.1") == .tooOld(.init(major: 0, minor: 9, patch: 1)))
        #expect(AgentVersionPolicy.evaluate(.antigravity, versionOutput: "2.0.0") == .unrecognized("2.0.0"))
        #expect(AgentVersionPolicy.evaluate(.codex, versionOutput: "codex-cli 0.180.0") == .supported(.init(major: 0, minor: 180, patch: 0)))
        #expect(AgentVersionPolicy.evaluate(.codex, versionOutput: "codex-cli 0.179.3") == .tooOld(.init(major: 0, minor: 179, patch: 3)))
        #expect(AgentVersionPolicy.evaluate(.codex, versionOutput: "1.0.0") == .unrecognized("1.0.0"))
        #expect(AgentVersionPolicy.evaluate(.claudeCode, versionOutput: "unexpected") == .unrecognized("unexpected"))
    }

    // MARK: Review Item 1 — Trailing Slashes & Real CLI Formats

    @Test func `paths, commands, display commands, and ownership strip trailing slashes and match real CLI formats`() async throws {
        let box = try TempSandbox()
        let paths = box.paths(
            helperPath: box.helperURL.path(percentEncoded: false) + "/",
            trailingSlashHome: true
        )
        #expect(!paths.claudePluginPath.hasSuffix("/"))
        #expect(!paths.antigravityPluginPath.hasSuffix("/"))
        #expect(!paths.antigravityInstalledPluginPath.hasSuffix("/"))
        #expect(!paths.cleanMCPHelperPath.hasSuffix("/"))

        let settingsPath = paths.claudeSettingsFile.path(percentEncoded: false)
        let knownPath = paths.claudeKnownMarketplacesFile.path(percentEncoded: false)
        let logPath = box.logFile.path(percentEncoded: false)

        // Fake claude records Claude Code 2.1.358 format (no trailing slash, known_marketplaces, {} after removal).
        try box.installScript(named: "claude", body: """
        printf 'CMD:%s\\n' "$*" >> "\(logPath)"
        if [ "$1" = "--version" ]; then printf '2.1.358 (Claude Code)\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "add" ]; then
            mkdir -p "$(dirname "\(settingsPath)")" "$(dirname "\(knownPath)")"
            printf '{"extraKnownMarketplaces":{"nexo-local":{"source":{"source":"directory","path":"%s"}}}}\\n' "$4" > "\(settingsPath)"
            printf '{"nexo-local":{"source":{"source":"directory","path":"%s"},"installLocation":"%s"}}\\n' "$4" "$4" > "\(knownPath)"
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            printf '{"extraKnownMarketplaces":{"nexo-local":{"source":{"source":"directory","path":"%s"}}},"enabledPlugins":{"%s":true}}\\n' "\(paths.claudePluginPath)" "$3" > "\(settingsPath)"
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "uninstall" ]; then
            printf '{"extraKnownMarketplaces":{"nexo-local":{"source":{"source":"directory","path":"%s"}}},"enabledPlugins":{}}\\n' "\(paths.claudePluginPath)" > "\(settingsPath)"
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "remove" ]; then
            printf '{"extraKnownMarketplaces":{},"enabledPlugins":{}}\\n' > "\(settingsPath)"
            printf '{}\\n' > "\(knownPath)"
            exit 0
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installClaude(let plan)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected installClaude confirmation")
            return
        }
        // Command and display path never carry a trailing slash.
        #expect(plan.commands[0] == ["plugin", "marketplace", "add", paths.claudePluginPath])
        #expect(!plan.commands[0][3].hasSuffix("/"))
        #expect(!plan.displayCommands[1].hasSuffix("/"))

        #expect(await service.executeInstall(confirmed: plan) == .finished(.ready(justInstalled: true)))
        #expect(await service.discover().first?.status == .ready(justInstalled: false))

        // Ownership matches even if a recorded path carries a trailing slash.
        let slashSettings = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(paths.claudePluginPath)/\"}}},\"enabledPlugins\":{\"nexo@nexo-local\":true}}\n"
        try box.writeFile(paths.claudeSettingsFile, text: slashSettings)
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .ready)

        // Uninstall leaves empty `{}` maps like real Claude Code 2.1.358 and inspects as `.notInstalled`.
        #expect(await service.executeUninstall(for: .claudeCode) == .notInstalled())
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .notInstalled)
    }

    // MARK: Review Item 2 — lstat Without Trailing Slash & Symlinked Dotfiles Ancestors

    @Test func `antigravity ownership allows symlinked dotfiles ancestor and rejects symlink target without trailing slash`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()

        // Symlinked ancestor `~/.gemini/config` -> dotfiles folder (common dotfiles setup).
        let dotfilesConfig = box.root.appending(path: "dotfiles/gemini-config", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dotfilesConfig, withIntermediateDirectories: true)
        let geminiDir = box.home.appending(path: ".gemini", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: geminiDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: geminiDir.appending(path: "config", directoryHint: .isDirectory),
            withDestinationURL: dotfilesConfig
        )

        try box.writeAntigravityInstalledFiles(paths: paths)
        #expect(AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .ready)

        // Now replace the plugin folder itself with a symlink pointing to a real folder with valid Nexo JSON.
        let preciousTarget = box.root.appending(path: "precious-folder", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: paths.antigravityInstalledPluginFolder, to: preciousTarget)
        try box.writeFile(preciousTarget.appending(path: "keep.txt"), text: "precious")
        try FileManager.default.createSymbolicLink(
            atPath: paths.antigravityInstalledPluginPath,
            withDestinationPath: preciousTarget.path(percentEncoded: false)
        )

        // lstat MUST NOT follow the symlink (must strip trailing slash before lstat).
        #expect(!AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .foreignConflict)
        #expect(!AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths))
        #expect(FileManager.default.fileExists(atPath: preciousTarget.appending(path: "keep.txt").path(percentEncoded: false)))
    }

    // MARK: Review Item 3 — settings.json Symlinks & Unreadable Config Separation

    @Test func `settings.json follows symlinks and unreadable config blocks install and remove with exact design copy`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let logPath = box.logFile.path(percentEncoded: false)

        try box.installScript(named: "claude", body: """
        printf '%s\\n' "$*" >> "\(logPath)"
        if [ "$1" = "--version" ]; then printf '2.1.358\\n'; exit 0; fi
        exit 0
        """)

        // 1. Symlinked settings.json is followed on read.
        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        let realSettings = box.root.appending(path: "dotfiles/claude-settings.json", directoryHint: .notDirectory)
        let validJSON = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(paths.claudePluginPath)\"}}},\"enabledPlugins\":{\"nexo@nexo-local\":true}}\n"
        try box.writeFile(realSettings, text: validJSON)
        try FileManager.default.createDirectory(at: paths.claudeSettingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.claudeSettingsFile, withDestinationURL: realSettings)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .ready)

        // 2. JSON with comments -> `.configUnreadable`, NOT `.notInstalled`, blocks install & remove.
        try box.writeFile(realSettings, text: "// user comment\n{\"model\":\"sonnet\"}\n")
        let commentInspection = AgentDiskInspector.inspect(.claudeCode, paths: paths)
        #expect(commentInspection.diskState == .configUnreadable(file: "~/.claude/settings.json"))

        let discovered = await service.discover()
        #expect(discovered.first?.status == .configUnreadable(file: "~/.claude/settings.json"))

        let presentation = AgentRowPresentation.make(from: discovered[0], paths: paths)
        #expect(presentation.noteText == "Não deu para ler ~/.claude/settings.json. Nada mudou. Confira o arquivo e abra o painel de novo.")
        #expect(presentation.noteTone == .failure)
        #expect(presentation.primaryAction == nil)
        #expect(presentation.statusText == nil)

        #expect(await service.prepareInstall(for: .claudeCode) == .blocked(.configUnreadable(file: "~/.claude/settings.json")))
        #expect(await service.executeUninstall(for: .claudeCode) == .configUnreadable(file: "~/.claude/settings.json"))
        // No install or uninstall command ever ran.
        #expect(box.readLog().allSatisfy { $0 == "--version" })

        // 3. Permission denied on settings.json (when non-root) -> `.configUnreadable`.
        if geteuid() != 0 {
            try box.writeFile(realSettings, text: validJSON)
            chmod(realSettings.path(percentEncoded: false), 0o000)
            #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .configUnreadable(file: "~/.claude/settings.json"))
            chmod(realSettings.path(percentEncoded: false), 0o600)
        }

        // 4. Corrupted known_marketplaces.json also blocks safely.
        try box.writeFile(realSettings, text: validJSON)
        try box.writeFile(paths.claudeKnownMarketplacesFile, text: "{ broken json")
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .configUnreadable(file: "~/.claude/plugins/known_marketplaces.json"))
        #expect(await service.prepareInstall(for: .claudeCode) == .blocked(.configUnreadable(file: "~/.claude/plugins/known_marketplaces.json")))
    }

    // MARK: Review Item 4 — Login + Interactive Shell PATH Probe

    @Test func `runner probes login interactive shell with markers, terminal env, working directory, absolute paths, and timeout salvage`() async throws {
        let box = try TempSandbox()
        let homePath = AgentTextSanitizer.stripTrailingSlash(box.home.path(percentEncoded: false))
        let probeLog = box.root.appending(path: "shell-probe.log", directoryHint: .notDirectory)

        // Fake shell verifying flags (-l -i -c), env (USER, LOGNAME, HOME), cwd == home, null stdin,
        // and printing noisy rc output around markers + relative and trailing-slash entries.
        let fakeShell = try box.installScript(named: "fake-shell", in: box.root, body: """
        printf 'FLAGS:%s|%s|%s\\n' "$1" "$2" "$3" > "\(probeLog.path(percentEncoded: false))"
        printf 'ENV:%s|%s|%s\\n' "$HOME" "$USER" "$LOGNAME" >> "\(probeLog.path(percentEncoded: false))"
        printf 'PWD:%s\\n' "$(pwd)" >> "\(probeLog.path(percentEncoded: false))"
        if [ -t 0 ]; then printf 'STDIN:tty\\n' >> "\(probeLog.path(percentEncoded: false))"; else printf 'STDIN:notty\\n' >> "\(probeLog.path(percentEncoded: false))"; fi
        printf 'Welcome to interactive shell!\\n'
        PATH="relative/bin:/opt/nexo-custom/bin/:/opt/nexo-custom/bin:/usr/local/bin" /bin/sh -c "$4"
        """)

        let runner = SystemAgentCLIRunner(shellPathOverride: fakeShell.path(percentEncoded: false), shellProbeTimeout: .seconds(5))
        let paths = await runner.searchPaths(home: homePath)

        #expect(paths.contains("/opt/nexo-custom/bin"))
        #expect(!paths.contains("relative/bin"))
        #expect(!paths.contains("/opt/nexo-custom/bin/"))
        #expect(paths.filter { $0 == "/opt/nexo-custom/bin" }.count == 1)
        #expect(paths.allSatisfy { $0.hasPrefix("/") && !$0.hasSuffix("/") })

        let logLines = try String(contentsOf: probeLog, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(logLines.contains("FLAGS:-l|-i|-c"))
        #expect(logLines.contains { $0.hasPrefix("ENV:\(homePath)|") && !$0.hasSuffix("||") })
        // The shell says the real folder, and the temporary one of macOS is behind a link.
        let realHome = realpath(homePath, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        }
        #expect(try logLines.contains("PWD:\(#require(realHome))"))
        #expect(logLines.contains("STDIN:notty"))

        // Slow shell that prints markers + PATH and then hangs -> salvaged on timeout!
        let hangingShell = try box.installScript(named: "hanging-shell", in: box.root, body: """
        PATH="/opt/salvaged-bin:/usr/bin" /bin/sh -c "$4"
        sleep 10
        """)
        let salvageRunner = SystemAgentCLIRunner(shellPathOverride: hangingShell.path(percentEncoded: false), shellProbeTimeout: .milliseconds(300))
        let salvaged = await salvageRunner.searchPaths(home: homePath)
        #expect(salvaged.contains("/opt/salvaged-bin"))
    }

    // MARK: Review Item 5 — Child Exit Code Wins When Grandchild Holds Pipes Open

    @Test func `runner returns child exit code promptly even when grandchild holds pipes open`() async throws {
        let box = try TempSandbox()
        let runner = box.runner()
        let env = SystemAgentCLIRunner.commandEnvironment(
            home: box.home.path(percentEncoded: false),
            paths: [box.binDir.path(percentEncoded: false), "/usr/bin", "/bin"]
        )

        let pidsFile = box.root.appending(path: "grandchild.pids", directoryHint: .notDirectory)
        defer {
            if let text = try? String(contentsOf: pidsFile, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    if let pid = pid_t(line) { _ = kill(pid, SIGKILL) }
                }
            }
        }

        let okWithGrandchild = try box.installScript(named: "ok-grandchild", body: """
        (sleep 5) &
        printf '%s\\n' "$!" >> "\(pidsFile.path(percentEncoded: false))"
        printf 'done\\n'
        exit 0
        """)
        let clock = ContinuousClock()
        let start = clock.now
        let okResult = try await runner.run(
            executable: okWithGrandchild.path(percentEncoded: false),
            arguments: [],
            environment: env,
            workingDirectory: box.home.path(percentEncoded: false),
            timeout: .seconds(5),
            outputLimit: 4096
        )
        #expect(okResult.exitCode == 0)
        #expect(okResult.stdout.contains("done"))
        #expect(clock.now - start < .seconds(3))

        let failWithGrandchild = try box.installScript(named: "fail-grandchild", body: """
        (sleep 5) &
        printf '%s\\n' "$!" >> "\(pidsFile.path(percentEncoded: false))"
        printf 'broken pipe\\n' >&2
        exit 1
        """)
        let failResult = try await runner.run(
            executable: failWithGrandchild.path(percentEncoded: false),
            arguments: [],
            environment: env,
            workingDirectory: box.home.path(percentEncoded: false),
            timeout: .seconds(5),
            outputLimit: 4096
        )
        #expect(failResult.exitCode == 1)
        #expect(failResult.stderr.contains("broken pipe"))
    }

    // MARK: Runner Bounds & Argument Safety

    @Test func `runner passes hostile arguments literally and enforces timeout and output limit`() async throws {
        let box = try TempSandbox()
        let runner = box.runner()
        let logPath = box.logFile.path(percentEncoded: false)

        let echoScript = try box.installScript(named: "echo-args", body: """
        for arg in "$@"; do
            printf 'ARG:%s\\n' "$arg" >> "\(logPath)"
        done
        printf 'ok\\n'
        """)
        let env = SystemAgentCLIRunner.commandEnvironment(
            home: box.home.path(percentEncoded: false),
            paths: [box.binDir.path(percentEncoded: false), "/usr/bin", "/bin"]
        )
        let hostileArgs = ["dir with space", "semi;touch \(box.root.path)/pwned", "\"quoted\"", "-leading-dash", "acento_çã"]
        let result = try await runner.run(
            executable: echoScript.path(percentEncoded: false),
            arguments: hostileArgs,
            environment: env,
            workingDirectory: box.home.path(percentEncoded: false),
            timeout: .seconds(5),
            outputLimit: 4096
        )
        #expect(result.exitCode == 0)
        #expect(box.readLog() == hostileArgs.map { "ARG:\($0)" })
        #expect(!FileManager.default.fileExists(atPath: box.root.appending(path: "pwned").path(percentEncoded: false)))

        let slowScript = try box.installScript(named: "slow-cli", body: "sleep 10")
        await #expect(throws: AgentCLIRunFailure.timedOut) {
            _ = try await runner.run(
                executable: slowScript.path(percentEncoded: false),
                arguments: [],
                environment: env,
                workingDirectory: box.home.path(percentEncoded: false),
                timeout: .milliseconds(200),
                outputLimit: 4096
            )
        }

        let floodScript = try box.installScript(named: "flood-cli", body: "head -c 20000 /dev/zero | tr '\\0' 'x'")
        await #expect(throws: AgentCLIRunFailure.outputLimitExceeded) {
            _ = try await runner.run(
                executable: floodScript.path(percentEncoded: false),
                arguments: [],
                environment: env,
                workingDirectory: box.home.path(percentEncoded: false),
                timeout: .seconds(5),
                outputLimit: 1024
            )
        }
    }

    // MARK: Review Item 6 — Disk Truth Re-Read After Every Command

    private final class StubRunner: AgentCLIRunning, @unchecked Sendable {
        let binaries: [String: String]
        let handler: @Sendable (String, [String]) async throws(AgentCLIRunFailure) -> AgentCLIRunResult

        init(
            binaries: [String: String],
            handler: @escaping @Sendable (String, [String]) async throws(AgentCLIRunFailure) -> AgentCLIRunResult
        ) {
            self.binaries = binaries
            self.handler = handler
        }

        func searchPaths(home: String) async -> [String] { ["/stub/bin"] }
        func findExecutable(named name: String, in paths: [String]) -> String? { binaries[name] }
        func run(
            executable: String,
            arguments: [String],
            environment: [String: String],
            workingDirectory: String?,
            timeout: Duration,
            outputLimit: Int
        ) async throws(AgentCLIRunFailure) -> AgentCLIRunResult {
            try await handler(executable, arguments)
        }
    }

    @Test func `disk state decides outcome after every command across timeout, nonzero exit, silent zero exit, external removal, and failed reinstall`() async throws {
        // (a) Claude install wrote settings and then timed out -> ready!
        do {
            let box = try TempSandbox()
            let paths = box.paths()
            let runner = StubRunner(binaries: ["claude": "/stub/claude"]) { _, args throws(AgentCLIRunFailure) -> AgentCLIRunResult in
                if args == ["--version"] { return .init(exitCode: 0, stdout: "2.1.358\n", stderr: "") }
                if args.prefix(3) == ["plugin", "marketplace", "add"] {
                    let json = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(paths.claudePluginPath)\"}}}}\n"
                    try? box.writeFile(paths.claudeSettingsFile, text: json)
                    return .init(exitCode: 0, stdout: "", stderr: "")
                }
                if args.prefix(2) == ["plugin", "install"] {
                    try? box.writeClaudeInstalledFiles(paths: paths)
                    throw AgentCLIRunFailure.timedOut
                }
                return .init(exitCode: 1, stdout: "", stderr: "")
            }
            let service = AgentConnectionService(paths: paths, runner: runner)
            guard case .confirm(.installClaude(let plan)) = await service.prepareInstall(for: .claudeCode) else {
                Issue.record("expected plan"); return
            }
            #expect(await service.executeInstall(confirmed: plan) == .finished(.ready(justInstalled: true)))
        }

        // (b) Antigravity install wrote folder + manifest and then exited 1 -> ready!
        do {
            let box = try TempSandbox()
            let paths = box.paths()
            let runner = StubRunner(binaries: ["agy": "/stub/agy"]) { _, args in
                if args == ["--version"] { return .init(exitCode: 0, stdout: "agy 1.6.5\n", stderr: "") }
                if args.prefix(2) == ["plugin", "install"] {
                    try? box.writeAntigravityInstalledFiles(paths: paths)
                    return .init(exitCode: 1, stdout: "", stderr: "post-hook warning")
                }
                return .init(exitCode: 1, stdout: "", stderr: "")
            }
            let service = AgentConnectionService(paths: paths, runner: runner)
            guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
                Issue.record("expected plan"); return
            }
            #expect(await service.executeInstall(confirmed: plan) == .finished(.ready(justInstalled: true)))
        }

        // (c) Exited 0 WITHOUT writing -> NOT ready (installFailed) for both Claude and Antigravity.
        do {
            let box = try TempSandbox()
            let paths = box.paths()
            let runner = StubRunner(binaries: ["claude": "/stub/claude", "agy": "/stub/agy"]) { exe, args in
                if args == ["--version"] {
                    return .init(exitCode: 0, stdout: exe.hasSuffix("claude") ? "2.1.358\n" : "agy 1.6.5\n", stderr: "")
                }
                return .init(exitCode: 0, stdout: "ok\n", stderr: "")
            }
            let service = AgentConnectionService(paths: paths, runner: runner)
            guard case .confirm(.installClaude(let cPlan)) = await service.prepareInstall(for: .claudeCode),
                  case .confirm(.installAntigravity(let aPlan)) = await service.prepareInstall(for: .antigravity)
            else { Issue.record("expected plans"); return }

            let cOut = await service.executeInstall(confirmed: cPlan)
            guard case .finished(.installFailed) = cOut else {
                Issue.record("expected claude installFailed when nothing written, got \(cOut)"); return
            }
            let aOut = await service.executeInstall(confirmed: aPlan)
            guard case .finished(.installFailed) = aOut else {
                Issue.record("expected agy installFailed when nothing written, got \(aOut)"); return
            }
        }

        // (d) Claude uninstall removed files and then timed out -> notInstalled.
        do {
            let box = try TempSandbox()
            let paths = box.paths()
            try AgentPluginWriter.writeClaudePlugin(paths: paths)
            try box.writeClaudeInstalledFiles(paths: paths)
            let runner = StubRunner(binaries: ["claude": "/stub/claude"]) { _, args throws(AgentCLIRunFailure) -> AgentCLIRunResult in
                if args == ["--version"] { return .init(exitCode: 0, stdout: "2.1.358\n", stderr: "") }
                if args.prefix(2) == ["plugin", "uninstall"] {
                    try? box.writeFile(paths.claudeSettingsFile, text: "{\"extraKnownMarketplaces\":{},\"enabledPlugins\":{}}\n")
                    try? box.writeFile(paths.claudeKnownMarketplacesFile, text: "{}\n")
                    throw AgentCLIRunFailure.timedOut
                }
                return .init(exitCode: 1, stdout: "", stderr: "")
            }
            let service = AgentConnectionService(paths: paths, runner: runner)
            #expect(await service.executeUninstall(for: .claudeCode) == .notInstalled())
        }

        // (e) Already removed in terminal: agy uninstall exits 1 while disk is already clean -> notInstalled.
        do {
            let box = try TempSandbox()
            let paths = box.paths()
            try box.writeAntigravityInstalledFiles(paths: paths)
            let runner = StubRunner(binaries: ["agy": "/stub/agy"]) { _, args in
                if args.prefix(2) == ["plugin", "uninstall"] {
                    try? FileManager.default.removeItem(at: paths.antigravityInstalledPluginFolder)
                    try? box.writeFile(paths.antigravityImportManifestFile, text: "{\"imports\":null}\n")
                    return .init(exitCode: 1, stdout: "", stderr: "plugin not installed")
                }
                return .init(exitCode: 1, stdout: "", stderr: "")
            }
            let service = AgentConnectionService(paths: paths, runner: runner)
            #expect(await service.executeUninstall(for: .antigravity) == .notInstalled())
        }

        // (f) Reinstall where step 1 (`plugin uninstall`) fails AFTER our folder was refreshed:
        // if disk says `.ready`, trust disk and return `.ready(justInstalled: true)` without running step 2.
        do {
            let box = try TempSandbox()
            let oldPaths = box.paths(helperPath: "/Downloads/Nexo.app/Contents/MacOS/nexo-mcp")
            try AgentPluginWriter.writeClaudePlugin(paths: oldPaths)
            try box.writeClaudeInstalledFiles(paths: oldPaths)

            let movedPaths = box.paths(helperPath: "/Applications/Nexo.app/Contents/MacOS/nexo-mcp")
            let logPath = box.logFile.path(percentEncoded: false)
            try box.installScript(named: "claude", body: """
            printf '%s\\n' "$*" >> "\(logPath)"
            if [ "$1" = "--version" ]; then printf '2.1.358\\n'; exit 0; fi
            if [ "$1" = "plugin" ] && [ "$2" = "uninstall" ]; then
                printf 'locked\\n' >&2
                exit 1
            fi
            exit 0
            """)
            let service = AgentConnectionService(paths: movedPaths, runner: box.runner())
            guard case .confirm(.installClaude(let plan)) = await service.prepareInstall(for: .claudeCode) else {
                Issue.record("expected reinstall plan"); return
            }
            #expect(plan.isReinstall)
            #expect(await service.executeInstall(confirmed: plan) == .finished(.ready(justInstalled: true)))
            // Step 2 (`plugin install`) and `marketplace remove` must NOT have executed.
            let commands = box.readLog()
            #expect(!commands.contains { $0.hasPrefix("plugin install") })
            #expect(!commands.contains { $0.hasPrefix("plugin marketplace remove") })
        }

        // (f2) Reinstall where step 1 (`plugin uninstall`) fails AND leaves disk NOT ready (e.g. plugin folder removed) -> installFailed.
        do {
            let box = try TempSandbox()
            let oldPaths = box.paths(helperPath: "/Downloads/Nexo.app/Contents/MacOS/nexo-mcp")
            try AgentPluginWriter.writeClaudePlugin(paths: oldPaths)
            try box.writeClaudeInstalledFiles(paths: oldPaths)

            let movedPaths = box.paths(helperPath: "/Applications/Nexo.app/Contents/MacOS/nexo-mcp")
            try box.installScript(named: "claude", body: """
            if [ "$1" = "--version" ]; then printf '2.1.358\\n'; exit 0; fi
            if [ "$1" = "plugin" ] && [ "$2" = "uninstall" ]; then
                rm -rf "\(movedPaths.claudePluginPath)"
                printf 'broken uninstall\\n' >&2
                exit 1
            fi
            exit 0
            """)
            let service = AgentConnectionService(paths: movedPaths, runner: box.runner())
            guard case .confirm(.installClaude(let plan)) = await service.prepareInstall(for: .claudeCode) else {
                Issue.record("expected reinstall plan"); return
            }
            guard case .finished(.installFailed) = await service.executeInstall(confirmed: plan) else {
                Issue.record("expected installFailed when disk is not ready after failed reinstall uninstall"); return
            }
        }
    }

    // MARK: Review Item 7 — Antigravity Folder + Manifest, Partial Folder, Reopening After 22

    @Test func `antigravity requires both owned folder and manifest, recognizes partial folder with only plugin.json, and never reports ready after 22`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.installScript(named: "agy", body: "if [ \"$1\" = \"--version\" ]; then printf 'agy 1.6.5\\n'; exit 0; fi; exit 1")

        // 1. Folder containing ONLY plugin.json (no mcp_config.json, no hooks.json) is recognized as ours, NOT foreign and NOT ready.
        let installedDir = paths.antigravityInstalledPluginFolder
        try box.writeFile(
            installedDir.appending(path: "plugin.json"),
            text: "{\"name\":\"nexo\",\"author\":\"Nexo\",\"version\":\"1.0.0\"}\n"
        )
        #expect(AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .antigravityFolderOnly)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        let discoveredPartial = await service.discover()
        guard case .antigravityPartialInstall = discoveredPartial.first?.status else {
            Issue.record("expected antigravityPartialInstall for partial folder, got \(String(describing: discoveredPartial.first?.status))")
            return
        }

        // 2. Complete folder WITH `{"imports": null}` in manifest (as after real agy uninstall) -> NOT ready!
        try box.writeAntigravityInstalledFiles(paths: paths)
        try box.writeFile(paths.antigravityImportManifestFile, text: "{\"imports\":null}\n")
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .antigravityFolderOnly)
        guard case .antigravityPartialInstall = await service.discover().first?.status else {
            Issue.record("reopening with folder but null manifest must NOT report ready")
            return
        }

        // 3. Reopening after 22 (folder present, manifest readable without our plugin) still shows 22, never Pronto.
        try box.writeFile(paths.antigravityImportManifestFile, text: "{\"imports\":[{\"name\":\"other\"}]}\n")
        let after22 = await service.discover()
        guard case .antigravityPartialInstall = after22.first?.status else {
            Issue.record("reopening after 22 must show 22, never ready")
            return
        }
    }

    // MARK: Review Item 9 — Claude Own Folder, Silent Launch Sync, First Write After Yes, Missing Folder

    @Test func `claude app moved uses our folder not cache, syncs silently on launch, delays first write until yes, and flags missing folder`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '2.1.358\\n'; exit 0; fi; exit 0")
        let service = AgentConnectionService(paths: paths, runner: box.runner())

        // 1. First install NEVER writes plugin folder during prepareInstall (only after yes in executeInstall).
        guard case .confirm(.installClaude) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected installClaude"); return
        }
        #expect(!FileManager.default.fileExists(atPath: paths.claudePluginPath))

        // 2. Stale copy in plugins/cache/ is IGNORED when our own folder has current helper.
        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        try box.writeClaudeInstalledFiles(paths: paths)
        let cacheMCP = paths.claudePluginsFolder.appending(path: "cache/nexo-local/nexo/.mcp.json")
        try box.writeFile(cacheMCP, text: "{\"mcpServers\":{\"nexo\":{\"command\":\"/Old/Nexo.app/Contents/MacOS/nexo-mcp\"}}}\n")
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .ready)

        // 3. App moved (our folder has old helper) -> silent sync on launch updates our folder with NO prompt and NO CLI!
        let oldPaths = box.paths(helperPath: "/Downloads/Nexo.app/Contents/MacOS/nexo-mcp", appVersion: "1.0.0")
        try AgentPluginWriter.writeClaudePlugin(paths: oldPaths)
        try box.writeClaudeInstalledFiles(paths: oldPaths)

        let movedPaths = box.paths(helperPath: "/Applications/Nexo.app/Contents/MacOS/nexo-mcp", appVersion: "1.2.3")
        let movedService = AgentConnectionService(paths: movedPaths, runner: box.runner())
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: movedPaths).diskState == .appMoved)
        #expect(movedService.syncInstalledClaudePluginIfNeeded())
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: movedPaths).diskState == .ready)

        // 4. App version bump (same path) also syncs silently on launch.
        let bumpedPaths = box.paths(helperPath: "/Applications/Nexo.app/Contents/MacOS/nexo-mcp", appVersion: "1.3.0")
        let bumpedService = AgentConnectionService(paths: bumpedPaths, runner: box.runner())
        #expect(bumpedService.syncInstalledClaudePluginIfNeeded())
        #expect(AgentDiskInspector.claudePluginVersion(paths: bumpedPaths) == "1.3.0")
        #expect(!bumpedService.syncInstalledClaudePluginIfNeeded())

        // 5. If silent sync fails (folder read-only), discover reports `.appMoved` with "Reinstalar…".
        let movedAgainPaths = box.paths(helperPath: "/Applications/Nexo2.app/Contents/MacOS/nexo-mcp", appVersion: "1.3.0")
        let movedAgainService = AgentConnectionService(paths: movedAgainPaths, runner: box.runner())
        let movedPres = AgentRowPresentation.make(
            from: AgentEntryState(agent: .claudeCode, executablePath: nil, status: .appMoved),
            paths: movedAgainPaths
        )
        #expect(movedPres.primaryAction?.title == "Reinstalar…")
        #expect(movedPres.noteText == "O Nexo mudou de pasta. O auxiliar do Claude Code aponta para o lugar antigo.")
        #expect(await movedAgainService.discover().first?.status == .appMoved)

        // 6. If our plugin folder disappears while settings.json says enabled -> NOT ready, never recreated silently!
        try FileManager.default.removeItem(at: movedPaths.claudePluginDirectory)
        #expect(!movedService.syncInstalledClaudePluginIfNeeded())
        #expect(!FileManager.default.fileExists(atPath: movedPaths.claudePluginPath))
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: movedPaths).diskState == .pluginFolderMissing)
        let missingEntries = await movedService.discover()
        #expect(missingEntries.first?.status == .pluginFolderMissing)
        let missingPres = AgentRowPresentation.make(from: missingEntries[0], paths: movedPaths)
        #expect(missingPres.primaryAction?.title == "Reinstalar…")
        #expect(missingPres.noteText == "Faltam arquivos do auxiliar do Claude Code. Reinstale para voltar a usar.")
        #expect(missingPres.noteTone == .failure)
        #expect(missingPres.statusText != "Pronto")
    }

    // MARK: Claude hooks/hooks.json

    @Test func `claude plugin waits for questions in a Stop hook that runs beside the agent`() throws {
        let box = try TempSandbox()
        let paths = box.paths(helperPath: "/Applications/It's Nexo.app/Contents/MacOS/nexo-mcp")
        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        let file = paths.claudePluginDirectory.appending(path: "\(paths.channel.pluginName)/hooks/hooks.json")
        var info = stat()
        #expect(lstat(file.path(percentEncoded: false), &info) == 0 && info.st_mode & 0o777 == 0o600)
        let root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let events = try #require(root["hooks"] as? [String: Any])
        // One at the start of a session would hold the first message of the person.
        #expect(Array(events.keys) == ["Stop"])
        let handler = try #require(((events["Stop"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?.first)
        #expect(handler["type"] as? String == "command" && handler["asyncRewake"] as? Bool == true)
        #expect(handler["command"] as? String == #"'/Applications/It'\''s Nexo.app/Contents/MacOS/nexo-mcp' claude-hook"#)
        // Without one of its own, the hook would end after ten minutes.
        #expect(try #require(handler["timeout"] as? Int) > 24 * 60 * 60)
    }

    /// A hook runs in the agent of the person, and only gets there with their yes.
    @Test func `a claude plugin from before the hook asks to be reinstalled, and is not changed silently`() async throws {
        let box = try TempSandbox()
        let old = box.paths(appVersion: "1.0.0"), paths = box.paths(appVersion: "1.1.0")
        try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '2.1.358\\n'; exit 0; fi; exit 0")
        try AgentPluginWriter.writeClaudePlugin(paths: old)
        try box.writeClaudeInstalledFiles(paths: old)
        let hooks = paths.claudePluginDirectory.appending(path: "\(paths.channel.pluginName)/hooks", directoryHint: .isDirectory)
        try FileManager.default.removeItem(at: hooks)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        // The rest of it follows the app, and the hook does not come along.
        #expect(service.syncInstalledClaudePluginIfNeeded())
        #expect(!FileManager.default.fileExists(atPath: hooks.path(percentEncoded: false)))
        #expect(AgentDiskInspector.claudePluginVersion(paths: paths) == "1.1.0")
        let entry = try #require(await service.discover().first)
        #expect(entry.status == .claudeOutdated)
        let row = AgentRowPresentation.make(from: entry, paths: paths)
        #expect(row.primaryAction?.action == .reinstall(.claudeCode) && row.noteTone == .warning && row.statusText == nil)
        #expect(row.noteText == "O auxiliar do Claude Code está desatualizado. Reinstale para ele receber perguntas pelo cabo.")
        #expect(row.capabilities.map(\.value) == ["Disponível", "Disponível", "Depois de reinstalar"])
        let inspection = AgentDiskInspector.inspect(.claudeCode, paths: paths)
        #expect(service.buildInstallPlan(for: .claudeCode, executable: "/fake/claude", inspection: inspection).isReinstall)
        // Also with the app in another place.
        let moved = box.paths(helperPath: "/Applications/Nexo2.app/Contents/MacOS/nexo-mcp")
        let there = AgentConnectionService(paths: moved, runner: box.runner())
        #expect(try #require(await there.discover().first).status == .claudeOutdated)
        // A hook that cannot be read is another thing.
        try box.writeFile(hooks.appending(path: "hooks.json"), text: "{}")
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .pluginFolderMissing)

        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .ready)
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: moved).diskState == .appMoved)
    }

    @Test func `while the hook is missing, the panel says that questions come after installing again`() async throws {
        let box = try TempSandbox(), paths = box.paths()
        try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '2.1.358\\n'; exit 0; fi; exit 1")
        try AgentPluginWriter.writeClaudePlugin(paths: paths, hasQuestionHook: false)
        try box.writeClaudeInstalledFiles(paths: paths)
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        var entry = try #require(await service.discover().first)
        #expect(entry.status == .claudeOutdated && entry.lacksQuestionHook)
        func receives() -> String? { AgentRowPresentation.make(from: entry, paths: paths).capabilities.last?.value }
        // What the panel shows of it while it is tried, and when that fails.
        for status in [AgentInstallStatus.claudeOutdated, .preparing, .installing, .installFailed(message: "x", detail: nil)] {
            entry.status = status
            #expect(receives() == "Depois de reinstalar")
        }
        entry.status = .versionTooOld(isInstalled: true)
        #expect(receives() == "Não disponível nesta versão")
        entry.status = .disabledByUser
        #expect(receives() == "Em pausa")
        // One that failed with the hook in place promises what it did before.
        entry.status = .installFailed(message: "x", detail: nil)
        entry.lacksQuestionHook = false
        #expect(receives() == "Disponível")

        // The rest of the plugin may be damaged too.
        let folder = paths.claudePluginDirectory.appending(path: paths.channel.pluginName, directoryHint: .isDirectory)
        try FileManager.default.removeItem(at: folder.appending(path: ".mcp.json"))
        let damaged = AgentDiskInspector.inspect(.claudeCode, paths: paths)
        #expect(damaged.diskState == .pluginFolderMissing && !damaged.hasQuestionHook)
        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).hasQuestionHook)
        #expect(try #require(await service.discover().first).lacksQuestionHook == false)
    }

    @Test func `the disk says whether the hook is missing, whatever the CLI answers`() async throws {
        let box = try TempSandbox(), paths = box.paths()
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        let script = box.binDir.appending(path: "claude")
        func answer(_ body: String) throws { try box.installScript(named: "claude", body: body) }
        func row(_ entry: AgentEntryState) -> String? {
            AgentRowPresentation.make(from: entry, paths: paths).capabilities.last?.value
        }
        /// When the panel opens, and when the person asks for the version again.
        func looks() async throws -> [AgentEntryState] {
            [try #require(await service.discover().first), await service.recheckAgent(.claudeCode)]
        }
        let silent = "exit 1", known = "printf '2.1.358\\n'", unknown = "printf '3.0.0\\n'"

        // Not installed, there is nothing to install again.
        try answer(silent)
        #expect(try await looks().allSatisfy { $0.status == .versionCheckFailed && !$0.lacksQuestionHook })

        try AgentPluginWriter.writeClaudePlugin(paths: paths, hasQuestionHook: false)
        try box.writeClaudeInstalledFiles(paths: paths)
        #expect(try await looks().allSatisfy { $0.status == .versionCheckFailed && row($0) == "Depois de reinstalar" })
        try answer(unknown)
        #expect(try await looks().allSatisfy {
            $0.status == .versionUnrecognized(isInstalled: true) && $0.lacksQuestionHook && row($0) == "Em pausa"
        })
        try answer(known)
        #expect(try await looks().allSatisfy { $0.status == .claudeOutdated && row($0) == "Depois de reinstalar" })
        try FileManager.default.removeItem(at: script)
        let missing = await service.recheckAgent(.claudeCode)
        #expect(missing.status == .cliMissing && row(missing) == "Depois de reinstalar")

        // Turned off by the person, or with a file of the Claude Code that nobody can read.
        try answer(known)
        try box.writeClaudeInstalledFiles(paths: paths, enabled: false)
        #expect(try await looks().allSatisfy { $0.lacksQuestionHook && row($0) == "Em pausa" })
        try box.writeFile(paths.claudeSettingsFile, text: "{")
        #expect(try await looks().allSatisfy { row($0) == "Depois de reinstalar" })
        try box.writeClaudeInstalledFiles(paths: paths)

        // Nexo only puts the hook there for a version that it wakes, and takes it away from one that it does not.
        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        try answer(silent)
        #expect(try await looks().allSatisfy { $0.status == .versionCheckFailed && row($0) == "Disponível" })
        try answer(unknown)
        #expect(try await looks().allSatisfy { !$0.lacksQuestionHook && row($0) == "Em pausa" })

        // Without its folder the plugin has no hook either.
        try FileManager.default.removeItem(at: paths.claudePluginDirectory)
        try answer(known)
        #expect(try await looks().allSatisfy { $0.status == .pluginFolderMissing && row($0) == "Depois de reinstalar" })
    }

    @Test func `only a Claude Code that a hook wakes takes questions`() {
        func takes(_ agent: AgentCLIKind, _ patch: Int) -> Bool {
            AgentVersionPolicy.takesQuestions(agent, AgentCLIVersion(major: 2, minor: 1, patch: patch))
        }
        #expect(!takes(.claudeCode, 68) && takes(.claudeCode, 69) && takes(.claudeCode, 358))
        #expect(takes(.codex, 0) && !takes(.antigravity, 358))
    }

    /// An older one would not know what `asyncRewake` is, and would hold the end of each turn for the hook.
    @Test func `an older Claude Code gets the plugin without the hook, and the panel promises no questions`() async throws {
        let box = try TempSandbox(), paths = box.paths()
        func use(_ version: String) throws {
            try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '\(version)\\n'; exit 0; fi; exit 0")
        }
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        func receiving() async throws -> (status: AgentInstallStatus, value: String?, others: [String]) {
            let entry = try #require(await service.discover().first)
            let values = AgentRowPresentation.make(from: entry, paths: paths).capabilities.map(\.value)
            return (entry.status, values.last, values.dropLast())
        }
        let hooks = paths.claudePluginDirectory.appending(path: "\(paths.channel.pluginName)/hooks/hooks.json").path(percentEncoded: false)
        try use("2.1.68")
        guard case .confirm(.installClaude(let plan)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("nothing to confirm")
            return
        }
        #expect(!plan.hasQuestionHook)
        try box.writeClaudeInstalledFiles(paths: paths)
        // The files that this program would write are already there, and so it asks again before it does anything.
        guard case .changedNeedsReconfirmation(.installClaude(let again)) = await service.executeInstall(confirmed: plan) else {
            Issue.record("went on with another plan")
            return
        }
        #expect(await service.executeInstall(confirmed: again) == .finished(.ready(justInstalled: true)))
        #expect(!FileManager.default.fileExists(atPath: hooks))
        var row = try await receiving()
        #expect(row.status == .ready(justInstalled: false) && row.value == "Não disponível nesta versão")
        #expect(row.others == ["Disponível", "Disponível"])

        // With a newer one there is something to install again.
        try use("2.1.69")
        row = try await receiving()
        #expect(row.status == .claudeOutdated && row.value == "Depois de reinstalar")
        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        #expect(try await receiving().status == .ready(justInstalled: false))

        // And one that goes back does not stay with a hook that would hold it.
        try use("2.1.68")
        #expect(try await receiving().status == .ready(justInstalled: false))
        #expect(!FileManager.default.fileExists(atPath: hooks))
    }

    // MARK: Review Item 12 — Antigravity hooks.json & Shell Quoting

    @Test func `antigravity writes hooks.json with SessionStart, Stop, timeout 5, and single-quote shell escaping`() async throws {
        let box = try TempSandbox()
        let trickyDir = box.root.appending(path: "Bob's Nexo.app/Contents/MacOS", directoryHint: .isDirectory)
        let hookLog = box.root.appending(path: "hook-args.log", directoryHint: .notDirectory)
        let trickyHelper = try box.installScript(named: "nexo-mcp", in: trickyDir, body: """
        printf '%s\\n' "$*" > "\(hookLog.path(percentEncoded: false))"
        """)

        let paths = box.paths(channel: .staging, helperPath: trickyHelper.path(percentEncoded: false))
        try AgentPluginWriter.writeAntigravityPlugin(paths: paths)

        let hooksFile = paths.antigravityPluginDirectory.appending(path: "hooks.json")
        var fileStat = stat()
        #expect(lstat(hooksFile.path(percentEncoded: false), &fileStat) == 0)
        #expect((fileStat.st_mode & 0o777) == 0o600)

        let data = try Data(contentsOf: hooksFile)
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let definition = try #require(root["nexo-staging"] as? [String: Any])
        let sessionStart = try #require(definition["SessionStart"] as? [[String: Any]])
        let stop = try #require(definition["Stop"] as? [[String: Any]])
        #expect(sessionStart.count == 1)
        #expect(stop.count == 1)

        let expectedCommand = AgentTextSanitizer.posixSingleQuoted(paths.cleanMCPHelperPath) + " antigravity-hook"
        for event in [sessionStart[0], stop[0]] {
            #expect(event["type"] as? String == "command")
            #expect(event["command"] as? String == expectedCommand)
            #expect(event["timeout"] as? Int == 5)
        }

        // Verify a real `/bin/sh -c` executes the escaped hook command with spaces and single quotes.
        let runner = box.runner()
        let result = try await runner.run(
            executable: "/bin/sh",
            arguments: ["-c", expectedCommand],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: box.home.path(percentEncoded: false),
            timeout: .seconds(5),
            outputLimit: 4096
        )
        #expect(result.exitCode == 0)
        #expect(try String(contentsOf: hookLog, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == "antigravity-hook")
    }

    // MARK: "Pode esperar" Items — VoiceOver 22, Mixed-File Foreign Conflict, Non-Responding Version, Disabled By User

    @Test func `voiceOver in 22 reads folder leftover and error, mixed foreign marketplace is foreign, silent version fails cleanly, and disabled plugin shows Em pausa`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()

        // 1. VoiceOver in 22 reads BOTH that the folder remained AND the agy error.
        let pres22 = AgentRowPresentation.make(
            from: AgentEntryState(
                agent: .antigravity,
                executablePath: nil,
                status: .antigravityPartialInstall(folderPath: paths.antigravityInstalledPluginPath, detail: "manifest locked")
            ),
            paths: paths
        )
        #expect(pres22.accessibilitySummary.contains("a pasta do Nexo não pôde ser apagada"))
        #expect(pres22.accessibilitySummary.contains("Erro do agy: manifest locked"))

        // 2. Ours in settings.json + foreign in known_marketplaces.json -> `.foreignConflict`.
        try AgentPluginWriter.writeClaudePlugin(paths: paths)
        try box.writeClaudeInstalledFiles(paths: paths)
        try box.writeFile(
            paths.claudeKnownMarketplacesFile,
            text: "{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"/someone/else/plugin\"},\"installLocation\":\"/someone/else/plugin\"}}\n"
        )
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .foreignConflict)

        // 3. Version check did not respond (exit 1 or timeout) -> `.versionCheckFailed`, NOT `"mudou de versão"`.
        try box.writeClaudeInstalledFiles(paths: paths)
        try box.installScript(named: "claude", body: "exit 1")
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        let silentEntries = await service.discover()
        #expect(silentEntries.first?.status == .versionCheckFailed)
        let silentPres = AgentRowPresentation.make(from: silentEntries[0], paths: paths)
        #expect(silentPres.noteText == "O Claude Code não respondeu.")
        #expect(silentPres.primaryAction?.title == "Tentar de novo")
        #expect(silentPres.primaryAction?.action == .retryVersionCheck(.claudeCode))
        #expect(silentPres.noteText?.contains("mudou de versão") != true)

        // 4. Plugin disabled by user (`enabledPlugins[spec] = false`) -> `.disabledByUser`, exact Design copy.
        try box.writeClaudeInstalledFiles(paths: paths, enabled: false)
        try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '2.1.358\\n'; exit 0; fi; exit 0")
        let disabledEntries = await service.discover()
        #expect(disabledEntries.first?.status == .disabledByUser)
        // Silent sync on launch must NEVER re-enable a disabled plugin.
        #expect(!service.syncInstalledClaudePluginIfNeeded())
        let disabledPres = AgentRowPresentation.make(from: disabledEntries[0], paths: paths)
        #expect(disabledPres.statusText == "Em pausa")
        #expect(disabledPres.primaryAction?.title == "Remover…")
        #expect(disabledPres.capabilities.map(\.value) == ["Em pausa", "Em pausa", "Em pausa"])
        #expect(disabledPres.noteText == "O plugin do Nexo está desativado no Claude Code. Para usar de novo, ative-o lá, em /plugin.")
    }

    // MARK: 5 Mutation-Catching Protection Tests

    @Test func `protection 1: ownership rejects regular file, symlink, and UID mismatch`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.writeAntigravityInstalledFiles(paths: paths)

        // Matching UID succeeds; mismatched UID fails.
        #expect(AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths, expectedUID: getuid()))
        #expect(!AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths, expectedUID: getuid() + 1))

        // Regular file at plugin path fails.
        try FileManager.default.removeItem(at: paths.antigravityInstalledPluginFolder)
        try box.writeFile(paths.antigravityInstalledPluginFolder, text: "not a directory")
        #expect(!AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
        #expect(!AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths))
        #expect(FileManager.default.fileExists(atPath: paths.antigravityInstalledPluginPath))
    }

    @Test func `protection 2: ownership rejects plugin.json without author Nexo`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.writeAntigravityInstalledFiles(paths: paths)

        // Overwrite plugin.json with wrong author (keeping matching name and mcp_config.json).
        try box.writeFile(
            paths.antigravityInstalledPluginFolder.appending(path: "plugin.json"),
            text: "{\"name\":\"nexo\",\"author\":\"ThirdParty\",\"version\":\"1.0.0\"}\n"
        )
        #expect(!AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .foreignConflict)
        #expect(!AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths))
        #expect(FileManager.default.fileExists(atPath: paths.antigravityInstalledPluginPath))
    }

    @Test func `protection 3: marketplace add failure that still wrote settings triggers rollback or 16`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let settingsPath = paths.claudeSettingsFile.path(percentEncoded: false)
        let failRollbackFlag = box.root.appending(path: "fail-rollback").path(percentEncoded: false)

        // `marketplace add` writes settings.json AND exits 1 (partial write on failure).
        try box.installScript(named: "claude", body: """
        if [ "$1" = "--version" ]; then printf '2.1.358\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "add" ]; then
            mkdir -p "$(dirname "\(settingsPath)")"
            printf '{"extraKnownMarketplaces":{"nexo-local":{"source":{"source":"directory","path":"%s"}}}}\\n' "$4" > "\(settingsPath)"
            printf 'marketplace index broken\\n' >&2
            exit 1
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "remove" ]; then
            if [ -f "\(failRollbackFlag)" ]; then exit 1; fi
            printf '{"extraKnownMarketplaces":{}}\\n' > "\(settingsPath)"
            exit 0
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())

        // Rollback succeeds -> cleans up partial marketplace and returns installFailed.
        guard case .confirm(.installClaude(let plan1)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected plan1"); return
        }
        guard case .finished(.installFailed) = await service.executeInstall(confirmed: plan1) else {
            Issue.record("expected installFailed after rollback"); return
        }
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .notInstalled)

        // Rollback fails -> returns 16 (`claudePartialInstall`).
        try box.writeFile(URL(filePath: failRollbackFlag), text: "1")
        guard case .confirm(.installClaude(let plan2)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected plan2"); return
        }
        #expect(await service.executeInstall(confirmed: plan2) == .finished(.claudePartialInstall))
    }

    @Test func `protection 4: inspector reads known_marketplaces, enabledPlugins, and import_manifest accurately`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try AgentPluginWriter.writeClaudePlugin(paths: paths)

        // Only known_marketplaces.json present (without settings.json) -> claudeMarketplaceOnly (not notInstalled).
        try box.writeFile(
            paths.claudeKnownMarketplacesFile,
            text: "{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(paths.claudePluginPath)\"},\"installLocation\":\"\(paths.claudePluginPath)\"}}\n"
        )
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .claudeMarketplaceOnly)

        // enabledPlugins false -> disabledByUser.
        try box.writeClaudeInstalledFiles(paths: paths, enabled: false)
        #expect(AgentDiskInspector.inspect(.claudeCode, paths: paths).diskState == .disabledByUser)

        // Antigravity with active manifest entry -> ready; with null imports -> antigravityFolderOnly; with disabledPlugins -> disabledByUser.
        try box.writeAntigravityInstalledFiles(paths: paths)
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .ready)

        try box.writeFile(paths.antigravityConfigFile, text: "{\"disabledPlugins\":[\"nexo\"]}\n")
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .disabledByUser)

        try FileManager.default.removeItem(at: paths.antigravityConfigFile)
        try box.writeFile(paths.antigravityImportManifestFile, text: "{\"imports\":null}\n")
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .antigravityFolderOnly)
    }

    @Test func `protection 5: plugin writer refuses symlinked directory and symlinked file`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let decoyDir = box.root.appending(path: "decoy-dir", directoryHint: .isDirectory)
        let decoyFile = box.root.appending(path: "decoy-file.json", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
        try box.writeFile(decoyFile, text: "untouched")

        // 1. Symlink at `<base>/plugins/claude` -> throws `.symlinkDetected`.
        let pluginsParent = paths.claudePluginDirectory.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: pluginsParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.claudePluginDirectory, withDestinationURL: decoyDir)
        #expect(throws: AgentPluginWriter.WriteFailure.symlinkDetected) {
            try AgentPluginWriter.writeClaudePlugin(paths: paths)
        }
        try FileManager.default.removeItem(at: paths.claudePluginDirectory)

        // 2. Symlink at `hooks.json` -> throws `.symlinkDetected` and leaves decoyFile untouched.
        try FileManager.default.createDirectory(at: paths.antigravityPluginDirectory, withIntermediateDirectories: true)
        let hooksLink = paths.antigravityPluginDirectory.appending(path: "hooks.json")
        try FileManager.default.createSymbolicLink(at: hooksLink, withDestinationURL: decoyFile)
        #expect(throws: AgentPluginWriter.WriteFailure.symlinkDetected) {
            try AgentPluginWriter.writeAntigravityPlugin(paths: paths)
        }
        #expect(try String(contentsOf: decoyFile, encoding: .utf8) == "untouched")
    }

    // MARK: End-to-End Flows (Re-Read, Step 2 Rollback, Antigravity Cleanup & 22, Channels & Codex)

    @Test func `claude re-read detects external settings change before executing`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let logPath = box.logFile.path(percentEncoded: false)
        try box.installScript(named: "claude", body: """
        printf '%s\\n' "$*" >> "\(logPath)"
        if [ "$1" = "--version" ]; then printf '2.1.358\\n'; exit 0; fi
        exit 0
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installClaude(let plan)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected install plan"); return
        }

        try box.writeFile(paths.claudeSettingsFile, text: "{\"model\":\"sonnet\"}\n")
        let result = await service.executeInstall(confirmed: plan)
        guard case .changedNeedsReconfirmation(.installClaude(let refreshed)) = result else {
            Issue.record("expected reconfirmation, got \(result)"); return
        }
        #expect(refreshed.snapshot.configFingerprint != plan.snapshot.configFingerprint)
        #expect(box.readLog() == ["--version"])
    }

    @Test func `claude foreign marketplace is never replaced or deleted`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '2.1.358\\n'; exit 0; fi; exit 1")
        try box.writeFile(
            paths.claudeSettingsFile,
            text: "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"/someone/else/marketplace\"}}}}\n"
        )

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        let entries = await service.discover()
        #expect(entries.first?.status == .foreignConflict)
        let presentation = AgentRowPresentation.make(from: entries[0], paths: paths)
        #expect(presentation.primaryAction == nil)
        #expect(presentation.noteText == "Já existe uma origem nexo-local em ~/.claude/settings.json que não é deste app. Nada mudou.")
        #expect(await service.prepareInstall(for: .claudeCode) == .blocked(.foreignConflict))
        #expect(await service.executeUninstall(for: .claudeCode) == .foreignConflict)
    }

    @Test func `claude step 2 failure rolls back marketplace to 07 or shows 16 when rollback fails`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let settingsPath = paths.claudeSettingsFile.path(percentEncoded: false)
        let failRollbackFlag = box.root.appending(path: "fail-rollback").path(percentEncoded: false)

        try box.installScript(named: "claude", body: """
        if [ "$1" = "--version" ]; then printf '2.1.358\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "add" ]; then
            mkdir -p "$(dirname "\(settingsPath)")"
            printf '{"extraKnownMarketplaces":{"nexo-local":{"source":{"source":"directory","path":"%s"}}}}\\n' "$4" > "\(settingsPath)"
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            printf 'permission denied\\n' >&2
            exit 1
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "remove" ]; then
            if [ -f "\(failRollbackFlag)" ]; then exit 1; fi
            printf '{"extraKnownMarketplaces":{}}\\n' > "\(settingsPath)"
            exit 0
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())

        guard case .confirm(.installClaude(let plan1)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected plan1"); return
        }
        guard case .finished(.installFailed(let message, _)) = await service.executeInstall(confirmed: plan1) else {
            Issue.record("expected installFailed"); return
        }
        #expect(message.contains("O plugin do Nexo não está ligado."))

        try box.writeFile(URL(filePath: failRollbackFlag), text: "1")
        guard case .confirm(.installClaude(let plan2)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected plan2"); return
        }
        #expect(await service.executeInstall(confirmed: plan2) == .finished(.claudePartialInstall))

        let pres16 = AgentRowPresentation.make(
            from: AgentEntryState(agent: .claudeCode, executablePath: nil, status: .claudePartialInstall),
            paths: paths
        )
        #expect(pres16.primaryAction?.title == "Remover…")
        #expect(pres16.noteText == "Ficou pela metade. A origem do Nexo entrou em ~/.claude/settings.json, mas o plugin não foi instalado. Remova e instale de novo.")

        #expect(await service.executeUninstall(for: .claudeCode) == .claudePartialRemove)
        try FileManager.default.removeItem(atPath: failRollbackFlag)
        #expect(await service.executeUninstall(for: .claudeCode) == .notInstalled())
    }

    @Test func `antigravity install failure cleans verified plugin folder and preserves manifest`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let installedDir = paths.antigravityInstalledPluginPath
        let manifestFile = paths.antigravityImportManifestFile
        try box.writeFile(manifestFile, text: "{\"imports\":[]}\n")

        try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            mkdir -p "\(installedDir)"
            cp "$3/plugin.json" "\(installedDir)/plugin.json"
            cp "$3/mcp_config.json" "\(installedDir)/mcp_config.json"
            printf '\\033[31mimport_manifest.json: permission denied\\033[0m\\n' >&2
            exit 1
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected installAntigravity"); return
        }
        let outcome = await service.executeInstall(confirmed: plan)
        guard case .finished(.installFailed(let message, let detail)) = outcome else {
            Issue.record("expected installFailed, got \(outcome)"); return
        }
        #expect(message == "Não foi instalado. Nada do Nexo ficou no Antigravity.")
        #expect(detail == "import_manifest.json: permission denied")
        #expect(!FileManager.default.fileExists(atPath: installedDir))
        #expect(try String(contentsOf: manifestFile, encoding: .utf8) == "{\"imports\":[]}\n")

        let presentation = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .installFailed(message: message, detail: detail)),
            paths: paths
        )
        #expect(presentation.cliErrorSuffix == "Erro do agy: import_manifest.json: permission denied")
        #expect(presentation.capabilities[2].value == "Não disponível nesta CLI")
    }

    @Test func `without its own folder for the plugin nexo does not run agy, and does not blame it`() async throws {
        let box = try TempSandbox(), paths = box.paths()
        let ran = box.root.appending(path: "agy-ran")
        try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        printf 'x' > "\(ran.path(percentEncoded: false))"
        exit 1
        """)
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected installAntigravity"); return
        }
        // Something else is in the place of the folder.
        try box.writeFile(URL(filePath: paths.antigravityPluginPath), text: "x")
        guard case .finished(let status) = await service.executeInstall(confirmed: plan) else {
            Issue.record("expected an end"); return
        }
        #expect(!FileManager.default.fileExists(atPath: ran.path(percentEncoded: false)))
        let presentation = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: status), paths: paths
        )
        #expect(presentation.noteText
            == "Não foi instalado. O Nexo não conseguiu preparar a pasta do plugin. Nada do Nexo ficou no Antigravity.")
        #expect(presentation.cliErrorSuffix == nil && presentation.fullDetail?.contains("agy") != true)
        #expect(presentation.primaryAction?.title == "Tentar de novo")
    }

    /// The folder of the plugin was deleted by hand, and its line in the file of the Antigravity was not.
    @Test func `without its own folder for the plugin nexo does not say that nothing is left where a line of it is`() async throws {
        let box = try TempSandbox(), paths = box.paths()
        let ran = box.root.appending(path: "agy-ran")
        try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        printf 'x' > "\(ran.path(percentEncoded: false))"
        exit 1
        """)
        let manifest = "{\"imports\":[{\"name\":\"\(paths.channel.pluginName)\"}]}"
        try box.writeFile(paths.antigravityImportManifestFile, text: manifest)
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected installAntigravity"); return
        }
        #expect(!plan.isReinstall)
        try box.writeFile(URL(filePath: paths.antigravityPluginPath), text: "x")
        #expect(await service.executeInstall(confirmed: plan) == .finished(.installFailed(
            message: "Não foi instalado. Pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json.", detail: nil
        )))
        #expect(!FileManager.default.fileExists(atPath: ran.path(percentEncoded: false)))
        #expect(try String(contentsOf: paths.antigravityImportManifestFile, encoding: .utf8) == manifest)
    }

    @Test func `without its own folder for the plugin, installing again says that the one from before stays`() async throws {
        let box = try TempSandbox(), paths = box.paths()
        try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '2.1.358\\n'; exit 0; fi; exit 1")
        try box.writeClaudeInstalledFiles(paths: paths)
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installClaude(let plan)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected installClaude"); return
        }
        #expect(plan.isReinstall)
        try box.writeFile(URL(filePath: paths.claudePluginPath), text: "x")
        #expect(await service.executeInstall(confirmed: plan) == .finished(.installFailed(
            message: "Não foi reinstalado. O Nexo não conseguiu preparar a pasta do plugin. O que já estava no Claude Code continua lá.",
            detail: nil
        )))
    }

    @Test func `antigravity undeletable folder yields 22 for remove and deleted folder on failed uninstall yields 02 note`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let installedDir = paths.antigravityInstalledPluginFolder
        let pluginsParent = installedDir.deletingLastPathComponent()

        try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "uninstall" ]; then
            printf 'import_manifest.json: invalid json\\n' >&2
            exit 1
        fi
        exit 1
        """)

        try box.writeAntigravityInstalledFiles(paths: paths)
        let service = AgentConnectionService(paths: paths, runner: box.runner())

        if geteuid() != 0 {
            chmod(pluginsParent.path(percentEncoded: false), 0o500)
            let stuckOutcome = await service.executeUninstall(for: .antigravity)
            chmod(pluginsParent.path(percentEncoded: false), 0o700)
            guard case .antigravityPartialRemove(let folderPath, let detail) = stuckOutcome else {
                Issue.record("expected antigravityPartialRemove, got \(stuckOutcome)"); return
            }
            #expect(folderPath == paths.antigravityInstalledPluginPath)
            #expect(detail == "import_manifest.json: invalid json")
            // Nothing of it was lost, and so the next try still knows it as ours.
            #expect(AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
            let pres22 = AgentRowPresentation.make(
                from: AgentEntryState(agent: .antigravity, executablePath: nil, status: stuckOutcome),
                paths: paths
            )
            #expect(pres22.primaryAction?.title == "Tentar de novo")
            #expect(pres22.primaryAction?.action == .retryRemove(.antigravity))
            #expect(pres22.secondaryAction?.title == "Mostrar no Finder")
            #expect(pres22.fullDetail == "Erro do agy: import_manifest.json: invalid json")
            #expect(pres22.noteText == "A remoção falhou, e a pasta do Nexo não pôde ser apagada. Ela está em ~/.gemini/config/plugins/nexo/, e o Antigravity ainda pode carregá-la.")
        }

        let cleanedOutcome = await service.executeUninstall(for: .antigravity)
        #expect(cleanedOutcome == .notInstalled(
            note: "Removido. Pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json."
        ))
        #expect(!FileManager.default.fileExists(atPath: paths.antigravityInstalledPluginPath))
        let left = try FileManager.default.contentsOfDirectory(atPath: paths.pluginsRoot.path(percentEncoded: false))
        #expect(!left.contains { $0.hasPrefix(".leaving-") })
    }

    @Test func `antigravity full lifecycle install, app moved detection, uninstall, and missing CLI`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let installedDir = paths.antigravityInstalledPluginPath
        let manifestPath = paths.antigravityImportManifestFile.path(percentEncoded: false)

        let agyScript = try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            rm -rf "\(installedDir)"
            mkdir -p "$(dirname "\(installedDir)")"
            cp -R "$3" "\(installedDir)"
            printf '{"imports":[{"name":"nexo","source":"antigravity","importedAt":"2026-01-01T00:00:00Z","components":["mcpServers"]}]}\\n' > "\(manifestPath)"
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "uninstall" ]; then
            rm -rf "\(installedDir)"
            printf '{"imports":null}\\n' > "\(manifestPath)"
            exit 0
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected installAntigravity confirmation"); return
        }
        #expect(plan.commands == [["plugin", "install", paths.antigravityPluginPath]])
        #expect(plan.targetFiles == ["~/.gemini/config/plugins/nexo/", "~/.gemini/config/import_manifest.json"])
        #expect(await service.executeInstall(confirmed: plan) == .finished(.ready(justInstalled: true)))

        // Moving the app makes the installed Antigravity copy point to the old helper/hook path.
        let movedPaths = box.paths(helperPath: "/Applications/Moved/Nexo.app/Contents/MacOS/nexo-mcp")
        let movedService = AgentConnectionService(paths: movedPaths, runner: box.runner())
        #expect(await movedService.discover().first?.status == .appMoved)

        #expect(await service.executeUninstall(for: .antigravity) == .notInstalled())
        #expect(!FileManager.default.fileExists(atPath: installedDir))

        try FileManager.default.removeItem(at: agyScript)
        #expect(await service.prepareInstall(for: .antigravity) == .blocked(.cliMissing))
        let missingPres = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .cliMissing),
            paths: paths
        )
        #expect(missingPres.noteText == "O Antigravity não foi encontrado neste Mac.")
        #expect(missingPres.primaryAction == nil)
    }

    @Test func `staging and debug channels use isolated names and version states show what is available`() async throws {
        let box = try TempSandbox()
        let prodPaths = box.paths(channel: .production)
        let stagingPaths = box.paths(channel: .staging)
        let debugPaths = box.paths(channel: .debug)
        #expect(prodPaths.channel.claudePluginSpec == "nexo@nexo-local")
        #expect(stagingPaths.channel.claudePluginSpec == "nexo-staging@nexo-staging-local")
        #expect(debugPaths.channel.claudePluginSpec == "nexo-debug@nexo-debug-local")

        let paused = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .versionUnrecognized(isInstalled: true)),
            paths: prodPaths
        )
        #expect(paused.statusText == "Em pausa")
        #expect(paused.primaryAction?.title == "Remover…")
        #expect(paused.capabilities.map(\.value) == ["Em pausa", "Em pausa", "Não disponível nesta CLI"])

        let tooOld = AgentRowPresentation.make(
            from: AgentEntryState(agent: .claudeCode, executablePath: nil, status: .versionTooOld(isInstalled: false)),
            paths: prodPaths
        )
        #expect(tooOld.statusText == nil)
        #expect(tooOld.primaryAction == nil)
        #expect(tooOld.noteText == "Esta versão do Claude Code não tem suporte à conexão.")
        #expect(tooOld.capabilities.map(\.value) == [
            "Não disponível nesta versão",
            "Não disponível nesta versão",
            "Não disponível nesta versão",
        ])

        let tooOldAgy = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .versionTooOld(isInstalled: false)),
            paths: prodPaths
        )
        #expect(tooOldAgy.capabilities.map(\.value) == [
            "Não disponível nesta versão",
            "Não disponível nesta versão",
            "Não disponível nesta CLI",
        ])

        let withRefusal = AgentRowPresentation.make(
            from: AgentEntryState(
                agent: .claudeCode,
                executablePath: nil,
                status: .ready(justInstalled: false),
                lastRefusal: AgentRefusalRecord(timeText: "14:42", reason: "a conversa não foi identificada")
            ),
            paths: prodPaths
        )
        #expect(withRefusal.noteText == "Às 14:42, nada foi enviado: a conversa não foi identificada.")
    }

    @Test func `codex row offers nothing that installs, writes, or removes, whatever its state`() throws {
        let box = try TempSandbox()
        let paths = box.paths()
        #expect(AgentPluginHost(.codex) == nil)

        let statuses: [AgentInstallStatus] = [
            .notInstalled(), .preparing, .installing, .ready(justInstalled: false), .disabledByUser, .removing, .appMoved,
            .pluginFolderMissing, .claudeOutdated, .foreignConflict, .configUnreadable(file: "f"),
            .installFailed(message: "m", detail: nil),
            .removeFailed(message: "m", detail: nil), .versionUnrecognized(isInstalled: false), .versionUnrecognized(isInstalled: true),
            .versionTooOld(isInstalled: false), .versionTooOld(isInstalled: true), .cliMissing, .codexDefaultReady,
        ]
        for status in statuses {
            let row = AgentRowPresentation.make(from: AgentEntryState(agent: .codex, executablePath: nil, status: status), paths: paths)
            #expect(row.primaryAction == nil && row.secondaryAction == nil, "\(status)")
        }

        // The one button Codex can have only asks for the version again.
        let silent = AgentRowPresentation.make(
            from: AgentEntryState(agent: .codex, executablePath: nil, status: .versionCheckFailed),
            paths: paths
        )
        #expect(silent.primaryAction?.action == .retryVersionCheck(.codex))
        #expect(silent.secondaryAction == nil)
    }

    @Test func `codex is only asked for its version, and its config is neither read nor written`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let log = AgentTextSanitizer.posixSingleQuoted(box.logFile.path(percentEncoded: false))
        func installCodex(printing version: String) throws {
            try box.installScript(named: "codex", body: "printf '%s\\n' \"$*\" >> \(log)\nprintf '\(version)\\n'")
        }

        // Unreadable, and with an item that is not ours: either would show in the row if the file were looked at.
        let config = box.home.appending(path: ".codex/config.toml", directoryHint: .notDirectory)
        let configPath = config.path(percentEncoded: false)
        let text = "[mcp_servers.nexo]\ncommand = \"/elsewhere/nexo-mcp\"\n"
        try box.writeFile(config, text: text)
        chmod(configPath, 0o000)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        try installCodex(printing: "codex-cli 0.180.0")
        let entries = await service.discover()
        #expect(entries.map(\.agent) == [.codex])
        let entry = try #require(entries.first)
        #expect(entry.status == .codexDefaultReady)
        let row = AgentRowPresentation.make(from: entry, paths: paths)
        #expect(row.statusText == "Pronto")
        #expect(row.noteText == "Abra com “nexo codex”. O comando “codex” continua como é.")
        #expect(row.accessibilitySummary.contains("continua como é. Continuar entre agentes: ") && !row.accessibilitySummary.contains(".."))

        try installCodex(printing: "codex-cli 1.0.0")
        #expect(await service.recheckAgent(.codex).status == .versionUnrecognized(isInstalled: false))
        try installCodex(printing: "codex-cli 0.179.0")
        #expect(await service.recheckAgent(.codex).status == .versionTooOld(isInstalled: false))

        #expect(box.readLog() == ["--version", "--version", "--version"])
        chmod(configPath, 0o600)
        #expect(try String(contentsOf: config, encoding: .utf8) == text)
        let folder = config.deletingLastPathComponent().path(percentEncoded: false)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder) == ["config.toml"])
    }

    // MARK: Round 3 Review — Sticky Classification, Signal Hygiene, Shell Limit & Cleanup, Antigravity Manifest/Copy

    @Test func `sticky outcome classification and refusal priority over justInstalled`() throws {
        let box = try TempSandbox()
        let paths = box.paths()

        // Only failed/partial command outcomes and the "Removido…" note are sticky.
        #expect(AgentInstallStatus.installFailed(message: "err", detail: nil).isStickyOutcome)
        #expect(AgentInstallStatus.removeFailed(message: "err", detail: nil).isStickyOutcome)
        #expect(AgentInstallStatus.claudePartialInstall.isStickyOutcome)
        #expect(AgentInstallStatus.claudePartialRemove.isStickyOutcome)
        #expect(AgentInstallStatus.antigravityPartialInstall(folderPath: "/tmp/p", detail: nil).isStickyOutcome)
        #expect(AgentInstallStatus.antigravityPartialRemove(folderPath: "/tmp/p", detail: nil).isStickyOutcome)
        #expect(AgentInstallStatus.notInstalled(note: "Removido.").isStickyOutcome)

        // Discovery/normal states are NEVER sticky.
        #expect(!AgentInstallStatus.cliMissing.isStickyOutcome)
        #expect(!AgentInstallStatus.versionTooOld(isInstalled: false).isStickyOutcome)
        #expect(!AgentInstallStatus.versionUnrecognized(isInstalled: true).isStickyOutcome)
        #expect(!AgentInstallStatus.versionCheckFailed.isStickyOutcome)
        #expect(!AgentInstallStatus.ready(justInstalled: true).isStickyOutcome)
        #expect(!AgentInstallStatus.ready(justInstalled: false).isStickyOutcome)
        #expect(!AgentInstallStatus.notInstalled(note: nil).isStickyOutcome)
        #expect(!AgentInstallStatus.disabledByUser.isStickyOutcome)
        #expect(!AgentInstallStatus.appMoved.isStickyOutcome)
        #expect(!AgentInstallStatus.pluginFolderMissing.isStickyOutcome)
        #expect(!AgentInstallStatus.claudeOutdated.isStickyOutcome)
        #expect(!AgentInstallStatus.foreignConflict.isStickyOutcome)
        #expect(!AgentInstallStatus.configUnreadable(file: "~/.claude/settings.json").isStickyOutcome)
        #expect(!AgentInstallStatus.antigravityIncompleteCopy(folderPath: "/tmp/p").isStickyOutcome)

        // Refusal arriving after install takes priority over "Vale quando o Claude Code abrir de novo.".
        let refusal = AgentRefusalRecord(timeText: "14:42", reason: "a conversa não foi identificada")
        let withRefusalAfterInstall = AgentRowPresentation.make(
            from: AgentEntryState(agent: .claudeCode, executablePath: nil, status: .ready(justInstalled: true), lastRefusal: refusal),
            paths: paths
        )
        #expect(withRefusalAfterInstall.noteText == "Às 14:42, nada foi enviado: a conversa não foi identificada.")

        let withoutRefusalAfterInstall = AgentRowPresentation.make(
            from: AgentEntryState(agent: .claudeCode, executablePath: nil, status: .ready(justInstalled: true), lastRefusal: nil),
            paths: paths
        )
        #expect(withoutRefusalAfterInstall.noteText == "Vale quando o Claude Code abrir de novo.")
    }

    @Test func `runner resets child signals with SETSIGMASK and SETSIGDEF and kills full group on timeout even if leader exits early`() async throws {
        let box = try TempSandbox()
        let runner = box.runner()
        let env = SystemAgentCLIRunner.commandEnvironment(
            home: box.home.path(percentEncoded: false),
            paths: [box.binDir.path(percentEncoded: false), "/usr/bin", "/bin"]
        )
        let intMarker = box.root.appending(path: "got-int.txt", directoryHint: .notDirectory)
        let childPidFile = box.root.appending(path: "child.pid", directoryHint: .notDirectory)

        // Script spawns a child ignoring SIGINT, traps SIGINT on the leader to write a marker and exit immediately.
        let trapScript = try box.installScript(named: "trap-int", body: """
        (trap '' INT; sleep 30) &
        printf '%s\\n' "$!" > "\(childPidFile.path(percentEncoded: false))"
        trap 'printf GOT_INT > "\(intMarker.path(percentEncoded: false))"; exit 0' INT
        while true; do sleep 1; done
        """)

        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: AgentCLIRunFailure.timedOut) {
            _ = try await runner.run(
                executable: trapScript.path(percentEncoded: false),
                arguments: [],
                environment: env,
                workingDirectory: box.home.path(percentEncoded: false),
                timeout: .milliseconds(250),
                outputLimit: 4096
            )
        }
        let elapsed = clock.now - start

        // 1. SIGINT was NOT blocked (SETSIGMASK + SETSIGDEF): leader handled SIGINT and exited promptly without waiting full 1 s grace.
        #expect(try String(contentsOf: intMarker, encoding: .utf8) == "GOT_INT")
        #expect(elapsed < .milliseconds(900))

        // 2. Even though leader exited on SIGINT, runner sent SIGKILL to the full group so the child ignoring SIGINT is dead.
        let childPidText = try String(contentsOf: childPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let childPid = try #require(pid_t(childPidText))
        defer { _ = kill(childPid, SIGKILL) }
        var isGone = false
        for _ in 0..<20 {
            if kill(childPid, 0) != 0 && errno == ESRCH {
                isGone = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(isGone)
    }

    @Test func `runner defaults shell probe timeout to 8s, salvages PATH past output limit, and kills only the probe process group`() async throws {
        let box = try TempSandbox()
        let homePath = AgentTextSanitizer.stripTrailingSlash(box.home.path(percentEncoded: false))

        // Default shell probe timeout is 8 seconds.
        #expect(SystemAgentCLIRunner().shellProbeTimeout == .seconds(8))

        // 1. Shell prints markers + PATH and then exceeds 64 KB output cap -> PATH is still salvaged.
        let noisyShell = try box.installScript(named: "noisy-shell", in: box.root, body: """
        PATH="/opt/over-limit-bin:/usr/bin" /bin/sh -c "$4"
        head -c 80000 /dev/zero | tr '\\0' 'z'
        """)
        let noisyRunner = SystemAgentCLIRunner(shellPathOverride: noisyShell.path(percentEncoded: false), shellProbeTimeout: .seconds(5))
        let salvaged = await noisyRunner.searchPaths(home: homePath)
        #expect(salvaged.contains("/opt/over-limit-bin"))

        // 2. Shell spawns a background child in its rc session and exits 0 -> probe kills that child's group, not unrelated processes.
        let bgPidFile = box.root.appending(path: "rc-bg.pid", directoryHint: .notDirectory)
        let rcShell = try box.installScript(named: "rc-bg-shell", in: box.root, body: """
        (sleep 30) &
        printf '%s\\n' "$!" > "\(bgPidFile.path(percentEncoded: false))"
        PATH="/opt/probe-clean-bin:/usr/bin" /bin/sh -c "$4"
        exit 0
        """)
        let probeRunner = SystemAgentCLIRunner(shellPathOverride: rcShell.path(percentEncoded: false), shellProbeTimeout: .seconds(5))
        let probed = await probeRunner.searchPaths(home: homePath)
        #expect(probed.contains("/opt/probe-clean-bin"))

        let bgPidText = try String(contentsOf: bgPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let bgPid = try #require(pid_t(bgPidText))
        defer { _ = kill(bgPid, SIGKILL) }
        var bgGone = false
        for _ in 0..<20 {
            if kill(bgPid, 0) != 0 && errno == ESRCH {
                bgGone = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(bgGone)
    }

    @Test func `antigravity unreadable import_manifest reports configUnreadable and never deletes valid plugin folder`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.installScript(named: "agy", body: "if [ \"$1\" = \"--version\" ]; then printf 'agy 1.6.5\\n'; exit 0; fi; exit 1")
        try box.writeAntigravityInstalledFiles(paths: paths)
        try box.writeFile(paths.antigravityImportManifestFile, text: "{ broken json")

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        let discovered = await service.discover()
        #expect(discovered.first?.status == .configUnreadable(file: "~/.gemini/config/import_manifest.json"))

        let presentation = AgentRowPresentation.make(from: discovered[0], paths: paths)
        #expect(presentation.noteText == "Não deu para ler ~/.gemini/config/import_manifest.json. Nada mudou. Confira o arquivo e abra o painel de novo.")
        #expect(presentation.primaryAction == nil)

        #expect(await service.prepareInstall(for: .antigravity) == .blocked(.configUnreadable(file: "~/.gemini/config/import_manifest.json")))
        #expect(await service.executeUninstall(for: .antigravity) == .configUnreadable(file: "~/.gemini/config/import_manifest.json"))
        // Valid plugin folder was NEVER deleted.
        #expect(FileManager.default.fileExists(atPath: paths.antigravityInstalledPluginPath))
    }

    @Test func `antigravity failed reinstall reports leftover manifest line instead of saying nothing remained`() async throws {
        let box = try TempSandbox()
        let oldPaths = box.paths(helperPath: "/Downloads/Nexo.app/Contents/MacOS/nexo-mcp")
        try box.writeAntigravityInstalledFiles(paths: oldPaths)

        let movedPaths = box.paths(helperPath: "/Applications/Nexo.app/Contents/MacOS/nexo-mcp")
        try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            printf 'manifest locked\\n' >&2
            exit 1
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: movedPaths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected reinstall plan"); return
        }
        #expect(plan.isReinstall)

        let outcome = await service.executeInstall(confirmed: plan)
        guard case .finished(.installFailed(let message, let detail)) = outcome else {
            Issue.record("expected installFailed, got \(outcome)"); return
        }
        #expect(message == "Não foi reinstalado. O auxiliar saiu do Antigravity, e pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json.")
        #expect(detail == "manifest locked")
        #expect(!FileManager.default.fileExists(atPath: movedPaths.antigravityInstalledPluginPath))

        let pres = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .installFailed(message: message, detail: detail)),
            paths: movedPaths
        )
        #expect(pres.primaryAction?.title == "Tentar de novo")
        #expect(pres.cliErrorSuffix == "Erro do agy: manifest locked")
    }

    @Test func `antigravity cut copy without plugin.json or with truncated mcp_config does not claim foreign and is never deleted`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.installScript(named: "agy", body: "if [ \"$1\" = \"--version\" ]; then printf 'agy 1.6.5\\n'; exit 0; fi; exit 1")
        let installedDir = paths.antigravityInstalledPluginFolder
        let service = AgentConnectionService(paths: paths, runner: box.runner())

        // Case A: valid Nexo plugin.json + truncated mcp_config.json -> incomplete copy (not foreign), never deleted.
        try box.writeFile(installedDir.appending(path: "plugin.json"), text: "{\"name\":\"nexo\",\"author\":\"Nexo\",\"version\":\"1.0.0\"}\n")
        try box.writeFile(installedDir.appending(path: "mcp_config.json"), text: "{\"mcpServers\":")
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .antigravityIncompleteCopy)
        #expect(!AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
        #expect(!AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths))
        #expect(FileManager.default.fileExists(atPath: paths.antigravityInstalledPluginPath))

        let discoveredA = await service.discover()
        #expect(discoveredA.first?.status == .antigravityIncompleteCopy(folderPath: paths.antigravityInstalledPluginPath))
        let presA = AgentRowPresentation.make(from: discoveredA[0], paths: paths)
        #expect(presA.noteText?.contains("não é deste app") != true)
        #expect(presA.secondaryAction?.title == "Mostrar no Finder")

        // Case B: cut copy with no plugin.json (empty dir, or only hooks.json) -> incomplete copy, never deleted.
        try FileManager.default.removeItem(at: installedDir)
        try FileManager.default.createDirectory(at: installedDir, withIntermediateDirectories: true)
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .antigravityIncompleteCopy)
        #expect(!AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths))

        try box.writeFile(installedDir.appending(path: "hooks.json"), text: "{\"nexo\":{}}")
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .antigravityIncompleteCopy)

        // Case C: unrelated foreign folder with no plugin.json and non-Nexo file -> still foreignConflict.
        try FileManager.default.removeItem(at: installedDir)
        try box.writeFile(installedDir.appending(path: "other-plugin.js"), text: "export default {}")
        #expect(AgentDiskInspector.inspect(.antigravity, paths: paths).diskState == .foreignConflict)
    }

    // MARK: Final Polish — Post-Command Unreadable Manifest, Stale `.leaving-*` Cleanup, First Install With Stale Manifest, Real SETSIGMASK Proof

    @Test func `antigravity manifest corrupted during command omits nada mudou from unreadable config note`() async throws {
        // 1. Corrupted during install: folder entered, manifest unreadable -> no "Nada mudou.".
        do {
            let box = try TempSandbox()
            let paths = box.paths()
            let installedDir = paths.antigravityInstalledPluginPath
            let manifestPath = paths.antigravityImportManifestFile.path(percentEncoded: false)
            try box.writeFile(paths.antigravityImportManifestFile, text: "{\"imports\":[]}\n")
            try box.installScript(named: "agy", body: """
            if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
            if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
                mkdir -p "$(dirname "\(installedDir)")"
                cp -R "$3" "\(installedDir)"
                printf '{ corrupted during install' > "\(manifestPath)"
                exit 1
            fi
            exit 1
            """)

            let service = AgentConnectionService(paths: paths, runner: box.runner())
            guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
                Issue.record("expected installAntigravity plan"); return
            }
            let outcome = await service.executeInstall(confirmed: plan)
            #expect(outcome == .finished(.configUnreadable(file: "~/.gemini/config/import_manifest.json", unchanged: false)))

            let pres = AgentRowPresentation.make(
                from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .configUnreadable(file: "~/.gemini/config/import_manifest.json", unchanged: false)),
                paths: paths
            )
            #expect(pres.noteText == "Não deu para ler ~/.gemini/config/import_manifest.json. Confira o arquivo e abra o painel de novo.")
            #expect(pres.noteText?.contains("Nada mudou") != true)
            #expect(FileManager.default.fileExists(atPath: installedDir))
        }

        // 2. Corrupted during uninstall: manifest unreadable -> no "Nada mudou.".
        do {
            let box = try TempSandbox()
            let paths = box.paths()
            let manifestPath = paths.antigravityImportManifestFile.path(percentEncoded: false)
            try box.writeAntigravityInstalledFiles(paths: paths)
            try box.installScript(named: "agy", body: """
            if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
            if [ "$1" = "plugin" ] && [ "$2" = "uninstall" ]; then
                printf '{ corrupted during uninstall' > "\(manifestPath)"
                exit 1
            fi
            exit 1
            """)

            let service = AgentConnectionService(paths: paths, runner: box.runner())
            let outcome = await service.executeUninstall(for: .antigravity)
            #expect(outcome == .configUnreadable(file: "~/.gemini/config/import_manifest.json", unchanged: false))
            #expect(FileManager.default.fileExists(atPath: paths.antigravityInstalledPluginPath))
        }
    }

    @Test func `stale leaving directories are cleaned on install and remove without following symlinks or crossing uid, and pluginsRoot uses 0700`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let pluginsRootPath = AgentTextSanitizer.stripTrailingSlash(paths.pluginsRoot.path(percentEncoded: false))

        // 1. When `pluginsRoot` does not exist yet, `removeOwnedAntigravityPluginDirectoryIfPresent` creates it with 0700.
        try box.writeAntigravityInstalledFiles(paths: paths)
        try FileManager.default.removeItem(at: paths.pluginsRoot)
        #expect(!FileManager.default.fileExists(atPath: pluginsRootPath))
        #expect(AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths))
        var rootInfo = stat()
        #expect(lstat(pluginsRootPath, &rootInfo) == 0)
        #expect((rootInfo.st_mode & 0o777) == 0o700)

        // 2. Populate stale `.leaving-*` directory, a `.leaving-*` symlink, a `.leaving-*` file, and a normal sibling dir.
        let staleDir = paths.pluginsRoot.appending(path: ".leaving-stale-1", directoryHint: .isDirectory)
        try box.writeFile(staleDir.appending(path: "old.txt"), text: "leftover")
        let preciousTarget = box.root.appending(path: "precious-outside", directoryHint: .isDirectory)
        try box.writeFile(preciousTarget.appending(path: "keep.txt"), text: "precious")
        let staleLink = paths.pluginsRoot.appending(path: ".leaving-link", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(at: staleLink, withDestinationURL: preciousTarget)
        let staleFile = paths.pluginsRoot.appending(path: ".leaving-file", directoryHint: .notDirectory)
        try box.writeFile(staleFile, text: "regular")
        let normalDir = paths.pluginsRoot.appending(path: "keep-me", directoryHint: .isDirectory)
        try box.writeFile(normalDir.appending(path: "stay.txt"), text: "stay")

        // Mismatched UID must NOT touch `.leaving-stale-1`.
        AgentDiskInspector.cleanStaleLeavingDirectories(paths: paths, expectedUID: getuid() + 1)
        #expect(FileManager.default.fileExists(atPath: staleDir.path(percentEncoded: false)))

        // Next install cleans `.leaving-stale-1` while leaving symlink, precious target, regular file, and normal dir untouched.
        try box.installScript(named: "agy", body: "if [ \"$1\" = \"--version\" ]; then printf 'agy 1.6.5\\n'; exit 0; fi; exit 1")
        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected installAntigravity plan"); return
        }
        _ = await service.executeInstall(confirmed: plan)

        #expect(!FileManager.default.fileExists(atPath: staleDir.path(percentEncoded: false)))
        var linkInfo = stat()
        #expect(lstat(AgentTextSanitizer.stripTrailingSlash(staleLink.path(percentEncoded: false)), &linkInfo) == 0)
        #expect(FileManager.default.fileExists(atPath: preciousTarget.appending(path: "keep.txt").path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: staleFile.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: normalDir.appending(path: "stay.txt").path(percentEncoded: false)))

        // Next removal also cleans stale `.leaving-*` directories.
        try box.writeAntigravityInstalledFiles(paths: paths)
        let staleDir2 = paths.pluginsRoot.appending(path: ".leaving-stale-2", directoryHint: .isDirectory)
        try box.writeFile(staleDir2.appending(path: "old.txt"), text: "leftover2")
        _ = await service.executeUninstall(for: .antigravity)
        #expect(!FileManager.default.fileExists(atPath: staleDir2.path(percentEncoded: false)))
    }

    @Test func `antigravity first install failure with stale manifest entry says nao foi instalado not reinstalado`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        // No plugin folder on disk, but a stale entry already sits in import_manifest.json.
        try box.writeFile(
            paths.antigravityImportManifestFile,
            text: "{\"imports\":[{\"name\":\"nexo\",\"source\":\"antigravity\",\"importedAt\":\"2026-01-01T00:00:00Z\",\"components\":[\"mcpServers\"]}]}\n"
        )
        try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            printf 'manifest denied\\n' >&2
            exit 1
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected first-install plan"); return
        }
        #expect(!plan.isReinstall)

        let outcome = await service.executeInstall(confirmed: plan)
        guard case .finished(.installFailed(let message, let detail)) = outcome else {
            Issue.record("expected installFailed, got \(outcome)"); return
        }
        #expect(message == "Não foi instalado. Pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json.")
        #expect(detail == "manifest denied")

        let pres = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .installFailed(message: message, detail: detail)),
            paths: paths
        )
        #expect(pres.noteTone == .failure)
        #expect(pres.primaryAction?.title == "Tentar de novo")
        #expect(pres.cliErrorSuffix == "Erro do agy: manifest denied")
    }

    @Test func `runner clears inherited blocked signal mask via SETSIGMASK even when spawning thread blocks SIGUSR1`() async throws {
        let box = try TempSandbox()
        let homePath = AgentTextSanitizer.stripTrailingSlash(box.home.path(percentEncoded: false))
        let env = SystemAgentCLIRunner.commandEnvironment(home: homePath, paths: ["/usr/bin", "/bin"])

        // Block SIGUSR1 on the exact thread that calls `posix_spawn`, then run a non-shell binary that reports
        // its inherited signal mask directly without altering it. Without POSIX_SPAWN_SETSIGMASK this fails.
        #if canImport(Darwin)
        var usr1Set: sigset_t = 1 << UInt32(SIGUSR1 - 1)
        var previousSet: sigset_t = 0
        #else
        var usr1Set = sigset_t()
        var previousSet = sigset_t()
        _ = sigemptyset(&usr1Set)
        _ = sigaddset(&usr1Set, SIGUSR1)
        #endif
        #expect(pthread_sigmask(SIG_BLOCK, &usr1Set, &previousSet) == 0)
        defer { _ = pthread_sigmask(SIG_SETMASK, &previousSet, nil) }

        #if canImport(Darwin)
        let outcome = SystemAgentCLIRunner.runSynchronously(
            executable: "/usr/bin/perl",
            arguments: [
                "-MPOSIX", "-e",
                "my $s=POSIX::SigSet->new; POSIX::sigprocmask(POSIX::SIG_SETMASK, undef, $s); print $s->ismember(POSIX::SIGUSR1) ? 'BLOCKED' : 'CLEAR'",
            ],
            environment: env,
            workingDirectory: homePath,
            timeout: .seconds(5),
            outputLimit: 4096,
            killProcessGroupOnExit: false
        )
        guard case .completed(let result) = outcome else {
            Issue.record("expected perl signal mask check to complete, got \(outcome)"); return
        }
        #expect(result.exitCode == 0)
        #expect(result.stdout == "CLEAR")
        #else
        let catExecutable = access("/bin/cat", X_OK) == 0 ? "/bin/cat" : "/usr/bin/cat"
        let syncOutcome = SystemAgentCLIRunner.runSynchronously(
            executable: catExecutable,
            arguments: ["/proc/self/status"],
            environment: env,
            workingDirectory: homePath,
            timeout: .seconds(5),
            outputLimit: 16_384,
            killProcessGroupOnExit: false
        )
        guard case .completed(let syncResult) = syncOutcome else {
            Issue.record("expected /proc/self/status read to complete, got \(syncOutcome)"); return
        }
        #expect(syncResult.exitCode == 0)
        let syncSigBlk = syncResult.stdout
            .split(separator: "\n")
            .first { $0.hasPrefix("SigBlk:") }?
            .dropFirst("SigBlk:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(syncSigBlk == "0000000000000000")

        // Also check through the async DispatchQueue.global runner path (libdispatch threads block signals on Linux).
        let asyncResult = try await box.runner().run(
            executable: catExecutable,
            arguments: ["/proc/self/status"],
            environment: env,
            workingDirectory: homePath,
            timeout: .seconds(5),
            outputLimit: 16_384
        )
        let asyncSigBlk = asyncResult.stdout
            .split(separator: "\n")
            .first { $0.hasPrefix("SigBlk:") }?
            .dropFirst("SigBlk:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(asyncSigBlk == "0000000000000000")
        #endif
    }
}
