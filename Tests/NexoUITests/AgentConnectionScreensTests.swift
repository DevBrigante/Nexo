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
    private final class ScriptedRunner: AgentCLIRunning, @unchecked Sendable {
        struct State {
            var executables: [String: String] = [:]
            var handler: (@Sendable (String, [String]) async throws(AgentCLIRunFailure) -> AgentCLIRunResult)?
            var recorded: [(executable: String, arguments: [String])] = []
        }

        private let state: Mutex<State>

        init(
            executables: [String: String] = [:],
            handler: (@Sendable (String, [String]) async throws(AgentCLIRunFailure) -> AgentCLIRunResult)? = nil
        ) {
            state = Mutex(State(executables: executables, handler: handler))
        }

        var recorded: [(executable: String, arguments: [String])] {
            state.withLock { $0.recorded }
        }

        func searchPaths(home: String) async -> [String] { ["/fake/bin"] }

        func findExecutable(named name: String, in paths: [String]) -> String? {
            state.withLock { $0.executables[name] }
        }

        func run(
            executable: String,
            arguments: [String],
            environment: [String: String],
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

    // MARK: Menu & Panel Geometry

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

        // 1120 × 780 (`cliPanel.dc.html`): (670, 70, 430, 636)
        #expect(panel.frame == CGRect(x: 670, y: 70, width: 430, height: 636))

        // 640 × 480 (`cliPanel-estreita.dc.html`): (190, 62, 430, 352)
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(panel.frame == CGRect(x: 190, y: 62, width: 430, height: 352))

        // Esc closes the panel.
        scene.esc()
        #expect(scene.canvas.agentConnectionPanel == nil)
    }

    // MARK: Confirmation Dialogs Geometry & Keyboard (03, 04, 09, 17)

    @Test func `confirmation dialogs match board widths, focus first neutral button, and fit 640x480`() async throws {
        let scene = Scene()
        let paths = samplePaths()
        let claudePlan = AgentConnectionService(paths: paths, runner: ScriptedRunner())
            .buildInstallPlan(for: .claudeCode, executable: "/fake/claude", inspection: .init(diskState: .notInstalled, fingerprint: "f"))
        let agyPlan = AgentConnectionService(paths: paths, runner: ScriptedRunner())
            .buildInstallPlan(for: .antigravity, executable: "/fake/agy", inspection: .init(diskState: .notInstalled, fingerprint: "f"))
        let codexPlan = AgentConnectionService(paths: paths, runner: ScriptedRunner(), includesCodex: true)
            .buildInstallPlan(for: .codex, executable: "/fake/codex", inspection: .init(diskState: .notInstalled, fingerprint: "f"))

        let cases: [(DialogContent, String, String)] = [
            (.cliAskClaude(plan: claudePlan), "Agora não", "Instalar"),
            (.cliAskAntigravity(plan: agyPlan), "Agora não", "Instalar"),
            (.cliAskCodex(plan: codexPlan), "Agora não", "Ligar"),
            (.cliRemove(agent: .claudeCode, channel: .production), "Voltar", "Remover"),
            (.cliRemove(agent: .antigravity, channel: .production), "Voltar", "Remover"),
            (.cliRemove(agent: .codex, channel: .production), "Voltar", "Desligar"),
        ]

        for (content, firstButton, secondButton) in cases {
            var answered: Int?
            let dialog = DialogView(content, theme: .light) { answered = $0 }
            scene.canvas.show(dialog: dialog)
            scene.window.layoutIfNeeded()

            #expect(dialog.card.frame.width == 490)
            #expect(dialog.buttons.count == 2)
            #expect(dialog.buttons[0].label.text == firstButton)
            #expect(dialog.buttons[1].label.text == secondButton)
            // Focus starts on the button that changes nothing.
            #expect(scene.window.firstResponder === dialog.buttons[0])

            // Narrow 640 × 480 window keeps the whole card inside bounds.
            scene.window.setContentSize(Metrics.minWindow)
            scene.window.layoutIfNeeded()
            #expect(dialog.card.frame.minY >= Metrics.AgentDialog.minMargin)
            #expect(dialog.card.frame.maxY <= Metrics.minWindow.height - Metrics.AgentDialog.minMargin + 1)

            // Dark theme applies cleanly.
            dialog.apply(.dark)

            // Esc answers 0 (cancel).
            scene.esc()
            #expect(answered == 0)

            scene.window.setContentSize(Metrics.window)
            scene.canvas.show(dialog: nil)
        }
    }

    // MARK: End-to-End Panel States & Closing During 05 (`cliInstalling`)

    @Test func `closing panel while installing does not cancel command and shows 06 ready when reopened`() async throws {
        let tempHome = TestFolder.new("home")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        let tempBase = TestFolder.new("base")
        let claudeDir = tempBase.appending(path: "plugins/claude", directoryHint: .isDirectory).path(percentEncoded: false)
        let settingsFile = tempHome.appending(path: ".claude/settings.json", directoryHint: .notDirectory)

        let releaseInstall = AsyncStream<Void>.makeStream()
        let startedInstall = AsyncStream<Void>.makeStream()
        let runner = ScriptedRunner(executables: ["claude": "/fake/claude"]) { _, arguments in
            if arguments == ["--version"] {
                return AgentCLIRunResult(exitCode: 0, stdout: "2.1.358\n", stderr: "")
            }
            if arguments.first == "plugin", arguments.dropFirst().first == "marketplace" {
                startedInstall.continuation.yield()
                for await _ in releaseInstall.stream { break }
                return AgentCLIRunResult(exitCode: 0, stdout: "ok\n", stderr: "")
            }
            if arguments.first == "plugin", arguments.dropFirst().first == "install" {
                try? FileManager.default.createDirectory(at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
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
            scene.canvas.agentConnectionPanel?.model.entries.first?.agent == .claudeCode
        })

        // Trigger "Instalar…" -> opens 03 (`cliAsk`) and hides panel.
        let panel = try #require(scene.canvas.agentConnectionPanel)
        panel.model.onAction(.install, .claudeCode)
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.dialog?.title.text == "Instalar o auxiliar no Claude Code?"
        })
        let dialog = try #require(scene.canvas.dialog)
        #expect(scene.window.firstResponder === dialog.buttons[0])

        // Confirm "Instalar" -> reopens panel in 05 (`cliInstalling`).
        dialog.buttons[1].onClick?()
        #expect(await waitUntil(.seconds(10)) {
            scene.canvas.agentConnectionPanel?.model.entries.first?.status == .installing
        })
        for await _ in startedInstall.stream { break }

        // Close panel while command is still running: operation continues.
        scene.controller.closeAgentConnectionPanel()
        #expect(scene.canvas.agentConnectionPanel == nil)
        #expect(scene.controller.agentConnection.hasInFlightOperations)

        // Let the install finish while panel is closed, then reopen and verify 06 (`cliReady`).
        releaseInstall.continuation.yield()
        releaseInstall.continuation.finish()
        #expect(await waitUntil(.seconds(10)) {
            !scene.controller.agentConnection.hasInFlightOperations
        })

        #expect(scene.controller.openAgentConnectionPanel())
        let reopened = try #require(scene.canvas.agentConnectionPanel)
        #expect(reopened.model.entries.first?.status == .ready(justInstalled: true))
    }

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

        // As the service tells it, with the panel open.
        let toAntigravity = HandoffRefusal(terminal: TerminalID(), from: [.claudeCode], to: .antigravity, reason: .unreadable)
        scene.controller.connection.onHandoffRefused?(toAntigravity)
        #expect(note(.antigravity)?.hasSuffix(", nada foi enviado: não deu para ler a conversa.") == true)
    }

    @Test func `panel keyboard Tab navigation cycles through actions and close button, and dark theme updates model`() async throws {
        let scene = Scene()
        let paths = samplePaths()
        let entries: [AgentEntryState] = [
            AgentEntryState(agent: .claudeCode, executablePath: "/fake/claude", status: .ready(justInstalled: false)),
            AgentEntryState(
                agent: .antigravity,
                executablePath: "/fake/agy",
                status: .antigravityPartialInstall(folderPath: "/tmp/sample-user/.gemini/config/plugins/nexo", detail: "denied")
            ),
        ]
        var triggered: [(AgentRowAction, AgentCLIKind)] = []
        var closed = false
        let model = AgentConnectionPanelModel(
            theme: .light,
            paths: paths,
            entries: entries,
            onAction: { triggered.append(($0, $1)) },
            onClose: { closed = true }
        )
        let host = AgentConnectionPanelHostView(model: model)
        scene.canvas.show(agentConnectionPanel: host)
        scene.window.layoutIfNeeded()

        #expect(model.focusOrder == [.action(.claudeCode), .action(.antigravity), .secondary(.antigravity), .close])

        // Tab -> Claude Remover…, Tab -> Antigravity Tentar de novo, Tab -> Mostrar no Finder, Space activates it.
        scene.key("\t")
        #expect(model.showsFocusRing && model.focus == .action(.claudeCode))
        scene.key("\t")
        #expect(model.focus == .action(.antigravity))
        scene.key("\t")
        #expect(model.focus == .secondary(.antigravity))
        scene.key(" ")
        #expect(triggered.last?.0 == .revealInFinder("/tmp/sample-user/.gemini/config/plugins/nexo"))
        #expect(triggered.last?.1 == .antigravity)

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
}
