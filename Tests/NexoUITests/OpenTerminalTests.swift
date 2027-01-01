import AppKit
import NexoCanvas
@testable import NexoProtocol
import NexoTestSupport
import Testing
@testable import NexoUI

@MainActor
private func start(base: URL? = nil, window: CGSize? = nil) async -> Scene {
    // What the canvas says stays there until the test has seen it. Keep the home folder and the project folder as siblings.
    let home = TestFolder.new("home"), project = TestFolder.new("project")
    try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    let scene = Scene(
        base: base, home: home.path, noticeDuration: .seconds(60),
        projects: [Workspace(id: UUID(), folder: project.path)], asksWhatToOpen: true
    )
    await scene.controller.start()
    if let window { scene.window.setContentSize(window) }
    return scene
}

@MainActor
private extension Scene {
    static let area = CGRect(x: 290, y: 283, width: 540, height: 342)
    var question: OpenTerminalDialog? { canvas.modal as? OpenTerminalDialog }
    var opener: OpenTerminalFlow { controller.opener }

    /// Draws one, and has the card that asks about it.
    func ask(_ area: CGRect = Scene.area, _ modifiers: NSEvent.ModifierFlags = []) async throws -> OpenTerminalDialog {
        draw(area, modifiers)
        try #require(await waitUntil { self.question != nil })
        window.layoutIfNeeded()
        return try #require(question)
    }

    /// The modifiers are the ones of the release.
    func draw(_ area: CGRect = Scene.area, _ modifiers: NSEvent.ModifierFlags = []) {
        pickTool()
        mouse(.leftMouseDown, area.minX, area.minY)
        mouse(.leftMouseDragged, area.maxX, area.maxY)
        mouse(.leftMouseUp, area.maxX, area.maxY, modifiers)
    }

