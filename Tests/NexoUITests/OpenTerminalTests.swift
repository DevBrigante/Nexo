import AppKit
import NexoCanvas
@testable import NexoProtocol
import NexoTestSupport
import Testing
@testable import NexoUI

@MainActor
private func start(base: URL? = nil, window: CGSize? = nil) async -> Scene {
    // What the canvas says stays there until the test has seen it.
    let scene = Scene(base: base, noticeDuration: .seconds(60), asksWhatToOpen: true)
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
    func ask(_ area: CGRect = Scene.area, _ modifiers: NSEvent.ModifierFlags = []) throws -> OpenTerminalDialog {
        draw(area, modifiers)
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

    /// Everything the window asked of the service so far was answered.
    func settle() async throws { _ = try await controller.connection.client?.request(.clock, as: Int.self) }
    var savedNodes: [CanvasNode] {
        guard case .current(let document) = layoutFile.read() else { return [] }
        return document.nodes
    }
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
        _ = try scene.ask(CGRect(x: 500, y: 400, width: 20, height: 20))
        #expect(scene.canvas.preview?.frame.size == CanvasElement.terminal.minimumSize)
        scene.key("\r", code: 36)
        #expect(try await scene.opened().frame.size == CanvasElement.terminal.minimumSize)
    }

    enum Way: CaseIterable { case button, esc, returnOnButton }

    @Test(arguments: Way.allCases)
    func `giving up leaves nothing behind`(way: Way) async throws {
        let scene = await start(), before = scene.savedNodes
        let dialog = try scene.ask()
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
        #expect(try scene.ask().name.text == "Claude Code")
    }

    @Test func `giving up brings the keyboard back to the terminal that had it`() async throws {
        let scene = await start()
        _ = try scene.ask(CGRect(x: 110, y: 160, width: 300, height: 200))
        scene.key("\r", code: 36)
        let first = try await scene.opened()
        try #require(await waitUntil { first.isFocused })
        _ = try scene.ask(CGRect(x: 500, y: 300, width: 300, height: 200))
        #expect(!first.isFocused)
        scene.esc()
        #expect(first.isFocused && scene.canvas.frameViews == [first])
    }

    @Test func `another question in its place gives up the area too`() async throws {
        let scene = await start()
        let dialog = try scene.ask()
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
        let dialog = try scene.ask()
        try scene.pick(preset, in: dialog)
        #expect(dialog.preset == preset && dialog.command.text == preset.command)
        #expect(dialog.name.text == (preset == .shell ? "zsh" : preset.title))
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened(), shell = try #require(scene.service.shells.last)
        let expected = preset == .shell ? "" : preset.command + "\n"
        #expect(await waitUntil { shell.typed == expected })
        try await scene.settle()
        #expect(shell.typed == expected)
        // The header goes on saying what is open.
        #expect(frameView.customTitle == nil && frameView.name.text == frameView.state.shell)
        #expect(scene.savedNodes.first?.customTitle == nil && scene.savedNodes.first?.terminalAppearance == nil)
    }

    @Test func `a command of the person runs only in the new terminal`() async throws {
        let scene = await start()
        let first = try scene.ask(CGRect(x: 110, y: 160, width: 300, height: 200))
        try scene.pick(.shell, in: first)
        scene.click(first.confirmButton)
        _ = try await scene.opened()
        let second = try scene.ask(CGRect(x: 500, y: 300, width: 300, height: 200))
        try scene.write("npm run dev -- --porta 3000", in: second.command)
        scene.click(second.confirmButton)
        _ = try await scene.opened(2)
        try #require(await waitUntil {
            scene.service.shells.count == 2 && scene.service.shells[1].typed == "npm run dev -- --porta 3000\n"
        })
        #expect(scene.service.shells[0].typed.isEmpty)
        // It is in no file.
        #expect(try !String(decoding: Data(contentsOf: scene.json), as: UTF8.self).contains("npm"))
        #expect(!FileManager.default.fileExists(atPath: scene.base.appendingPathComponent(TerminalPresetFile.name).path))
    }

    @Test(arguments: ["ls\nrm x", "ls\u{0}", "ls\u{1B}", "ls\u{202E}", String(repeating: "a", count: 1001)])
    func `a line that is not one is refused, and says why`(line: String) async throws {
        let scene = await start()
        let dialog = try scene.ask()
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
        let dialog = try scene.ask()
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
        let dialog = try scene.ask()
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

    // MARK: The look

    @Test(arguments: Theme.allCases)
    func `a terminal has the look chosen for it, with letters that can be read`(theme: Theme) async throws {
        let scene = await start()
        scene.window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        try #require(await waitUntil { scene.canvas.theme == theme })
        let choice = theme == .dark ? TerminalBackgroundChoice.snow : .navy
        let dialog = try scene.ask()
        scene.look(in: dialog)
        #expect(dialog.side == .look && dialog.presets.isHidden && !dialog.sample.isHidden)
        try scene.pick(choice, in: dialog)
        scene.pick(.menlo, in: dialog)
        try scene.pick(16, in: dialog)
        let look = TerminalAppearance(background: choice, fontName: .menlo, fontSize: 16)
        #expect(dialog.sample.sample.style == look && dialog.font.text == "Menlo")
        scene.click(dialog.confirmButton)
        let frameView = try await scene.opened()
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
        #expect(scene.service.shells.last?.typed == "claude\n")
    }

    @Test func `a terminal with a color of its own keeps it when the theme changes`() async throws {
        let scene = await start()
        let dialog = try scene.ask()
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
        let dialog = try scene.ask()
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
        let dialog = try scene.ask()
        #expect(!dialog.always.isOn && dialog.always.isEnabled)
        try scene.pick(.codex, in: dialog)
        scene.click(dialog.always)
        #expect(dialog.always.isOn && file.read() == nil)
        scene.click(dialog.confirmButton)
        _ = try await scene.opened()
        #expect(file.read() == .codex && scene.canvas.notice?.notice == .opensAlways(.codex))

        scene.draw(CGRect(x: 850, y: 160, width: 200, height: 200))
        #expect(scene.question == nil && scene.canvas.preview == nil)
        let second = try await scene.opened(2)
        #expect(second.customTitle == nil && second.style == nil)
        #expect(await waitUntil { scene.service.shells.last?.typed == "codex\n" })
        #expect(scene.canvas.notice?.notice == .opensAlways(.codex))

        let undo = try #require(scene.canvas.notice?.button)
        #expect(undo.label.text == "Desfazer")
        scene.click(undo)
        #expect(file.read() == nil && scene.opener.preset == nil)
        #expect(scene.canvas.notice?.notice == .asksWhatToOpen)
        // The terminal that opened stays.
        #expect(scene.canvas.frameViews.count == 2)
        #expect(try !scene.ask(CGRect(x: 110, y: 160, width: 160, height: 300)).always.isOn)
    }

    @Test func `Option asks even then, and giving up changes nothing`() async throws {
        let base = TestFolder.new()
        let scene = await start(base: base), file = TerminalPresetFile(base: base)
        #expect(file.write(.antigravity))
        let dialog = try scene.ask(Scene.area, .option)
        #expect(dialog.preset == .antigravity && dialog.always.isOn)
        scene.esc()
        #expect(file.read() == .antigravity && scene.opener.preset == .antigravity)
        // Only this once.
        let other = try scene.ask(Scene.area, .option)
        scene.click(other.always)
        scene.click(other.confirmButton)
        _ = try await scene.opened()
        #expect(file.read() == nil && scene.opener.preset == nil)
    }

    @Test func `it is never about a command of the person`() async throws {
        let scene = await start(), file = TerminalPresetFile(base: scene.base)
        let dialog = try scene.ask()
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
    ])
    func `a file that somebody changed runs nothing`(text: String) async throws {
        let base = TestFolder.new()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: base.appendingPathComponent(TerminalPresetFile.name))
        let scene = Scene(base: base, asksWhatToOpen: true)
        try scene.listFile.write(WorkspaceList([Workspace(id: Scene.project, folder: Scene.home)]))
        await scene.controller.start()
        #expect(try !scene.ask().always.isOn)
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
            let dialog = try scene.ask(CGRect(x: 200, y: 200, width: 200, height: 150))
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
        let dialog = try scene.ask()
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
        let dialog = try scene.ask()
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
