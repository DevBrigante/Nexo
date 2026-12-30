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

    private final class TempSandbox {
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
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helperURL)
            chmod(helperURL.path(percentEncoded: false), 0o755)
        }

        deinit {
            // Ensure any chmod 0500 folders used in failure tests become writable before cleanup.
            restorePermissions(under: root)
            try? FileManager.default.removeItem(at: root)
        }

        func paths(
            channel: AgentChannelIdentity = .production,
            helperPath: String? = nil,
            appVersion: String = "1.2.3"
        ) -> AgentChannelPaths {
            AgentChannelPaths(
                channel: channel,
                dataBase: dataBase,
                home: home.path(percentEncoded: false),
                mcpHelperPath: helperPath ?? helperURL.path(percentEncoded: false),
                appVersion: appVersion
            )
        }

        func runner() -> SystemAgentCLIRunner {
            SystemAgentCLIRunner(fixedSearchPaths: [binDir.path(percentEncoded: false)])
        }

        @discardableResult
        func installScript(named name: String, body: String) throws -> URL {
            let file = binDir.appending(path: name, directoryHint: .notDirectory)
            let script = "#!/bin/sh\nexport PATH=\"/usr/bin:/bin:$PATH\"\n" + body + "\n"
            try Data(script.utf8).write(to: file)
            chmod(file.path(percentEncoded: false), 0o755)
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

        private func restorePermissions(under directory: URL) {
            chmod(directory.path(percentEncoded: false), 0o700)
            guard let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: nil, options: []
            ) else { return }
            for case let url as URL in enumerator {
                var info = stat()
                let path = url.path(percentEncoded: false)
                if lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                    chmod(path, 0o700)
                }
            }
        }
    }

    // MARK: Sanitizer & Version Policy

    @Test func `sanitizer strips ANSI escapes, control chars, and bidi overrides`() {
        let dirty = "\u{1B}[31mimport_manifest.json:\u{1B}[0m \u{1B}]0;evil title\u{07}permission\t\u{202E}denied\r\nline 2"
        #expect(AgentTextSanitizer.sanitize(dirty) == "import_manifest.json: permission denied line 2")
        #expect(AgentTextSanitizer.shellDisplayPath("/tmp/sample-user/Library/Application Support/Nexo/plugins/claude", home: "/tmp/sample-user")
            == "~/Library/Application\\ Support/Nexo/plugins/claude")
        #expect(AgentTextSanitizer.shellDisplayPath("/tmp/sample-user-other/app", home: "/tmp/sample-user")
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
        let env = SystemAgentCLIRunner.commandEnvironment(home: box.home.path(percentEncoded: false), paths: [box.binDir.path(percentEncoded: false), "/usr/bin", "/bin"])
        let hostileArgs = ["dir with space", "semi;touch \(box.root.path)/pwned", "\"quoted\"", "-leading-dash", "acento_çã"]
        let result = try await runner.run(
            executable: echoScript.path(percentEncoded: false),
            arguments: hostileArgs,
            environment: env,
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
                timeout: .seconds(5),
                outputLimit: 1024
            )
        }
    }

    // MARK: Claude Code Install, Re-Read, Rollback, Partial, Foreign, App Moved

    @Test func `claude install writes private plugin, runs two commands, and reaches ready`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let logPath = box.logFile.path(percentEncoded: false)
        let settingsPath = paths.claudeSettingsFile.path(percentEncoded: false)
        let pluginsDir = paths.claudePluginsFolder.path(percentEncoded: false)

        try box.installScript(named: "claude", body: """
        printf '%s\\n' "$*" >> "\(logPath)"
        if [ "$1" = "--version" ]; then
            printf '2.1.358 (Claude Code)\\n'
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "marketplace" ] && [ "$3" = "add" ]; then
            mkdir -p "$(dirname "\(settingsPath)")" "\(pluginsDir)"
            printf '{"extraKnownMarketplaces":{"nexo-local":{"source":{"source":"directory","path":"%s"}}}}\\n' "$4" > "\(settingsPath)"
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            mkdir -p "\(pluginsDir)/cache/nexo"
            cp "\(paths.claudePluginDirectory.path(percentEncoded: false))/nexo/.mcp.json" "\(pluginsDir)/cache/nexo/.mcp.json"
            printf '{"extraKnownMarketplaces":{"nexo-local":{"source":{"source":"directory","path":"%s"}}},"enabledPlugins":{"%s":true}}\\n' "\(paths.claudePluginDirectory.path(percentEncoded: false))" "$3" > "\(settingsPath)"
            printf '{"plugins":{"%s":[{"installPath":"\(pluginsDir)/cache/nexo"}]}}\\n' "$3" > "\(pluginsDir)/installed_plugins.json"
            exit 0
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        let discovered = await service.discover()
        #expect(discovered.count == 1)
        #expect(discovered[0].agent == .claudeCode)
        #expect(discovered[0].status == .notInstalled())

        let prepared = await service.prepareInstall(for: .claudeCode)
        guard case .confirm(.installClaude(let plan)) = prepared else {
            Issue.record("expected installClaude confirmation, got \(prepared)")
            return
        }
        #expect(plan.commands == [
            ["plugin", "marketplace", "add", paths.claudePluginDirectory.path(percentEncoded: false)],
            ["plugin", "install", "nexo@nexo-local"],
        ])
        #expect(plan.targetFiles == ["~/.claude/settings.json", "~/.claude/plugins/"])

        // Verify plugin folder permissions (0700) and file permissions (0600) and helper path.
        var dirStat = stat()
        #expect(lstat(paths.claudePluginDirectory.path(percentEncoded: false), &dirStat) == 0)
        #expect((dirStat.st_mode & 0o777) == 0o700)
        let mcpFile = paths.claudePluginDirectory.appending(path: "nexo/.mcp.json")
        var fileStat = stat()
        #expect(lstat(mcpFile.path(percentEncoded: false), &fileStat) == 0)
        #expect((fileStat.st_mode & 0o777) == 0o600)
        let mcpText = try String(contentsOf: mcpFile, encoding: .utf8)
        #expect(mcpText.contains(paths.mcpHelperPath))

        let outcome = await service.executeInstall(confirmed: plan)
        #expect(outcome == .finished(.ready(justInstalled: true)))

        let afterDiscover = await service.discover()
        #expect(afterDiscover[0].status == .ready(justInstalled: false))
    }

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
            Issue.record("expected install plan")
            return
        }

        // User modifies settings.json before confirming.
        try box.writeFile(paths.claudeSettingsFile, text: "{\"model\":\"sonnet\"}\n")
        let result = await service.executeInstall(confirmed: plan)
        guard case .changedNeedsReconfirmation(.installClaude(let refreshed)) = result else {
            Issue.record("expected reconfirmation, got \(result)")
            return
        }
        #expect(refreshed.snapshot.configFingerprint != plan.snapshot.configFingerprint)
        // Only --version ran during prepareInstall; no plugin command executed.
        #expect(box.readLog() == ["--version"])
    }

    @Test func `claude foreign marketplace is never replaced or deleted`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        try box.installScript(named: "claude", body: """
        if [ "$1" = "--version" ]; then printf '2.1.358\\n'; exit 0; fi
        exit 1
        """)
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
            if [ -f "\(failRollbackFlag)" ]; then
                exit 1
            fi
            printf '{"extraKnownMarketplaces":{}}\\n' > "\(settingsPath)"
            exit 0
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())

        // Case 1: Rollback succeeds -> 07 (cliFailed).
        guard case .confirm(.installClaude(let plan1)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected plan1")
            return
        }
        let outcome1 = await service.executeInstall(confirmed: plan1)
        guard case .finished(.installFailed(let message, _)) = outcome1 else {
            Issue.record("expected installFailed, got \(outcome1)")
            return
        }
        #expect(message.contains("O plugin do Nexo não está ligado."))

        // Case 2: Rollback fails -> 16 (cliPartialInstall).
        try box.writeFile(URL(filePath: failRollbackFlag), text: "1")
        guard case .confirm(.installClaude(let plan2)) = await service.prepareInstall(for: .claudeCode) else {
            Issue.record("expected plan2")
            return
        }
        let outcome2 = await service.executeInstall(confirmed: plan2)
        #expect(outcome2 == .finished(.claudePartialInstall))

        let pres16 = AgentRowPresentation.make(
            from: AgentEntryState(agent: .claudeCode, executablePath: nil, status: .claudePartialInstall),
            paths: paths
        )
        #expect(pres16.primaryAction?.title == "Remover…")
        #expect(pres16.noteText == "Ficou pela metade. A origem do Nexo entrou em ~/.claude/settings.json, mas o plugin não foi instalado. Remova e instale de novo.")

        // Removing from 16 runs marketplace remove; if that still fails, shows removal halfway.
        #expect(await service.executeUninstall(for: .claudeCode) == .claudePartialRemove)
        try FileManager.default.removeItem(atPath: failRollbackFlag)
        #expect(await service.executeUninstall(for: .claudeCode) == .notInstalled())
    }

    @Test func `claude detects app moved when helper path changes`() async throws {
        let box = try TempSandbox()
        let oldPaths = box.paths(helperPath: "/Downloads/Nexo.app/Contents/MacOS/nexo-mcp")
        try AgentPluginWriter.writeClaudePlugin(paths: oldPaths)
        try box.writeFile(
            oldPaths.claudeSettingsFile,
            text: "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(oldPaths.claudePluginDirectory.path(percentEncoded: false))\"}}},\"enabledPlugins\":{\"nexo@nexo-local\":true}}\n"
        )
        try box.installScript(named: "claude", body: "if [ \"$1\" = \"--version\" ]; then printf '2.1.358\\n'; exit 0; fi; exit 0")

        let movedPaths = box.paths(helperPath: "/Applications/Nexo.app/Contents/MacOS/nexo-mcp")
        let service = AgentConnectionService(paths: movedPaths, runner: box.runner())
        let entries = await service.discover()
        #expect(entries.first?.status == .appMoved)
        let presentation = AgentRowPresentation.make(from: entries[0], paths: movedPaths)
        #expect(presentation.primaryAction?.title == "Instalar de novo…")
        #expect(presentation.noteText == "O Nexo mudou de pasta. O auxiliar do Claude Code aponta para o lugar antigo.")
    }

    // MARK: Antigravity Install, Cleanup, Symlink Protection, and 22 (cliAgyPartial)

    @Test func `antigravity install failure cleans verified plugin folder and preserves manifest`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let installedDir = paths.antigravityInstalledPluginFolder.path(percentEncoded: false)
        let manifestFile = paths.antigravityImportManifestFile
        try box.writeFile(manifestFile, text: "{\"existing\":true}\n")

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
            Issue.record("expected installAntigravity")
            return
        }
        let outcome = await service.executeInstall(confirmed: plan)
        guard case .finished(.installFailed(let message, let detail)) = outcome else {
            Issue.record("expected installFailed, got \(outcome)")
            return
        }
        #expect(message == "Não foi instalado. Nada do Nexo ficou no Antigravity.")
        #expect(detail == "import_manifest.json: permission denied")
        #expect(!FileManager.default.fileExists(atPath: installedDir))
        // import_manifest.json was never altered by Nexo.
        #expect(try String(contentsOf: manifestFile, encoding: .utf8) == "{\"existing\":true}\n")

        let presentation = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .installFailed(message: message, detail: detail)),
            paths: paths
        )
        #expect(presentation.cliErrorSuffix == "Erro do agy: import_manifest.json: permission denied")
        #expect(presentation.capabilities[2].value == "Não disponível nesta CLI")
    }

    @Test func `antigravity never deletes symlink or foreign plugin folder on failure`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let targetDir = box.root.appending(path: "precious-user-folder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try box.writeFile(targetDir.appending(path: "keep.txt"), text: "do not delete")

        let pluginsParent = paths.antigravityInstalledPluginFolder.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: pluginsParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: paths.antigravityInstalledPluginFolder,
            withDestinationURL: targetDir
        )

        #expect(!AgentDiskInspector.isOwnedAntigravityPluginDirectory(paths: paths))
        #expect(!AgentDiskInspector.removeOwnedAntigravityPluginDirectoryIfPresent(paths: paths))
        #expect(FileManager.default.fileExists(atPath: targetDir.appending(path: "keep.txt").path(percentEncoded: false)))
    }

    @Test func `antigravity undeletable folder yields 22 for install and remove, and deleted folder on failed uninstall yields 02 note`() async throws {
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

        // Write a real owned installed plugin folder.
        try AgentPluginWriter.writeAntigravityPlugin(paths: paths)
        try FileManager.default.createDirectory(at: pluginsParent, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: paths.antigravityPluginDirectory, to: installedDir)

        let service = AgentConnectionService(paths: paths, runner: box.runner())

        // Lock parent directory read-only so Nexo cannot delete the folder (unless running as root).
        let isRoot = geteuid() == 0
        if !isRoot {
            chmod(pluginsParent.path(percentEncoded: false), 0o500)
            let stuckOutcome = await service.executeUninstall(for: .antigravity)
            chmod(pluginsParent.path(percentEncoded: false), 0o700)
            guard case .antigravityPartialRemove(let folderPath, let detail) = stuckOutcome else {
                Issue.record("expected antigravityPartialRemove, got \(stuckOutcome)")
                return
            }
            #expect(folderPath == installedDir.path(percentEncoded: false))
            #expect(detail == "import_manifest.json: invalid json")
            let pres22 = AgentRowPresentation.make(
                from: AgentEntryState(agent: .antigravity, executablePath: nil, status: stuckOutcome),
                paths: paths
            )
            #expect(pres22.primaryAction?.title == "Tentar de novo")
            #expect(pres22.secondaryAction?.title == "Mostrar no Finder")
            #expect(pres22.fullDetail == "Erro do agy: import_manifest.json: invalid json")
            #expect(pres22.noteText == "A remoção falhou, e a pasta do Nexo não pôde ser apagada. Ela está em ~/.gemini/config/plugins/nexo/, e o Antigravity ainda pode carregá-la.")
        }

        // Now parent is writable: agy uninstall fails, Nexo deletes the owned folder -> 02 with leftover note.
        let cleanedOutcome = await service.executeUninstall(for: .antigravity)
        #expect(cleanedOutcome == .notInstalled(
            note: "Removido. Pode ter sobrado uma linha do Nexo em ~/.gemini/config/import_manifest.json."
        ))
        #expect(!FileManager.default.fileExists(atPath: installedDir.path(percentEncoded: false)))
    }

    // MARK: Channels, Codex Gate, Refusals & Version States

    @Test func `staging and debug channels use isolated names and codex is born ready with its own command`() async throws {
        let box = try TempSandbox()
        try box.installScript(named: "codex", body: "if [ \"$1\" = \"--version\" ]; then printf 'codex-cli 0.180.0\\n'; exit 0; fi; exit 0")

        let prodPaths = box.paths(channel: .production)
        let stagingPaths = box.paths(channel: .staging)
        let debugPaths = box.paths(channel: .debug)
        #expect(prodPaths.channel.claudePluginSpec == "nexo@nexo-local")
        #expect(stagingPaths.channel.claudePluginSpec == "nexo-staging@nexo-staging-local")
        #expect(debugPaths.channel.claudePluginSpec == "nexo-debug@nexo-debug-local")

        // Ready with `nexo codex`, whatever is in the folder of Codex, and with nothing to turn on.
        try FileManager.default.createDirectory(at: prodPaths.codexConfigFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[mcp_servers.nexo]\ncommand = \"/elsewhere/nexo-mcp\"\n".utf8).write(to: prodPaths.codexConfigFile)
        let codexService = AgentConnectionService(paths: prodPaths, runner: box.runner())
        let entries = await codexService.discover()
        #expect(entries.count == 1)
        #expect(entries[0].agent == .codex)
        #expect(entries[0].status == .codexDefaultReady)

        let readyPres = AgentRowPresentation.make(from: entries[0], paths: prodPaths)
        #expect(readyPres.statusText == "Pronto")
        #expect(readyPres.noteText == "Abra com “nexo codex”. O comando “codex” continua como é.")
        #expect(readyPres.primaryAction == nil && readyPres.secondaryAction == nil)

        let connectedOne = AgentRowPresentation.make(
            from: AgentEntryState(agent: .codex, executablePath: nil, status: .codexConnected(openBeforeCount: 1)),
            paths: prodPaths
        )
        #expect(connectedOne.noteText == "Ligado também com “codex”. 1 Codex aberto antes disso não está ligado.")
        #expect(connectedOne.secondaryAction?.title == "Desligar com “codex”…")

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

    @Test func `antigravity full lifecycle install, app moved detection, uninstall, and missing CLI`() async throws {
        let box = try TempSandbox()
        let paths = box.paths()
        let installedDir = paths.antigravityInstalledPluginFolder.path(percentEncoded: false)
        let manifestPath = paths.antigravityImportManifestFile.path(percentEncoded: false)

        let agyScript = try box.installScript(named: "agy", body: """
        if [ "$1" = "--version" ]; then printf 'agy 1.6.5\\n'; exit 0; fi
        if [ "$1" = "plugin" ] && [ "$2" = "install" ]; then
            rm -rf "\(installedDir)"
            mkdir -p "$(dirname "\(installedDir)")"
            cp -R "$3" "\(installedDir)"
            printf '{"plugins":["nexo"]}\\n' > "\(manifestPath)"
            exit 0
        fi
        if [ "$1" = "plugin" ] && [ "$2" = "uninstall" ]; then
            rm -rf "\(installedDir)"
            printf '{"plugins":[]}\\n' > "\(manifestPath)"
            exit 0
        fi
        exit 1
        """)

        let service = AgentConnectionService(paths: paths, runner: box.runner())
        guard case .confirm(.installAntigravity(let plan)) = await service.prepareInstall(for: .antigravity) else {
            Issue.record("expected installAntigravity confirmation")
            return
        }
        #expect(plan.commands == [["plugin", "install", paths.antigravityPluginDirectory.path(percentEncoded: false)]])
        #expect(plan.targetFiles == ["~/.gemini/config/plugins/nexo/", "~/.gemini/config/import_manifest.json"])
        #expect(await service.executeInstall(confirmed: plan) == .finished(.ready(justInstalled: true)))

        // Moving the app makes the installed plugin point to the old helper path.
        let movedPaths = box.paths(helperPath: "/Applications/Moved/Nexo.app/Contents/MacOS/nexo-mcp")
        let movedService = AgentConnectionService(paths: movedPaths, runner: box.runner())
        #expect(await movedService.discover().first?.status == .appMoved)

        // Uninstall cleanly removes the plugin folder.
        #expect(await service.executeUninstall(for: .antigravity) == .notInstalled())
        #expect(!FileManager.default.fileExists(atPath: installedDir))

        // CLI removed while panel is open -> cliMissing.
        try FileManager.default.removeItem(at: agyScript)
        #expect(await service.prepareInstall(for: .antigravity) == .blocked(.cliMissing))
        let missingPres = AgentRowPresentation.make(
            from: AgentEntryState(agent: .antigravity, executablePath: nil, status: .cliMissing),
            paths: paths
        )
        #expect(missingPres.noteText == "O Antigravity não foi encontrado neste Mac.")
        #expect(missingPres.primaryAction == nil)
    }
}