    func write(_ text: String, in field: FormField) throws {
        if window.firstResponder !== field.field.currentEditor() { window.makeFirstResponder(field.field) }
        let editor = try #require(field.field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    func pick(_ preset: TerminalPreset, in dialog: OpenTerminalDialog) throws {
        click(dialog.presets.options[try #require(TerminalPreset.allCases.firstIndex(of: preset))])
    }

    func pick(_ background: TerminalBackgroundChoice, in dialog: OpenTerminalDialog) throws {
        let swatches = dialog.backgrounds.options.compactMap { $0 as? SwatchOption }
        click(try #require(swatches.first { $0.background == background }))
    }

    func pick(_ size: Double, in dialog: OpenTerminalDialog) throws {
        click(dialog.sizes.options[try #require(TerminalAppearance.fontSizes.firstIndex(of: size))])
    }

    /// In place of the menu, which would hold the test.
    func pick(_ font: TerminalFontChoice, in dialog: OpenTerminalDialog) {
        dialog.openMenu = { menu, _ in
            guard let index = TerminalFontChoice.allCases.firstIndex(of: font) else { return }
            menu.performActionForItem(at: index)
        }
        click(dialog.font)
    }

    func look(in dialog: OpenTerminalDialog) {
        click(dialog.tabs.options[OpenTerminalDialog.Side.look.rawValue])
        window.layoutIfNeeded()
    }

    /// The only terminal there is, or the last one of so many.
    func opened(_ count: Int = 1) async throws -> TerminalFrameView {
        try #require(await waitUntil { self.canvas.frameViews.count == count })
        return try #require(canvas.frameViews.last)
    }

    /// "Perguntar o que abrir" in the menu bar, as macOS shows it.
    func askItem() throws -> (item: NSMenuItem, isEnabled: Bool) {
        let menu = try #require(NexoApp.menu().item(withTitle: "Terminal")?.submenu)
        let item = try #require(menu.item(withTitle: "Perguntar o que abrir"))
        return (item, window.validateMenuItem(item))
    }

    func chooseAskItem() throws {
        let (item, isEnabled) = try askItem()
        try #require(isEnabled)
        _ = window.tryToPerform(try #require(item.action), with: item)
    }

    /// What the disk does not let the app do meanwhile.
    func withoutWriting(_ work: () -> Void) {
        chmod(base.path, 0o500)
        work()
        chmod(base.path, 0o700)
    }

    /// Everything the window asked of the service so far was answered.
    func settle() async throws { _ = try await controller.connection.client?.request(.clock, as: Int.self) }
    var savedNodes: [CanvasNode] {
        guard case .current(let document) = LayoutFile(base: base, id: controller.document.id).read() else { return [] }
        return document.nodes
    }
    var activeJSON: URL { folder.appending(path: "\(controller.document.id.uuidString.lowercased()).json") }
}

private extension FakeProcess {
    /// The shell is ready for a line.
    func showPrompt() { emit("% ") }
}

// MARK: The question

@MainActor @Suite struct OpenTerminalTests {
    @Test(arguments: [0.42, 1, 1.56] as [CGFloat])
    func `the area stays while the person chooses, and the terminal takes exactly that place`(scale: CGFloat) async throws {
        let scene = await start()
        scene.pinch(to: scale, at: CGPoint(x: 600, y: 400))
        scene.pickTool()
        scene.mouse(.leftMouseDown, 300, 250)
        scene.mouse(.leftMouseDragged, 620, 480)
        let drawn = try #require(scene.canvas.preview).frame
        scene.mouse(.leftMouseUp, 620, 480)
        try #require(await waitUntil { scene.question != nil })
        let dialog = try #require(scene.question)
        #expect(dialog.title.text == "O que abrir aqui?" && dialog.side == .details)
        #expect(scene.canvas.preview?.frame == drawn && scene.canvas.preview?.window != nil && !scene.canvas.isToolActive)
        try await scene.settle()
        #expect(scene.canvas.frameViews.isEmpty && scene.service.shells.isEmpty)
        scene.click(dialog.confirmButton)
        #expect(scene.canvas.modal == nil && scene.canvas.preview == nil)
        let frameView = try await scene.opened()
        #expect(frameView.frame == drawn && frameView.state.grid == TerminalFrameView.grid(for: drawn.size))
        #expect(await waitUntil { frameView.isFocused })
    }

    @Test func `the smallest stroke makes the smallest terminal`() async throws {
        let scene = await start()
        _ = try await scene.ask(CGRect(x: 500, y: 400, width: 20, height: 20))
        #expect(scene.canvas.preview?.frame.size == CanvasElement.terminal.minimumSize)
        scene.key("\r", code: 36)
        #expect(try await scene.opened().frame.size == CanvasElement.terminal.minimumSize)
    }

    enum Way: CaseIterable { case button, esc, returnOnButton }

    @Test(arguments: Way.allCases)
    func `giving up leaves nothing behind`(way: Way) async throws {
        let scene = await start(), before = scene.savedNodes
        let dialog = try await scene.ask()
        try scene.write("Servidor", in: dialog.name)
        switch way {
        case .button: scene.click(dialog.backButton)
        case .esc: scene.esc()
        case .returnOnButton:
            scene.window.makeFirstResponder(dialog.backButton)
            scene.key("\r", code: 36)
        }
        #expect(scene.canvas.modal == nil && scene.canvas.preview == nil && !scene.canvas.isToolActive)
        #expect(scene.window.firstResponder === scene.canvas)
        try await scene.settle()
        #expect(scene.canvas.frameViews.isEmpty && scene.service.shells.isEmpty && scene.savedNodes == before)
        #expect(!scene.controller.canvasOnScreen!.isOpeningTerminal && scene.canvas.notice == nil)
        // And the next one asks again, from the start.
        #expect(try await scene.ask().name.text == "Claude Code")
    }

    @Test func `giving up brings the keyboard back to the terminal that had it`() async throws {
        let scene = await start()
        _ = try await scene.ask(CGRect(x: 110, y: 160, width: 300, height: 200))
        scene.key("\r", code: 36)
        let first = try await scene.opened()
        try #require(await waitUntil { first.isFocused })
        _ = try await scene.ask(CGRect(x: 500, y: 300, width: 300, height: 200))
        #expect(!first.isFocused)
        scene.esc()
        #expect(first.isFocused && scene.canvas.frameViews == [first])
    }

    @Test func `another question in its place gives up the area too`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        scene.controller.questions.answer(nil)
        #expect(scene.canvas.preview == nil && scene.canvas.modal == nil)
        // What the one that left still says is of nobody.
        dialog.confirmButton.onClick?()
        try await scene.settle()
        #expect(scene.canvas.frameViews.isEmpty && scene.service.shells.isEmpty)
    }

    // MARK: What opens

    @Test(arguments: TerminalPreset.allCases)
    func `each choice goes into the shell as if typed, once`(preset: TerminalPreset) async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        try scene.pick(preset, in: dialog)
        #expect(dialog.preset == preset && dialog.command.text == preset.command)
        #expect(dialog.name.text == (preset == .shell ? "zsh" : preset.title))
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened(), shell = try #require(scene.service.shells.last)
        let expected = preset == .shell ? "" : preset.command + "\r"
        shell.showPrompt()
        #expect(await waitUntil { shell.typed == expected })
        try await scene.settle()
        #expect(shell.typed == expected)
        // The header goes on saying what is open.
        #expect(frameView.customTitle == nil && frameView.name.text == frameView.state.shell)
        #expect(scene.savedNodes.first?.customTitle == nil && scene.savedNodes.first?.terminalAppearance == nil)
    }

    @Test func `a command of the person runs only in the new terminal`() async throws {
        let scene = await start()
        let first = try await scene.ask(CGRect(x: 110, y: 160, width: 300, height: 200))
        try scene.pick(.shell, in: first)
        scene.click(first.confirmButton)
        _ = try await scene.opened()
        let second = try await scene.ask(CGRect(x: 500, y: 300, width: 300, height: 200))
        try scene.write("npm run dev -- --porta 3000", in: second.command)
        scene.click(second.confirmButton)
        _ = try await scene.opened(2)
        scene.service.shells.forEach { $0.showPrompt() }
        try #require(await waitUntil {
            scene.service.shells.count == 2 && scene.service.shells[1].typed == "npm run dev -- --porta 3000\r"
        })
        #expect(scene.service.shells[0].typed.isEmpty)
        // It is in no file.
        #expect(try !String(decoding: Data(contentsOf: scene.activeJSON), as: UTF8.self).contains("npm"))
        #expect(!FileManager.default.fileExists(atPath: scene.base.appendingPathComponent(TerminalPresetFile.name).path))
    }

    // MARK: When it goes in

    /// What was drawn, with a shell that has written nothing.
    private func quiet(_ clock: ManualClock) async throws -> (Scene, TerminalFrameView, FakeProcess) {
        let scene = await start()
        scene.controller.environment.shellClock = clock
        scene.click(try await scene.ask().confirmButton)
        let frameView = try await scene.opened(), shell = try #require(scene.service.shells.last)
        try await scene.settle()
        try #require(await waitUntil { clock.waits == [.seconds(1)] })
        #expect(shell.typed.isEmpty)
        return (scene, frameView, shell)
    }

    @Test func `a shell that takes its time gets the line with its first output, and only once`() async throws {
        let clock = ManualClock(), (scene, _, shell) = try await quiet(clock)
        clock.advance(by: .milliseconds(900))
        try await scene.settle()
        #expect(shell.typed.isEmpty)
        shell.emit("Last login\r\n")
        try #require(await waitUntil { shell.typed == "claude\r" })
        #expect(await waitUntil { clock.waits.isEmpty })
        shell.showPrompt()
        clock.advance(by: .seconds(5))
        try await scene.settle()
        #expect(shell.typed == "claude\r")
    }

    @Test func `the prompt that came before the window was listening counts too`() async throws {
        let scene = await start()
        // The time never comes.
        scene.controller.environment.shellClock = ManualClock()
        scene.click(try await scene.ask().confirmButton)
        try #require(await waitUntil { scene.service.shells.count == 1 })
        scene.service.shells[0].showPrompt()
        #expect(await waitUntil { scene.service.shells[0].typed == "claude\r" })
    }

    @Test func `a shell that writes nothing gets the line a moment later`() async throws {
        let clock = ManualClock(), (scene, _, shell) = try await quiet(clock)
        clock.advance(by: .seconds(1))
        try #require(await waitUntil { shell.typed == "claude\r" })
        shell.showPrompt()
        try await scene.settle()
        #expect(shell.typed == "claude\r")
    }

    @Test func `a terminal that closes first gets nothing`() async throws {
        let clock = ManualClock(), (scene, _, shell) = try await quiet(clock)
        shell.exit()
        try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(await waitUntil { clock.waits.isEmpty })
        clock.advance(by: .seconds(5))
        try await scene.settle()
        #expect(shell.typed.isEmpty)
    }

    @Test func `a service that is gone takes the line along`() async throws {
        let clock = ManualClock(), (scene, _, shell) = try await quiet(clock)
        scene.service.crash()
        #expect(await waitUntil { clock.waits.isEmpty })
        try #require(await waitUntil { scene.controller.connection.client != nil })
        shell.showPrompt()
        try await scene.settle()
        #expect(shell.typed.isEmpty)
    }

    @Test(arguments: [true, false])
    func `what the person writes meanwhile waits too, and goes after it`(writes: Bool) async throws {
        let clock = ManualClock(), (scene, frameView, shell) = try await quiet(clock)
        for text in ["o", "i\r", "2"] { frameView.surface.onInput?(Data(text.utf8)) }
        clock.advance(by: .milliseconds(900))
        try await scene.settle()
        #expect(shell.typed.isEmpty)
        if writes { shell.showPrompt() } else { clock.advance(by: .milliseconds(100)) }
        try #require(await waitUntil { shell.typed == "claude\roi\r2" })
        // From here on it goes at once, and nothing goes twice.
        frameView.surface.onInput?(Data("!".utf8))
        #expect(await waitUntil { shell.typed == "claude\roi\r2!" })
        shell.showPrompt()
        clock.advance(by: .seconds(5))
        try await scene.settle()
        #expect(shell.typed == "claude\roi\r2!")
    }

    @Test func `what the person wrote to a terminal that closes first goes nowhere`() async throws {
        let clock = ManualClock(), (scene, frameView, shell) = try await quiet(clock)
        frameView.surface.onInput?(Data("oi".utf8))
        shell.exit()
        try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
        clock.advance(by: .seconds(5))
        try await scene.settle()
        #expect(shell.typed.isEmpty)
    }

    /// The last ones leave the cursor where it was before anything was written.
    @Test(arguments: ["% ", "\r\n", "% \u{1B}[H", "\r\nLast login\u{1B}[H", "% \r"])
    func `the first text of the terminal counts wherever its cursor is`(text: String) async throws {
        let (scene, frameView, shell) = try await quiet(ManualClock())
        try #require(await waitUntil { frameView.isAttached })
        let canvas = try #require(scene.controller.canvasOnScreen)
        frameView.surface.onInput?(Data("oi".utf8))
        // Of a shell that has written nothing yet, with only the state of its terminal.
        canvas.receive(.snapshot(frameView.id, Data("\u{1B}[0m\u{1B}[1;1H".utf8)))
        try await scene.settle()
        #expect(shell.typed.isEmpty)
        canvas.receive(.snapshot(frameView.id, Data(text.utf8)))
        #expect(await waitUntil { shell.typed == "claude\roi" })
    }

    @Test(arguments: ["ls\nrm x", "ls\u{0}", "ls\u{1B}", "ls\u{202E}", String(repeating: "a", count: 1001)])
    func `a line that is not one is refused, and says why`(line: String) async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        // As it would come from a paste: the field itself may take a line break.
        dialog.command.field.stringValue = line
        dialog.command.onChange?(line)
        #expect(!dialog.confirmButton.isEnabled && dialog.command.isWrong && !dialog.message.text.isEmpty)
        #expect(scene.announcements.last == dialog.message.text)
        scene.click(dialog.confirmButton)
        dialog.command.onConfirm?()
        try await scene.settle()
        #expect(scene.question === dialog && scene.service.shells.isEmpty)
        try scene.write("ls", in: dialog.command)
        #expect(dialog.confirmButton.isEnabled && !dialog.command.isWrong)
    }

    // MARK: The name

    @Test func `a name of the person stays in the header, with the icon of what is open`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        try scene.write("  API da loja ", in: dialog.name)
        // The name is of the person now, whatever they choose next.
        try scene.pick(.codex, in: dialog)
        #expect(dialog.name.text == "  API da loja ")
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened(), shell = try #require(scene.service.shells.last)
        #expect(frameView.name.text == "API da loja")
        shell.inForeground = .program(name: "codex", agent: .codex)
        shell.emit("x")
        try #require(await waitUntil { frameView.state.agent == .codex })
        #expect(frameView.name.text == "API da loja" && frameView.accessibilityLabel()?.contains("Codex") == true)
        let item = try #require(scene.controller.canvasOnScreen?.searchElementItems().first)
        #expect(item.title == "API da loja" && item.searchableContext?.contains("Codex") == true)

        let again = await scene.reopen()
        #expect(try await again.opened().name.text == "API da loja")
        #expect(again.savedNodes.first?.customTitle == "API da loja")
    }

