import AppKit
@testable import NexoProtocol
import NexoTestSupport
@testable import NexoUI
import Synchronization
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct AgentConnectionScreensTests {
    /// Controlled fake CLI runner for window tests; never touches real CLIs or user config.
    final class ScriptedRunner: AgentCLIRunning, @unchecked Sendable {
        struct State {
            var executables: [String: String] = [:]
            var searchHandler: (@Sendable (String) async -> [String])?
            var handler: (@Sendable (String, [String]) async throws(AgentCLIRunFailure) -> AgentCLIRunResult)?
            var recorded: [(executable: String, arguments: [String])] = []
        }

        private let state: Mutex<State>

        init(
            executables: [String: String] = [:],
            handler: (@Sendable (String, [String]) async throws(AgentCLIRunFailure) -> AgentCLIRunResult)? = nil,
            searchHandler: (@Sendable (String) async -> [String])? = nil
        ) {
            state = Mutex(State(executables: executables, searchHandler: searchHandler, handler: handler))
        }

        var recorded: [(executable: String, arguments: [String])] {
            state.withLock { $0.recorded }
        }

        func searchPaths(home: String) async -> [String] {
            let searchHandler = state.withLock { $0.searchHandler }
            if let searchHandler {
                return await searchHandler(home)
            }
            return ["/fake/bin"]
        }

        func findExecutable(named name: String, in paths: [String]) -> String? {
            state.withLock { $0.executables[name] }
        }

        func run(
            executable: String,
            arguments: [String],
            environment: [String: String],
            workingDirectory: String?,
            timeout: Duration,
            outputLimit: Int
        ) async throws(AgentCLIRunFailure) -> AgentCLIRunResult {
            let handler = state.withLock { state -> (@Sendable (String, [String]) async throws(AgentCLIRunFailure) -> AgentCLIRunResult)? in
                state.recorded.append((executable, arguments))
                return state.handler
            }
            if let handler {
                return try await handler(executable, arguments)
            }
            return AgentCLIRunResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private func samplePaths(home: String = "/tmp/sample-user") -> AgentChannelPaths {
        AgentChannelPaths(
            channel: .production,
            dataBase: URL(filePath: home + "/Library/Application Support/Nexo", directoryHint: .isDirectory),
            home: home,
            mcpHelperPath: "/Applications/Nexo.app/Contents/MacOS/nexo-mcp",
            appVersion: "1.0.0"
        )
    }

    // MARK: Menu, Panel Geometry, and Design Board Measurements

    @Test func `Nexo menu item validates and opens the panel at exact board frames in regular and narrow windows`() async throws {
        let scene = Scene()
        scene.controller.environment.agentCLIRunner = ScriptedRunner()
        await scene.controller.start()
        defer { scene.controller.shutDown() }

        let appMenu = try #require(NexoApp.menu(channel: .production).items.first?.submenu)
        let menuItem = try #require(appMenu.item(withTitle: "Conexão entre agentes…"))
        #expect(menuItem.action == #selector(CanvasWindow.toggleAgentConnectionPanel))
        #expect(scene.window.validateMenuItem(menuItem))

        scene.window.toggleAgentConnectionPanel(menuItem)
        let panel = try #require(scene.canvas.agentConnectionPanel)
        scene.window.layoutIfNeeded()

        // Below the title of the window and beside its edge, as tall as what it shows.
        for (window, look, top) in [(Metrics.window, .regular, 70), (Metrics.minWindow, .compact, 62)] as [(CGSize, Metrics.AgentList, CGFloat)] {
            scene.window.setContentSize(window)
            scene.window.layoutIfNeeded()
            #expect(panel.model.look == look)
            #expect(panel.frame.minX == window.width - 20 - look.width && panel.frame.width == look.width && panel.frame.minY == top)
            let height = look.height(of: panel.model.presentations, isDiscovering: panel.model.isDiscovering)
            #expect(panel.frame.height == min(height, window == Metrics.window ? 636 : 352))
        }

        // Esc closes the panel.
        scene.esc()
        #expect(scene.canvas.agentConnectionPanel == nil)
    }

    @Test func `the panel is as tall as what it shows, and scrolls when it does not fit`() async throws {
        let scene = Scene()
        let model = AgentConnectionPanelModel(theme: .light, paths: samplePaths(), entries: [], onAction: { _ in }, onClose: {})
        let host = AgentConnectionPanelHostView(model: model)
        scene.canvas.show(sidePanel: host)
        func height() -> CGFloat {
            scene.window.layoutIfNeeded()
            return host.frame.height
        }
        func canScroll() async -> Bool {
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
            scene.window.layoutIfNeeded()
            guard let list = firstList(in: host), let content = list.documentView else { return false }
            return content.frame.height > list.contentView.bounds.height + 2
        }

        // Without any agent: the title, two lines of 22 and one of them below, each from the regular measures.
        let empty = height()
        #expect(empty > 160 && empty < 210)
        model.isDiscovering = true
        let discovering = height()
        #expect(discovering > 160 && discovering < 230)

        let ready = AgentEntryState(agent: .claudeCode, executablePath: "/fake/claude", status: .notInstalled())
        model.isDiscovering = false
        model.entries = [ready]
        let one = height()
        model.entries = [ready, AgentEntryState(agent: .antigravity, executablePath: "/fake/agy", status: .notInstalled())]
        // Divider, 19 above the name, 30 to the first of three rows of 25, and 12 to the next divider.
        let extraHeight: CGFloat = 1 + 19 + 30 + 75 + 12
        #expect(height() - one == extraHeight)
        #expect(await !canScroll())

        // What does not fit scrolls, in the smallest window.
        scene.window.setContentSize(Metrics.minWindow)
        model.entries.append(AgentEntryState(agent: .codex, executablePath: "/fake/codex", status: .codexDefaultReady))
        #expect(height() == 352)
        #expect(await canScroll())
        #expect(scene.canvas.bounds.contains(host.frame))
    }

    private func firstList(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        for child in view.subviews {
            if let found = firstList(in: child) { return found }
        }
        return nil
    }

    // MARK: Confirmation Dialogs Geometry, Copy, Height, No Trailing Slash (03, 09, 17, Reinstall)

    @Test func `confirmation dialogs match board widths, height of 03, no trailing slash, and exact copy`() async throws {
        let scene = Scene()
        let paths = samplePaths()
        let claudePlan = AgentConnectionService(paths: paths, runner: ScriptedRunner())
            .buildInstallPlan(for: .claudeCode, executable: "/fake/claude", inspection: .init(diskState: .notInstalled, fingerprint: "f"))
        let claudeReinstallPlan = AgentConnectionService(paths: paths, runner: ScriptedRunner())
            .buildInstallPlan(for: .claudeCode, executable: "/fake/claude", inspection: .init(diskState: .appMoved, fingerprint: "f"))
        let agyPlan = AgentConnectionService(paths: paths, runner: ScriptedRunner())
            .buildInstallPlan(for: .antigravity, executable: "/fake/agy", inspection: .init(diskState: .notInstalled, fingerprint: "f"))

        // 03 (`cliAsk`): as tall as its text, and command path has no trailing slash.
        let ask03Content = DialogContent.cliAskClaude(plan: claudePlan)
        #expect(!claudePlan.displayCommands.joined(separator: "\n").contains("/plugins/claude/"))
        let dialog03 = DialogView(ask03Content, theme: .light) { _ in }
        scene.canvas.show(dialog: dialog03)
        scene.window.layoutIfNeeded()
        #expect(dialog03.card.frame.width == 539)
        #expect(dialog03.card.frame.height == 479)
        scene.canvas.show(dialog: nil)

        // Reinstall confirmation matches Design copy.
        let reinstallContent = DialogContent.cliAskClaude(plan: claudeReinstallPlan)
        #expect(reinstallContent.title == "Reinstalar o auxiliar no Claude Code?")
        #expect(reinstallContent.buttons.map(\.title) == ["Agora não", "Reinstalar"])
        let reinstallTexts = reinstallContent.blocks.compactMap { block -> String? in
            if case .support(let text) = block { return text }
            return nil
        }
        #expect(reinstallTexts == [
            "Eles gravam nos mesmos lugares da instalação: ~/.claude/settings.json e ~/.claude/plugins/. Login e credenciais não são tocados.",
            "Vale para todos os projetos, quando o Claude Code abrir de novo.",
        ])

        // 17 (`cliAskAgy`) explicitly names both helper and hook ("auxiliar e o gancho").
        let ask17Content = DialogContent.cliAskAntigravity(plan: agyPlan)
        let ask17Support = ask17Content.blocks.compactMap { block -> String? in
            if case .support(let text) = block { return text }
            return nil
        }.joined(separator: " ")
        #expect(ask17Support.contains("auxiliar"))
        #expect(ask17Support.contains("gancho"))

        let cases: [(DialogContent, String, String)] = [
            (ask03Content, "Agora não", "Instalar"),
            (reinstallContent, "Agora não", "Reinstalar"),
            (ask17Content, "Agora não", "Instalar"),
            (.cliRemove(.claudeCode), "Voltar", "Remover"),
            (.cliRemove(.antigravity), "Voltar", "Remover"),
        ]

        for (content, firstButton, secondButton) in cases {
            var answered: Int?
            let dialog = DialogView(content, theme: .light) { answered = $0 }
            scene.canvas.show(dialog: dialog)
            scene.window.layoutIfNeeded()

            #expect(dialog.card.frame.width == 539)
            #expect(dialog.buttons.count == 2)
            #expect(dialog.buttons[0].label.text == firstButton)
            #expect(dialog.buttons[1].label.text == secondButton)
            #expect(scene.window.firstResponder === dialog.buttons[0])

            scene.window.setContentSize(Metrics.minWindow)
            scene.window.layoutIfNeeded()
            // All of it, with nothing to scroll.
            #expect(dialog.card.frame.width == 490 && dialog.scrollArea?.canScroll == false)
            #expect(dialog.card.frame.minY >= 12 && dialog.card.frame.maxY <= Metrics.minWindow.height - 12)

            dialog.apply(.dark)
            scene.esc()
            #expect(answered == 0)

            scene.window.setContentSize(Metrics.window)
            scene.canvas.show(dialog: nil)
        }
    }

    // MARK: Review Item 8 — Sticky Last Outcome & Stale Discover Protection

    @Test func `closing panel while installing keeps running, preserves last outcome on reopen, and stale discover cannot overwrite it`() async throws {
        let tempHome = TestFolder.new("home")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        let tempBase = TestFolder.new("base")
        let claudeDir = AgentTextSanitizer.stripTrailingSlash(
            tempBase.appending(path: "plugins/claude", directoryHint: .isDirectory).path(percentEncoded: false)
        )
        let settingsFile = tempHome.appending(path: ".claude/settings.json", directoryHint: .notDirectory)

        let releaseInstall = AsyncStream<Void>.makeStream()
        let startedInstall = AsyncStream<Void>.makeStream()
        let finishedInstall = AsyncStream<Void>.makeStream()
        let releaseStaleDiscover = AsyncStream<Void>.makeStream()
        let blockNextSearch = Mutex(false)

        let runner = ScriptedRunner(
            executables: ["claude": "/fake/claude"],
            handler: { _, arguments in
                if arguments == ["--version"] {
                    return AgentCLIRunResult(exitCode: 0, stdout: "2.1.358\n", stderr: "")
                }
                if arguments.first == "plugin", arguments.dropFirst().first == "marketplace" {
                    startedInstall.continuation.yield()
                    for await _ in releaseInstall.stream { break }
                    try? FileManager.default.createDirectory(at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let json = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(claudeDir)\"}}}}\n"
                    try? Data(json.utf8).write(to: settingsFile)
                    return AgentCLIRunResult(exitCode: 0, stdout: "ok\n", stderr: "")
                }
                if arguments.first == "plugin", arguments.dropFirst().first == "install" {
                    try? FileManager.default.createDirectory(at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let json = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(claudeDir)\"}}},\"enabledPlugins\":{\"nexo@nexo-local\":true}}\n"
                    try? Data(json.utf8).write(to: settingsFile)
                    finishedInstall.continuation.yield()
                    return AgentCLIRunResult(exitCode: 0, stdout: "ok\n", stderr: "")
                }
                return AgentCLIRunResult(exitCode: 0, stdout: "ok\n", stderr: "")
            },
            searchHandler: { _ in
                let shouldBlock = blockNextSearch.withLock { flag -> Bool in
                    let current = flag
                    flag = false
                    return current
                }
                if shouldBlock {
                    for await _ in releaseStaleDiscover.stream { break }
                }
                return ["/fake/bin"]
            }
        )

        let scene = Scene(base: tempBase, home: tempHome.path(percentEncoded: false))
        scene.controller.environment.agentCLIRunner = runner
        scene.controller.environment.channel = .production
        await scene.controller.start()
        defer { scene.controller.shutDown() }

        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.agent == .claudeCode
        })

        let panel = try #require(scene.canvas.agentConnectionPanel)
        panel.model.onAction(.install(.claudeCode))
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.dialog?.title.text == "Instalar o auxiliar no Claude Code?"
        })
        let dialog = try #require(scene.canvas.dialog)

        dialog.buttons[1].onClick?()
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .installing
        })
        for await _ in startedInstall.stream { break }

        // Close panel while command is running, then reopen so a stale discover starts before finish. The install looked for the
        // CLI before its command, so the next search is the one of that discover.
        blockNextSearch.withLock { $0 = true }
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.canvas.agentConnectionPanel == nil)
        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) { blockNextSearch.withLock { !$0 } })

        // Finish the install while the stale discover is still blocked.
        releaseInstall.continuation.yield()
        releaseInstall.continuation.finish()
        for await _ in finishedInstall.stream { break }
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .ready(justInstalled: true)
        })

        // Now release the stale discover: it MUST NOT overwrite `.ready(justInstalled: true)`.
        releaseStaleDiscover.continuation.yield()
        releaseStaleDiscover.continuation.finish()
        try await Task.sleep(for: .milliseconds(50))
        #expect(scene.canvas.agentConnectionPanel?.model.entries.first?.status == .ready(justInstalled: true))

        // Reopening while plugin stays `.ready` keeps "Vale quando o Claude Code abrir de novo." visible.
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.presentations.first?.noteText == "Vale quando o Claude Code abrir de novo."
        })
        #expect(scene.canvas.agentConnectionPanel?.model.entries.first?.status == .ready(justInstalled: true))

        // First refusal clears the "just installed" note and takes priority across reopens.
        let date = try #require(Calendar.current.date(bySettingHour: 14, minute: 42, second: 0, of: .now))
        scene.controller.agentConnection.record(
            HandoffRefusal(terminal: TerminalID(), from: [.codex], to: .claudeCode, reason: .unknown),
            at: date
        )
        #expect(scene.canvas.agentConnectionPanel?.model.entries.first?.status == .ready(justInstalled: false))
        #expect(scene.canvas.agentConnectionPanel?.model.presentations.first?.noteText == "Às 14:42, nada foi enviado: a conversa não foi identificada.")
    }

    @Test func `sticky outcome keeps failed command across reopen, yields to newer version or missing CLI, and gives priority to post-install refusal`() async throws {
        let tempHome = TestFolder.new("home")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        let tempBase = TestFolder.new("base")
        let claudeDir = AgentTextSanitizer.stripTrailingSlash(
            tempBase.appending(path: "plugins/claude", directoryHint: .isDirectory).path(percentEncoded: false)
        )
        let settingsFile = tempHome.appending(path: ".claude/settings.json", directoryHint: .notDirectory)

        let versionString = Mutex("2.1.358\n")
        let failInstall = Mutex(true)
        let runner = ScriptedRunner(executables: ["claude": "/fake/claude"]) { _, arguments in
            if arguments == ["--version"] {
                return AgentCLIRunResult(exitCode: 0, stdout: versionString.withLock { $0 }, stderr: "")
            }
            if failInstall.withLock({ $0 }) {
                return AgentCLIRunResult(exitCode: 1, stdout: "", stderr: "permission denied")
            }
            if arguments.first == "plugin", arguments.dropFirst().first == "marketplace" {
                try? FileManager.default.createDirectory(at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                let json = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(claudeDir)\"}}}}\n"
                try? Data(json.utf8).write(to: settingsFile)
                return AgentCLIRunResult(exitCode: 0, stdout: "ok\n", stderr: "")
            }
            if arguments.first == "plugin", arguments.dropFirst().first == "install" {
                let json = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(claudeDir)\"}}},\"enabledPlugins\":{\"nexo@nexo-local\":true}}\n"
                try? Data(json.utf8).write(to: settingsFile)
                return AgentCLIRunResult(exitCode: 0, stdout: "ok\n", stderr: "")
            }
            return AgentCLIRunResult(exitCode: 0, stdout: "ok\n", stderr: "")
        }

        let scene = Scene(base: tempBase, home: tempHome.path(percentEncoded: false))
        scene.controller.environment.agentCLIRunner = runner
        scene.controller.environment.channel = .production
        await scene.controller.start()
        defer { scene.controller.shutDown() }

        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .notInstalled()
        })

        // 1. Trigger install that fails -> `.installFailed` stays sticky when reopening with accepted version.
        scene.canvas.agentConnectionPanel?.model.onAction(.install(.claudeCode))
        #expect(await waitUntil(.seconds(10)) { scene.canvas.dialog != nil })
        scene.canvas.dialog?.buttons[1].onClick?()
        #expect(await waitUntil(.seconds(10)) {
            if case .installFailed = scene.canvas.agentConnectionPanel?.model.entries.first?.status { return true }
            return false
        })

        scene.controller.closeAgentConnectionPanel()
        #expect(scene.controller.openAgentConnectionPanel())
        try await Task.sleep(for: .milliseconds(50))
        guard case .installFailed = scene.canvas.agentConnectionPanel?.model.entries.first?.status else {
            Issue.record("expected failed install to stay sticky across reopen with accepted version")
            return
        }

        // 2. If CLI version becomes unrecognized (3.0.0) on reopen -> fresh version state overrides sticky outcome.
        versionString.withLock { $0 = "3.0.0\n" }
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .versionUnrecognized(isInstalled: false)
        })

        // 3. Back to accepted version and succeed install -> refusal arriving AFTER install wins over "Vale quando abrir de novo.".
        versionString.withLock { $0 = "2.1.358\n" }
        failInstall.withLock { $0 = false }
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            switch scene.canvas.agentConnectionPanel?.model.entries.first?.status {
            case .notInstalled, .installFailed: true
            default: false
            }
        })
        scene.canvas.agentConnectionPanel?.model.onAction(.install(.claudeCode))
        #expect(await waitUntil(.seconds(10)) { scene.canvas.dialog != nil })
        scene.canvas.dialog?.buttons[1].onClick?()
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .ready(justInstalled: true)
        })
        #expect(scene.canvas.agentConnectionPanel?.model.presentations.first?.noteText == "Vale quando o Claude Code abrir de novo.")

        let date = try #require(Calendar.current.date(bySettingHour: 14, minute: 42, second: 0, of: .now))
        scene.controller.agentConnection.record(
            HandoffRefusal(terminal: TerminalID(), from: [.codex], to: .claudeCode, reason: .unknown),
            at: date
        )
        #expect(scene.canvas.agentConnectionPanel?.model.presentations.first?.noteText == "Às 14:42, nada foi enviado: a conversa não foi identificada.")

        // 4. If CLI later leaves `.ready` (unrecognized 3.0.0), reopening shows `.versionUnrecognized` and clears any "just installed" note.
        versionString.withLock { $0 = "3.0.0\n" }
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .versionUnrecognized(isInstalled: true)
        })
    }

    @Test func `installing again that fails leaves the questions for after it, until the hook is there`() async throws {
        let tempHome = TestFolder.new("home"), tempBase = TestFolder.new("base")
        // What the panel finds of the other CLI tells that it looked again.
        let codexAnswers = Mutex(false), claudeAnswers = Mutex(true)
        let runner = ScriptedRunner(executables: ["claude": "/fake/claude", "codex": "/fake/codex"]) { executable, arguments in
            let answers = executable == "/fake/claude" ? claudeAnswers.withLock { $0 } : codexAnswers.withLock { $0 }
            return AgentCLIRunResult(exitCode: answers && arguments == ["--version"] ? 0 : 1, stdout: "2.1.358\n", stderr: "")
        }
        let paths = AgentChannelPaths(
            channel: .production, dataBase: tempBase, home: tempHome.path(percentEncoded: false),
            mcpHelperPath: "/tmp/sample-user/nexo-mcp", appVersion: "1.0.0"
        )
        // It comes before the plugin: with the folder already there it would not write the list of projects.
        let scene = Scene(base: tempBase, home: tempHome.path(percentEncoded: false))
        let plugin = paths.claudePluginPath
        let settings = "{\"extraKnownMarketplaces\":{\"nexo-local\":{\"source\":{\"source\":\"directory\",\"path\":\"\(plugin)\"}}},"
            + "\"enabledPlugins\":{\"nexo@nexo-local\":true}}"
        let settingsFile = tempHome.appending(path: ".claude/settings.json", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(settings.utf8).write(to: settingsFile)
        try AgentPluginWriter.writeClaudePlugin(paths: paths, hasQuestionHook: false)
        // Something else is in the place of the folder of the hook.
        let hooks = paths.claudePluginDirectory.appending(path: "\(paths.channel.pluginName)/hooks", directoryHint: .notDirectory)
        try Data("x".utf8).write(to: hooks)

        scene.controller.environment.agentCLIRunner = runner
        scene.controller.environment.channel = .production
        await scene.controller.start()
        defer { scene.controller.shutDown() }
        func installStatus(of agent: AgentCLIKind) -> AgentInstallStatus? {
            scene.canvas.agentConnectionPanel?.model.entries.first { $0.agent == agent }?.status
        }
        var status: AgentInstallStatus? { installStatus(of: .claudeCode) }
        var receives: String? {
            scene.canvas.agentConnectionPanel?.model.presentations.first { $0.agent == .claudeCode }?.capabilities.last?.value
        }
        var hasFailed: Bool { if case .installFailed = status { true } else { false } }
        func installAgain() async throws {
            scene.canvas.agentConnectionPanel?.model.onAction(.reinstall(.claudeCode))
            try #require(await waitUntil(.seconds(10)) { scene.canvas.dialog != nil })
            scene.canvas.dialog?.buttons[1].onClick?()
        }
        #expect(scene.controller.openAgentConnectionPanel())
        try #require(await waitUntil(.seconds(10)) { status == .claudeOutdated })
        #expect(receives == "Depois de reinstalar")

        try await installAgain()
        try #require(await waitUntil(.seconds(10)) { hasFailed })
        #expect(receives == "Depois de reinstalar")
        // What a new look at the disk finds is the same.
        #expect(installStatus(of: .codex) == .versionCheckFailed)
        codexAnswers.withLock { $0 = true }
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.controller.openAgentConnectionPanel())
        try #require(await waitUntil(.seconds(10)) { installStatus(of: .codex).map { $0 != .versionCheckFailed } == true })
        #expect(hasFailed && receives == "Depois de reinstalar")

        // Nor does a Claude Code that does not say its version change it, when the panel opens or the person asks again.
        func askVersion() { scene.canvas.agentConnectionPanel?.model.onAction(.retryVersionCheck(.claudeCode)) }
        claudeAnswers.withLock { $0 = false }
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.controller.openAgentConnectionPanel())
        try #require(await waitUntil(.seconds(10)) { status == .versionCheckFailed })
        #expect(receives == "Depois de reinstalar")
        askVersion()
        #expect(status == .preparing && receives == "Depois de reinstalar")
        try #require(await waitUntil(.seconds(10)) { status == .versionCheckFailed })
        #expect(receives == "Depois de reinstalar")
        claudeAnswers.withLock { $0 = true }
        askVersion()
        try #require(await waitUntil(.seconds(10)) { status == .claudeOutdated })
        #expect(receives == "Depois de reinstalar")

        try FileManager.default.removeItem(at: hooks)
        try await installAgain()
        #expect(await waitUntil(.seconds(10)) { status == .ready(justInstalled: true) })
        #expect(receives == "Disponível")
    }

    // MARK: Agent Artwork Icons in Panel (AgentIconView)

    @Test func `panel draws each agent's own untinted artwork in the active light and dark theme`() throws {
        #expect(AgentCLIKind.claudeCode.agent == .claudeCode)
        #expect(AgentCLIKind.codex.agent == .codex)
        #expect(AgentCLIKind.antigravity.agent == .antigravity)

        let scene = Scene()
        let paths = samplePaths()
        let entries: [AgentEntryState] = [
            AgentEntryState(agent: .claudeCode, executablePath: "/fake/claude", status: .notInstalled()),
            AgentEntryState(agent: .codex, executablePath: "/fake/codex", status: .codexDefaultReady),
            AgentEntryState(agent: .antigravity, executablePath: "/fake/agy", status: .notInstalled()),
        ]
        let model = AgentConnectionPanelModel(
            theme: .light,
            paths: paths,
            entries: entries,
            onAction: { _ in },
            onClose: {}
        )
        let host = AgentConnectionPanelHostView(model: model)
        scene.canvas.show(sidePanel: host)

        func averageY(of target: ColorValue, in shot: NSBitmapImageRep, xRange: Range<Int>, tolerance: Int = 28) -> Double? {
            var sumY = 0
            var count = 0
            for y in 0..<shot.pixelsHigh {
                for x in xRange {
                    let c = shot.color(x, y)
                    if abs(Int(c.r) - Int(target.r)) <= tolerance
                        && abs(Int(c.g) - Int(target.g)) <= tolerance
                        && abs(Int(c.b) - Int(target.b)) <= tolerance {
                        sumY += y
                        count += 1
                    }
                }
            }
            return count > 0 ? Double(sumY) / Double(count) : nil
        }

        let themeCases: [(Theme, NSAppearance.Name, ColorValue, ColorValue, ColorValue)] = [
            // Light: toucan beak orange, seahorse green, hummingbird magenta.
            (.light, .aqua, ColorValue(0xFA921C), ColorValue(0x106840), ColorValue(0xD9267A)),
            // Dark: toucan beak orange, seahorse green, hummingbird magenta.
            (.dark, .darkAqua, ColorValue(0xFFA838), ColorValue(0x22A668), ColorValue(0xFF6AB2)),
        ]

        // The column of the icons, at 2 pixels per point.
        let start = Int(Metrics.AgentList.regular.modal.margin), iconColumns = start * 2..<(start + Int(Metrics.AgentList.icon)) * 2
        for (theme, appearance, claudeHue, codexHue, agyHue) in themeCases {
            scene.window.appearance = NSAppearance(named: appearance)
            scene.canvas.viewDidChangeEffectiveAppearance()
            #expect(model.theme == theme)
            scene.window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()

            let shot = try scene.screenshot(host, pixelsPerPoint: 2)
            let claudeY = try #require(averageY(of: claudeHue, in: shot, xRange: iconColumns), "Claude untinted icon missing in \(theme)")
            let codexY = try #require(averageY(of: codexHue, in: shot, xRange: iconColumns), "Codex untinted icon missing in \(theme)")
            let agyY = try #require(averageY(of: agyHue, in: shot, xRange: iconColumns), "Antigravity untinted icon missing in \(theme)")
            #expect(claudeY < codexY && codexY < agyY)
        }
    }

    // MARK: Review Item 10 — Focus Ring Guard on Space/Return & Retry on Removal

    @Test func `space and return ignore unfocused panel and retry on removal runs removal`() async throws {
        let scene = Scene()
        let paths = samplePaths()
        let entries: [AgentEntryState] = [
            AgentEntryState(agent: .claudeCode, executablePath: "/fake/claude", status: .removeFailed(message: "Não foi removido.", detail: nil)),
            AgentEntryState(
                agent: .antigravity,
                executablePath: "/fake/agy",
                status: .antigravityPartialInstall(folderPath: "/tmp/sample-user/.gemini/config/plugins/nexo", detail: "denied")
            ),
        ]
        var triggered: [AgentRowAction] = []
        var closed = false
        let model = AgentConnectionPanelModel(
            theme: .light,
            paths: paths,
            entries: entries,
            onAction: { triggered.append($0) },
            onClose: { closed = true }
        )
        let host = AgentConnectionPanelHostView(model: model)
        scene.canvas.show(sidePanel: host)
        scene.window.layoutIfNeeded()

        // Without visible focus ring (initial state on open), Space and Return do NOTHING.
        #expect(!model.showsFocusRing)
        scene.key(" ")
        scene.key("\r")
        #expect(triggered.isEmpty)
        #expect(!closed)

        #expect(model.focusOrder == [.action(.claudeCode), .action(.antigravity), .secondary(.antigravity), .close])

        // First Tab focuses Claude "Tentar de novo" on removal failure -> `.retryRemove`.
        scene.key("\t")
        #expect(model.showsFocusRing && model.focus == .action(.claudeCode))
        scene.key("\r")
        #expect(triggered.last == .retryRemove(.claudeCode))

        // Tab -> Antigravity action, Tab -> Mostrar no Finder, Space activates it.
        scene.key("\t")
        #expect(model.focus == .action(.antigravity))
        scene.key("\t")
        #expect(model.focus == .secondary(.antigravity))
        scene.key(" ")
        #expect(triggered.last == .revealInFinder("/tmp/sample-user/.gemini/config/plugins/nexo"))

        // Tab -> close X, Space activates close.
        scene.key("\t")
        #expect(model.focus == .close)
        scene.key(" ")
        #expect(closed)

        // Theme switch propagates to panel model.
        scene.window.appearance = NSAppearance(named: .darkAqua)
        scene.canvas.viewDidChangeEffectiveAppearance()
        #expect(model.theme == .dark)
    }

    @Test func `losing focused action clears focus ring so a second return cannot act on another CLI`() {
        let scene = Scene()
        let paths = samplePaths()
        var triggered: [AgentRowAction] = []
        let model = AgentConnectionPanelModel(
            theme: .light,
            paths: paths,
            entries: [
                AgentEntryState(agent: .claudeCode, executablePath: "/fake/claude", status: .notInstalled()),
                AgentEntryState(
                    agent: .antigravity,
                    executablePath: "/fake/agy",
                    status: .antigravityPartialRemove(folderPath: "/tmp/sample-user/.gemini/config/plugins/nexo", detail: "err")
                ),
            ],
            onAction: { triggered.append($0) },
            onClose: {}
        )
        let host = AgentConnectionPanelHostView(model: model)
        scene.canvas.show(sidePanel: host)
        scene.window.layoutIfNeeded()

        // Focus Claude's "Instalar…" with Tab and press Return.
        scene.key("\t")
        #expect(model.showsFocusRing && model.focus == .action(.claudeCode))
        scene.key("\r")
        #expect(triggered == [.install(.claudeCode)])

        // Row transitions to `.preparing` (button disappears): focus ring MUST clear.
        model.entries[0].status = .preparing
        #expect(!model.showsFocusRing)

        // A second Return must NOT accidentally trigger Antigravity's action.
        scene.key("\r")
        #expect(triggered.count == 1)
    }

    // MARK: Review Item 11 — Preparing State, Double-Click Coalescing, Abort on Panel Close or Other Modal

    @Test func `preparing shows status, coalesces double clicks, and aborts if panel closes or another dialog opens`() async throws {
        let tempHome = TestFolder.new("home")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        let tempBase = TestFolder.new("base")

        let holdVersion = Mutex(false)
        let versionStarted = AsyncStream<Void>.makeStream()
        let releaseVersion = Mutex<AsyncStream<Void>.Continuation?>(nil)
        let versionCalls = Mutex(0)

        let runner = ScriptedRunner(executables: ["claude": "/fake/claude"]) { _, arguments in
            if arguments == ["--version"] {
                versionCalls.withLock { $0 += 1 }
                let shouldHold = holdVersion.withLock { $0 }
                if shouldHold {
                    let stream = AsyncStream<Void>.makeStream()
                    releaseVersion.withLock { $0 = stream.continuation }
                    versionStarted.continuation.yield()
                    for await _ in stream.stream { break }
                }
                return AgentCLIRunResult(exitCode: 0, stdout: "2.1.358\n", stderr: "")
            }
            return AgentCLIRunResult(exitCode: 0, stdout: "", stderr: "")
        }

        let scene = Scene(base: tempBase, home: tempHome.path(percentEncoded: false))
        scene.controller.environment.agentCLIRunner = runner
        await scene.controller.start()
        defer { scene.controller.shutDown() }

        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .notInstalled()
        })

        // 1. Double-clicking "Instalar…" shows `.preparing` ("Preparando…") and runs prepareInstall ONLY ONCE.
        let beforeCalls = versionCalls.withLock { $0 }
        holdVersion.withLock { $0 = true }
        let panel = try #require(scene.canvas.agentConnectionPanel)
        panel.model.onAction(.install(.claudeCode))
        panel.model.onAction(.install(.claudeCode))
        #expect(panel.model.entries.first?.status == .preparing)
        #expect(panel.model.presentations.first?.statusText == "Preparando…")
        for await _ in versionStarted.stream { break }
        #expect(versionCalls.withLock { $0 } == beforeCalls + 1)

        // Closing panel while preparing aborts the prompt: dialog must NOT open when version finishes.
        scene.controller.closeAgentConnectionPanel()
        holdVersion.withLock { $0 = false }
        releaseVersion.withLock { cont in
            cont?.yield()
            cont?.finish()
            cont = nil
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(scene.canvas.dialog == nil)

        // 2. Opening another modal while preparing also aborts the CLI confirmation dialog.
        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .notInstalled()
        })
        holdVersion.withLock { $0 = true }
        scene.canvas.agentConnectionPanel?.model.onAction(.install(.claudeCode))
        for await _ in versionStarted.stream { break }

        let otherDialog = DialogView(
            DialogContent(
                title: "Outra pergunta",
                text: "Texto",
                secondary: "",
                buttons: [.init(title: "Voltar"), .init(title: "OK")]
            ),
            theme: .light
        ) { _ in }
        scene.canvas.show(dialog: otherDialog)

        holdVersion.withLock { $0 = false }
        releaseVersion.withLock { cont in
            cont?.yield()
            cont?.finish()
            cont = nil
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(scene.canvas.dialog === otherDialog)
    }

    // MARK: Handoff Refusals in Panel

    @Test func `the last refusal is below the name of who asked, also when it came with the panel closed`() async throws {
        let home = TestFolder.new("home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let scene = Scene(base: TestFolder.new("base"), home: home.path(percentEncoded: false))
        scene.controller.environment.agentCLIRunner = ScriptedRunner(executables: ["claude": "/fake/claude", "agy": "/fake/agy"]) {
            executable, _ in
            AgentCLIRunResult(exitCode: 0, stdout: executable == "/fake/claude" ? "2.1.358\n" : "1.2.3\n", stderr: "")
        }
        await scene.controller.start()
        defer { scene.controller.shutDown() }
        func note(_ agent: AgentCLIKind) -> String? {
            guard let model = scene.canvas.agentConnectionPanel?.model else { return nil }
            return model.entries.first { $0.agent == agent }?.lastRefusal?.panelNote
        }

        let toClaude = HandoffRefusal(terminal: TerminalID(), from: [.codex], to: .claudeCode, reason: .unknown)
        let date = try #require(Calendar.current.date(bySettingHour: 14, minute: 42, second: 0, of: .now))
        scene.controller.agentConnection.record(toClaude, at: date)
        #expect(scene.controller.openAgentConnectionPanel())
        #expect(await waitUntil(.seconds(10)) { scene.canvas.agentConnectionPanel?.model.entries.count == 2 })
        #expect(note(.claudeCode) == "Às 14:42, nada foi enviado: a conversa não foi identificada.")
        #expect(note(.antigravity) == nil)

        // As the service tells it, with the panel open (including `.notGathered`).
        let toAntigravity = HandoffRefusal(terminal: TerminalID(), from: [.claudeCode], to: .antigravity, reason: .notGathered)
        scene.controller.connection.onHandoffRefused?(toAntigravity)
        #expect(note(.antigravity)?.hasSuffix(", nada foi enviado: não deu para reunir o trabalho.") == true)

        // The last one takes the place of the one before.
        let shared = HandoffRefusal(terminal: TerminalID(), from: [.claudeCode], to: .antigravity, reason: .shared)
        scene.controller.agentConnection.record(shared, at: date)
        #expect(note(.antigravity) == "Às 14:42, nada foi enviado: a conversa ficou aberta em dois terminais.")
    }
}