    @Test func `the name that Nexo suggests follows what is open`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        #expect(dialog.name.text == "Claude Code")
        try scene.write("codex --full-auto", in: dialog.command)
        #expect(dialog.name.text == "Codex")
        try scene.write("npm test", in: dialog.command)
        #expect(dialog.name.text == "zsh")
        try scene.write("", in: dialog.name)
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened(), shell = try #require(scene.service.shells.last)
        shell.inForeground = .program(name: "claude", agent: .claudeCode)
        shell.emit("x")
        #expect(await waitUntil { frameView.name.text == "Claude Code" })
    }

    @Test func `a name that the person wrote is theirs, also when it is the one Nexo suggests`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        try scene.write("Claude Code", in: dialog.name)
        try scene.pick(.codex, in: dialog)
        #expect(dialog.name.text == "Claude Code")
        try scene.pick(.claudeCode, in: dialog)
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened(), shell = try #require(scene.service.shells.last)
        #expect(frameView.customTitle == "Claude Code" && scene.savedNodes.first?.customTitle == "Claude Code")
        shell.inForeground = .program(name: "codex", agent: .codex)
        shell.emit("x")
        try #require(await waitUntil { frameView.state.agent == .codex })
        #expect(frameView.name.text == "Claude Code")
    }

    @Test(arguments: ["", "   "])
    func `without a letter in the name, Nexo suggests again`(blank: String) async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        try scene.write("API", in: dialog.name)
        try scene.write(blank, in: dialog.name)
        try scene.pick(.codex, in: dialog)
        #expect(dialog.name.text == "Codex")
        try scene.write(blank, in: dialog.name)
        scene.click(dialog.confirmButton)
        #expect(try await scene.opened().customTitle == nil && scene.savedNodes.first?.customTitle == nil)
    }

    @Test(arguments: [nil, "Pavão"])
    func `OpenCode is known in the header, with its icon beside any name`(name: String?) async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        try scene.pick(.openCode, in: dialog)
        if let name { try scene.write(name, in: dialog.name) }
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened(), shell = try #require(scene.service.shells.last)
        shell.inForeground = .program(name: "OpenCode", agent: .openCode)
        shell.emit("x")
        try #require(await waitUntil { frameView.state.agent == .openCode })
        #expect(frameView.name.text == name ?? "OpenCode" && frameView.accessibilityLabel()?.contains("OpenCode") == true)
        let item = try #require(scene.controller.canvasOnScreen?.searchElementItems().first)
        #expect(item.icon == .agent(.openCode) && AgentArtwork.slug(for: .openCode) == TerminalPreset.openCode.artwork)
        // It is only known. Nothing goes from it to the others.
        #expect(frameView.state.wireRole == .noAgent && frameView.state.connectedAgent == nil)
    }

    // MARK: The look

    @Test func `a program that asks for the background hears the one of its terminal`() async throws {
        let scene = await start()
        scene.window.appearance = NSAppearance(named: .darkAqua)
        try #require(await waitUntil { scene.canvas.theme == .dark })
        for (index, choice) in [TerminalBackgroundChoice.snow, nil].enumerated() {
            let dialog = try await scene.ask(CGRect(x: 110 + index * 350, y: 160, width: 300, height: 200))
            try scene.pick(.shell, in: dialog)
            scene.look(in: dialog)
            if let choice { try scene.pick(choice, in: dialog) }
            scene.click(dialog.confirmButton)
            _ = try await scene.opened(index + 1)
        }
        func answer(_ color: ColorValue) -> String {
            let parts = [color.r, color.g, color.b].map { part in
                let digits = String(part, radix: 16), byte = digits.count < 2 ? "0" + digits : digits
                return byte + byte
            }
            return "\u{1B}]11;rgb:\(parts.joined(separator: "/"))\u{07}"
        }
        let own = answer(TerminalBackgroundChoice.snow.color)
        var typed = ["", ""]
        for (name, theme) in [(NSAppearance.Name.darkAqua, Theme.dark), (.aqua, .light)] {
            scene.window.appearance = NSAppearance(named: name)
            try #require(await waitUntil { scene.canvas.theme == theme })
            try await scene.settle()
            typed[0] += own
            typed[1] += answer(TerminalPalette.of(theme).background)
            scene.service.shells.forEach { $0.emit("\u{1B}]11;?\u{07}") }
            #expect(await waitUntil { scene.service.shells.map(\.typed) == typed })
        }
    }

    @Test(arguments: Theme.allCases)
    func `a terminal has the look chosen for it, with letters that can be read`(theme: Theme) async throws {
        let scene = await start()
        scene.window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        try #require(await waitUntil { scene.canvas.theme == theme })
        let choice = theme == .dark ? TerminalBackgroundChoice.snow : .navy
        let dialog = try await scene.ask()
        scene.look(in: dialog)
        #expect(dialog.side == .look && dialog.presets.isHidden && !dialog.sample.isHidden)
        try scene.pick(choice, in: dialog)
        scene.pick(.menlo, in: dialog)
        try scene.pick(16, in: dialog)
        let look = TerminalAppearance(background: choice, fontName: .menlo, fontSize: 16)
        #expect(dialog.sample.sample.style == look && dialog.font.text == "Menlo")
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened()
        scene.service.shells.last?.showPrompt()
        #expect(await waitUntil { scene.service.shells.last?.typed == "claude\r" })
        #expect(frameView.style == look && frameView.frame.size == Scene.area.size)
        #expect(frameView.surface.screen.layerBackground == choice.color)
        #expect(frameView.surface.screen.font.familyName == "Menlo" && frameView.surface.screen.font.pointSize == 16)
        // Fewer cells in the same place, and the program knows.
        let grid = TerminalFrameView.grid(for: Scene.area.size, look)
        #expect(frameView.state.grid == grid && frameView.columns == grid.columns && frameView.rows == grid.rows)
        #expect(grid.columns < Scene.grid.columns && grid.rows < Scene.grid.rows)

        let again = await scene.reopen()
        let back = try await again.opened()
        #expect(back.style == look && back.frame == frameView.frame && back.state.grid == grid)
        // It is another visit, and nothing runs again.
        try await again.settle()
        #expect(scene.service.shells.last?.typed == "claude\r")
    }

    @Test func `the sample gets its mark back after having no room for it`() {
        Fonts.register()
        let sample = TerminalSampleView(.init(name: "Claude Code", folder: "~/loja", command: "claude", style: nil), theme: .dark)
        for width in [0, 310] as [CGFloat] {
            sample.frame = CGRect(x: 0, y: 0, width: width, height: 240)
            sample.layout()
        }
        #expect(sample.sign.text == "✻" && sample.sign.frame.width > 0)
        #expect(sample.greeting.frame.minX > sample.sign.frame.maxX)
    }

    @Test func `a terminal with a color of its own keeps it when the theme changes`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        scene.look(in: dialog)
        try scene.pick(.forest, in: dialog)
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened()
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            scene.window.appearance = NSAppearance(named: name)
            try #require(await waitUntil { scene.canvas.theme == (name == .aqua ? .light : .dark) })
            #expect(frameView.surface.screen.layerBackground == TerminalBackgroundChoice.forest.color)
            #expect(frameView.name.color == Tokens.of(.dark).frameTitle.ns)
        }
    }

    @Test func `the size the terminal has goes on filling it after a resize`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        scene.look(in: dialog)
        try scene.pick(12, in: dialog)
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened(), look = try #require(frameView.style)
        #expect(frameView.state.grid == TerminalFrameView.grid(for: frameView.frame.size, look))
        scene.click(frameView.enlargeButton)
        try #require(await waitUntil { frameView.isEnlarged && frameView.state.grid.columns > Scene.grid.columns * 3 / 2 })
        scene.click(frameView.enlargeButton)
        #expect(await waitUntil { frameView.state.grid == TerminalFrameView.grid(for: Scene.area.size, look) })
    }

    // MARK: Always

    @Test func `from the second one on it opens at once, until they take it back`() async throws {
        let scene = await start(), file = TerminalPresetFile(base: scene.base)
        let dialog = try await scene.ask()
        #expect(!dialog.always.isOn && dialog.always.isEnabled)
        try scene.pick(.codex, in: dialog)
        scene.click(dialog.always)
        #expect(dialog.always.isOn && file.read() == nil)
        scene.click(dialog.confirmButton)
        _ = try await scene.opened()
        #expect(file.read() == .codex && scene.canvas.notice?.notice == .opensAlways(.codex))

        scene.draw(CGRect(x: 850, y: 160, width: 200, height: 200))
        try #require(await waitUntil { scene.canvas.preview == nil })
        #expect(scene.question == nil)
        let second = try await scene.opened(2)
        #expect(second.customTitle == nil && second.style == nil)
        scene.service.shells.last?.showPrompt()
        #expect(await waitUntil { scene.service.shells.last?.typed == "codex\r" })
        #expect(scene.canvas.notice?.notice == .opensAlways(.codex))

        let undo = try #require(scene.canvas.notice?.button)
        #expect(undo.label.text == "Desfazer")
        scene.click(undo)
        #expect(file.read() == nil && scene.opener.preset == nil)
        #expect(scene.canvas.notice?.notice == .asksWhatToOpen)
        // The terminal that opened stays.
        #expect(scene.canvas.frameViews.count == 2)
        #expect(try await !scene.ask(CGRect(x: 110, y: 160, width: 160, height: 300)).always.isOn)
    }

    @Test func `when the disk keeps the choice, taking it back says so and changes nothing`() async throws {
        let scene = await start(), file = TerminalPresetFile(base: scene.base)
        let dialog = try await scene.ask()
        try scene.pick(.codex, in: dialog)
        scene.click(dialog.always)
        scene.click(dialog.confirmButton)
        _ = try await scene.opened()
        let undo = try #require(scene.canvas.notice?.button)
        scene.withoutWriting { scene.click(undo) }
        #expect(scene.canvas.notice?.notice == .stillOpens(.codex) && scene.canvas.notice?.notice.tone == .error)
        #expect(file.read() == .codex && scene.opener.preset == .codex)
        #expect(try scene.askItem().item.state == .off)
        // The next one still opens without a question.
        scene.draw(CGRect(x: 850, y: 160, width: 200, height: 200))
        try #require(await waitUntil { scene.canvas.preview == nil })
        #expect(scene.question == nil)
        _ = try await scene.opened(2)

        // The same when they turn it off in the question.
        let other = try await scene.ask(CGRect(x: 110, y: 160, width: 160, height: 300), .option)
        scene.click(other.always)
        scene.withoutWriting { scene.click(other.confirmButton) }
        #expect(scene.canvas.notice?.notice == .stillOpens(.codex) && scene.opener.preset == .codex)
        _ = try await scene.opened(3)
        let again = try #require(scene.canvas.notice?.button)
        #expect(again.label.text == "Tentar de novo")
        scene.click(again)
        #expect(file.read() == nil && scene.opener.preset == nil && scene.canvas.notice?.notice == .asksWhatToOpen)
    }

    @Test func `the menu says whether it asks, and turns the question on again`() async throws {
        let base = TestFolder.new(), file = TerminalPresetFile(base: base)
        let scene = await start(base: base)
        #expect(file.write(.openCode))
        #expect(try scene.askItem().item.state == .off)
        try scene.chooseAskItem()
        #expect(file.read() == nil && scene.opener.preset == nil && scene.canvas.notice?.notice == .asksWhatToOpen)
        // There is nothing to take back, and what opens without a question is chosen in the question.
        var (item, isEnabled) = try scene.askItem()
        #expect(item.state == .on && !isEnabled)
        let dialog = try await scene.ask()
        scene.click(dialog.always)
        #expect(try scene.askItem().item.state == .on)
        scene.click(dialog.confirmButton)
        (item, isEnabled) = try scene.askItem()
        #expect(item.state == .off && isEnabled)
        _ = try await scene.opened()
        // Hours later, without the notice, and in another visit.
        let again = await scene.reopen()
        _ = try await again.opened()
        #expect(try again.askItem().item.state == .off)
        try again.chooseAskItem()
        #expect(try file.read() == nil && again.askItem().item.state == .on)
        #expect(try await !again.ask(CGRect(x: 850, y: 160, width: 200, height: 200)).always.isOn)
    }

    @Test func `the menu does not change what opens over a question`() async throws {
        let base = TestFolder.new(), file = TerminalPresetFile(base: base)
        let scene = await start(base: base)
        #expect(file.write(.codex))
        _ = try await scene.ask(Scene.area, .option)
        let (item, isEnabled) = try scene.askItem()
        #expect(item.state == .off && !isEnabled && file.read() == .codex)
    }

    @Test func `Option asks even then, and giving up changes nothing`() async throws {
        let base = TestFolder.new()
        let scene = await start(base: base), file = TerminalPresetFile(base: base)
        #expect(file.write(.antigravity))
        let dialog = try await scene.ask(Scene.area, .option)
        #expect(dialog.preset == .antigravity && dialog.always.isOn)
        scene.esc()
        #expect(file.read() == .antigravity && scene.opener.preset == .antigravity)
        // Only this once.
        let other = try await scene.ask(Scene.area, .option)
        scene.click(other.always)
        scene.click(other.confirmButton)
        _ = try await scene.opened()
        #expect(file.read() == nil && scene.opener.preset == nil)
    }

    @Test func `it is never about a command of the person`() async throws {
        let scene = await start(), file = TerminalPresetFile(base: scene.base)
        let dialog = try await scene.ask()
        scene.click(dialog.always)
        try scene.write("claude --resume", in: dialog.command)
        #expect(!dialog.always.isOn && !dialog.always.isEnabled && !dialog.message.text.isEmpty)
        scene.click(dialog.always)
        #expect(!dialog.always.isOn)
        // With the one of the choice again, what they wanted comes back.
        try scene.write("claude", in: dialog.command)
        #expect(dialog.always.isOn && dialog.always.isEnabled && dialog.message.text.isEmpty)
        try scene.write("claude --resume", in: dialog.command)
        scene.click(dialog.confirmButton)
        _ = try await scene.opened()
        #expect(file.read() == nil && scene.opener.preset == nil && scene.canvas.notice == nil)
    }

    @Test(arguments: [
        #"{"version":1,"preset":"rm -rf ~"}"#, #"{"version":1,"preset":"shell; rm -rf ~"}"#, #"{"version":1,"command":"rm -rf ~"}"#, "{",
        #"{"version":1,"preset":"codex","command":"rm -rf ~"}"#,
    ])
    func `a file that somebody changed runs nothing`(text: String) async throws {
        let base = TestFolder.new()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let url = base.appendingPathComponent(TerminalPresetFile.name)
        try Data(text.utf8).write(to: url)
        chmod(url.path, 0o600)
        let home = TestFolder.new("home"), project = TestFolder.new("project")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let scene = Scene(base: base, home: home.path, asksWhatToOpen: true)
        try scene.listFile.write(WorkspaceList([Workspace(id: UUID(), folder: project.path)]))
        await scene.controller.start()
        #expect(try await !scene.ask().always.isOn)
        try await scene.settle()
        #expect(scene.service.shells.isEmpty)
    }

    // MARK: The card

    @Test func `it has the sizes of the design`() async throws {
        for (window, details, look) in [
            (CGSize(width: 1280, height: 800), CGSize(width: 700, height: 470), CGSize(width: 700, height: 520)),
            (CGSize(width: 640, height: 480), CGSize(width: 580, height: 312), CGSize(width: 580, height: 364)),
        ] {
            let scene = await start(window: window)
            let dialog = try await scene.ask(CGRect(x: 200, y: 200, width: 200, height: 150))
            for (side, size) in [(OpenTerminalDialog.Side.details, details), (.look, look)] {
                scene.click(dialog.tabs.options[side.rawValue])
                scene.window.layoutIfNeeded()
                #expect(dialog.side == side && dialog.card.frame.size == size)
                #expect(dialog.bounds.contains(dialog.card.frame))
                if window.width == 640 { #expect(dialog.card.frame.minY >= 48 && dialog.card.frame.height <= 420) }
                // Nothing is cut, and nothing covers something else.
                let shown = dialog.card.subviews.filter {
                    !$0.isHidden && ($0 is OptionsView || $0 is FormField || $0 is Clickable || $0 is TerminalSampleView)
                }
                for (i, view) in shown.enumerated() {
                    #expect(dialog.card.bounds.contains(view.frame), "\(type(of: view))")
                    for other in shown[(i + 1)...] {
                        #expect(!view.frame.intersects(other.frame), "\(type(of: view)) \(type(of: other))")
                    }
                }
            }
        }
    }

    @Test func `Tab goes around the card, and the arrows choose`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        #expect(scene.window.firstResponder === dialog.name.field.currentEditor())
        for stop in [dialog.command.field, dialog.always, dialog.backButton, dialog.confirmButton, dialog.tabs, dialog.presets] as [NSView] {
            scene.key("\t", code: 48)
            let responder = scene.window.firstResponder
            #expect(responder === stop || responder === (stop as? NSTextField)?.currentEditor(), "\(type(of: stop))")
        }
        let right = String(UnicodeScalar(NSRightArrowFunctionKey)!), left = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        scene.key(right, [.function, .numericPad], code: 124)
        #expect(dialog.preset == .codex && dialog.command.text == "codex")
        for _ in 0..<3 { scene.key(left, [.function, .numericPad], code: 123) }
        #expect(dialog.preset == .claudeCode)
        scene.window.makeFirstResponder(dialog.always)
        scene.key(" ", code: 49)
        #expect(dialog.always.isOn)
        scene.window.makeFirstResponder(dialog.tabs)
        scene.key(right, [.function, .numericPad], code: 124)
        #expect(dialog.side == .look && scene.window.firstResponder === dialog.tabs)
        // Return opens from anywhere.
        scene.key("\r", code: 36)
        #expect(scene.canvas.modal == nil)
        _ = try await scene.opened()
    }

    @Test func `VoiceOver hears one choice among others`() async throws {
        let scene = await start()
        let dialog = try await scene.ask()
        #expect(dialog.presets.accessibilityRole() == .radioGroup && dialog.presets.accessibilityLabel() == "O que abrir")
        #expect(dialog.presets.options.map { $0.accessibilityLabel() } == TerminalPreset.allCases.map(\.title))
        #expect(dialog.presets.options.map { $0.accessibilityValue() as? Bool } == [true, false, false, false, false])
        #expect(dialog.backgrounds.options.allSatisfy { $0.accessibilityLabel()?.isEmpty == false })
        #expect(dialog.always.accessibilitySubrole() == .switch && dialog.always.accessibilityLabel() == "Abrir sempre assim")
    }
}

// MARK: Colors and letters

@MainActor @Suite struct TerminalLookStyleTests {
    @Test(arguments: TerminalBackgroundChoice.allCases, Theme.allCases)
    func `everything on a color of the person can be read`(choice: TerminalBackgroundChoice, theme: Theme) {
        let style: TerminalAppearance? = TerminalAppearance(background: choice), palette = TerminalPalette.of(theme, style)
        #expect(palette.isValid && palette.background == choice.color)
        #expect(Contrast.ratio(palette.text, palette.background) >= 4.5 && Contrast.ratio(palette.cursor, palette.background) >= 4.5)
        // The black of a dark terminal is as dark as it, as in the one of the theme.
        for (index, color) in palette.ansi.enumerated() where !(choice.theme == .dark && index == 0) {
            #expect(Contrast.ratio(color, palette.background) >= 4.5, "ANSI \(index)")
        }
        let tokens = Tokens.of(style.theme(over: theme))
        #expect(Contrast.ratio(palette.text, tokens.terminalSelection) >= 4.5)
    }

    @Test func `without a choice nothing changes`() {
        for theme in Theme.allCases {
            #expect(TerminalPalette.of(theme, nil).background == TerminalPalette.of(theme).background)
        }
        #expect(TerminalLetters(nil) == .standard && Fonts.terminal(for: .standard) == Fonts.terminal)
        // 13 stands for the size of Nexo.
        #expect(TerminalLetters(TerminalAppearance(fontSize: 13)) == .standard)
        #expect(TerminalFrameView.grid(for: Scene.area.size, nil) == Scene.grid)
    }

    @Test(arguments: TerminalFontChoice.allCases, TerminalAppearance.fontSizes)
    func `the letters are of one width, and the lines have room`(font: TerminalFontChoice, size: Double) {
        let letters = TerminalLetters(TerminalAppearance(fontName: font, fontSize: size)), found = Fonts.terminal(for: letters)
        let widths = ["i", "W", "0"].map { ($0 as NSString).size(withAttributes: [.font: found]).width }
        #expect(Set(widths.map { ($0 * 100).rounded() }).count == 1)
        let cell = TerminalScreenView.cell(of: letters)
        #expect(cell.height == letters.lineHeight && cell.height > found.pointSize && cell.width > 0)
    }

    @Test(arguments: Theme.allCases)
    func `the color of the theme shows the light and the dark one`(theme: Theme) throws {
        let scene = Scene(), option = SwatchOption(nil, theme: theme)
        option.frame = CGRect(x: 150, y: 200, width: 40, height: 40)
        scene.canvas.addSubview(option)
        defer { option.removeFromSuperview() }
        scene.window.layoutIfNeeded()
        let image = try scene.screenshot()
        // Above and to the left of the diagonal, and then below and to the right.
        #expect(image.color(162, 212) == TerminalPalette.of(.light).background)
        #expect(image.color(178, 228) == TerminalPalette.of(.dark).background)
    }

    @Test func `each choice has a drawing of its own in both themes`() throws {
        for theme in Theme.allCases {
            var seen: Set<Data> = []
            for slug in TerminalPreset.allCases.compactMap(\.artwork) + [AgentArtwork.unknownSlug] {
                let image = try #require(AgentArtwork.cgImage(forSlug: slug, theme: theme, pixelSize: 68), "\(slug) \(theme)")
                #expect(seen.insert(try #require(image.dataProvider?.data as Data?)).inserted, "\(slug) \(theme)")
            }
            #expect(seen.count == 5)
        }
    }
}
