import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

/// Holds snapshots one by one so tests can watch each real step of the loading screen.
private actor SnapshotGate {
    private var queued: [(Frame, Channel)] = []
    private var totalHeld = 0
    private var passThrough = false
    private var dropAfter: Int?

    func releaseNext() {
        guard !queued.isEmpty else { return }
        let (frame, channel) = queued.removeFirst()
        channel.send(frame)
    }

    func releaseAll() {
        passThrough = true
        while !queued.isEmpty { releaseNext() }
    }

    func holdForever(after count: Int) { dropAfter = count }
    func held() -> Int { totalHeld }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() { far.send(frame) }
            far.close()
        }
        Task {
            while let frame = try? await far.next() {
                if frame.kind == .snapshot {
                    handle(frame, to: near)
                } else {
                    near.send(frame)
                }
            }
            near.close()
        }
        return windowSide
    }

    private func handle(_ frame: Frame, to channel: Channel) {
        totalHeld += 1
        if let limit = dropAfter, totalHeld > limit { return }
        if passThrough {
            channel.send(frame)
        } else {
            queued.append((frame, channel))
        }
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct LoadingTests {
    private func savedScene(count: Int) async throws -> Scene {
        let scene = Scene()
        await scene.controller.start()
        for index in 0..<count {
            let frameView = try await scene.open(at: 100 + CGFloat(index) * 300, 120)
            scene.service.shells[index].emit("terminal-\(index)")
            try #require(await waitUntil { frameView.text.contains("terminal-\(index)") })
        }
        return scene
    }

    @Test func `loading appears after 250 ms, advances by real steps and clears when snapshots arrive`() async throws {
        let first = try await savedScene(count: 2)
        first.controller.shutDown()

        let gate = SnapshotGate()
        // Only the snapshots end it here: the heavy tests can hold the main thread for longer than the limit of the app.
        let reopened = Scene(
            service: first.service, base: first.base, loadingDelay: .milliseconds(250), loadingLimit: .seconds(60)
        ) {
            try await gate.connect(to: first.service)
        }
        let started = ContinuousClock.now
        let start = Task { await reopened.controller.start() }
        // Before 250 ms the loading screen does not appear.
        #expect(reopened.canvas.loading == nil)
        try #require(await waitUntil { await gate.held() == 2 })
        if ContinuousClock.now - started < .milliseconds(200) {
            #expect(reopened.canvas.loading == nil)
        }

        // After 250 ms it covers the canvas with the expected texts.
        try #require(await waitUntil { reopened.canvas.loading != nil })
        let loading = try #require(reopened.canvas.loading)
        #expect(loading.title.text == "Reabrindo tmp")
        #expect(loading.subtitle.text == "Carregando posições…")
        #expect(!loading.subtitle.text.contains("notas"))
        let afterList = loading.progress
        #expect(afterList > 0 && afterList < 1)
        // Tool and terminal keyboard stay blocked while loading.
        #expect(reopened.canvas.frameViews.allSatisfy { !$0.isFocused })
        reopened.pickTool()
        #expect(!reopened.canvas.isToolActive)
        // The canvas behind does not move either.
        reopened.scroll(-40, 30)
        reopened.pinch(to: 2, at: CGPoint(x: 300, y: 300))
        reopened.window.zoomCanvasIn(nil)
        #expect(reopened.canvas.camera == Camera())

        // Releasing the first snapshot advances the progress bar.
        await gate.releaseNext()
        try #require(await waitUntil { loading.progress > afterList })
        #expect(loading.progress < 1)
        #expect(reopened.canvas.loading === loading)

        // Releasing the second snapshot finishes loading and restores focus.
        await gate.releaseNext()
        try #require(await waitUntil { reopened.canvas.loading == nil })
        await start.value
        #expect(reopened.canvas.frameViews.count == 2)
        #expect(reopened.canvas.frameViews.last?.isFocused == true)
    }

    @Test func `the loading screen names the project that is coming back`() async throws {
        let root = TestFolder.new("loading").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        // macOS allows a line break in the name of a folder, and the title has one line.
        let projects = try ["app-pedidos", "site\npessoal"].map { name in
            let folder = root.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return Workspace(id: UUID(), folder: folder.path)
        }
        var scene = Scene(projects: projects)
        await scene.controller.start()
        try await scene.open()
        await scene.controller.enter(projects[1].id)
        try await scene.open()

        // The last one used comes back, and then the other.
        for (project, title) in [(projects[1], "Reabrindo sitepessoal"), (projects[0], "Reabrindo app-pedidos")] {
            await scene.controller.enter(project.id)
            scene.controller.shutDown()
            let gate = SnapshotGate(), service = scene.service
            let reopened = Scene(
                service: service, base: scene.base, loadingDelay: .milliseconds(250), loadingLimit: .seconds(60)
            ) {
                try await gate.connect(to: service)
            }
            let start = Task { await reopened.controller.start() }
            try #require(await waitUntil { reopened.canvas.loading != nil })
            let loading = try #require(reopened.canvas.loading)
            #expect(loading.title.text == title)
            #expect(loading.progressBar.accessibilityLabel() == title)
            await gate.releaseAll()
            try #require(await waitUntil { reopened.canvas.loading == nil })
            await start.value
            scene = reopened
        }
        scene.controller.shutDown()
    }

    /// The keyboard was still on its way to the terminal in front when the question took it.
    @Test func `a question over the loading screen does not lose the keyboard, and the lasso before it ends`() async throws {
        let first = try await savedScene(count: 2)
        first.controller.shutDown()
        first.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        let gate = SnapshotGate()
        let reopened = Scene(
            service: first.service, base: first.base, loadingDelay: .milliseconds(250), loadingLimit: .seconds(60)
        ) {
            try await gate.connect(to: first.service)
        }
        reopened.mouse(.leftMouseDown, 110, 700)
        reopened.mouse(.leftMouseDragged, 300, 500)
        #expect(reopened.canvas.arrange.overlay.lasso != nil)
        let start = Task { await reopened.controller.start() }
        try #require(await waitUntil { reopened.canvas.loading != nil })
        #expect(reopened.canvas.arrange.overlay.lasso == nil)
        reopened.mouse(.leftMouseUp, 300, 500)

        let quitting = reopened.startQuitting()
        _ = try await reopened.dialog("Encerrar o Nexo?")
        await gate.releaseAll()
        try #require(await waitUntil { reopened.canvas.loading == nil })
        reopened.esc()
        #expect(await quitting.value == false)
        await start.value
        #expect(reopened.canvas.frameViews.last?.isFocused == true)
    }

    @Test func `loading releases the canvas 2 s after the list if a snapshot never arrives`() async throws {
        let first = try await savedScene(count: 2)
        first.controller.shutDown()

        let gate = SnapshotGate(), delayed = RestartingService()
        await gate.holdForever(after: 1)
        delayed.isDown = true
        let reopened = Scene(service: first.service, base: first.base, loadingDelay: .milliseconds(250)) {
            // The list comes only once the loading screen was seen.
            while delayed.isDown { try await Task.sleep(for: .milliseconds(10)) }
            return try await gate.connect(to: first.service)
        }
        let start = Task { await reopened.controller.start() }
        try #require(await waitUntil { reopened.canvas.loading != nil })
        let beforeList = ContinuousClock.now
        delayed.isDown = false
        await start.value
        // The limit of the app is already counting. The heavy tests can hold the main thread for seconds, and then both wake
        // up late, but still in order: this one 1 s after, when the canvas has to be free.
        let isReleasedInTime = Task {
            try? await Task.sleep(for: .seconds(3))
            return reopened.canvas.loading == nil
        }
        try #require(await waitUntil { await gate.held() == 2 })
        await gate.releaseNext()
        try #require(await waitUntil { reopened.canvas.loading == nil })
        #expect(ContinuousClock.now - beforeList >= .seconds(2))
        #expect(await isReleasedInTime.value)
        #expect(reopened.canvas.frameViews.count == 2)
        reopened.controller.shutDown()
    }

    @Test func `without saved terminals a slow service never shows the loading screen`() async throws {
        let service = RestartingService()
        service.isDown = true
        let scene = Scene(loadingDelay: .milliseconds(250), connect: service.connect)
        let start = Task { await scene.controller.start() }
        try await Task.sleep(for: .milliseconds(450))
        #expect(scene.canvas.loading == nil)
        #expect(scene.canvas.notice == nil)
        service.isDown = false
        await start.value
        #expect(scene.canvas.loading == nil)
        #expect(scene.canvas.notice == nil)
        #expect(scene.canvas.frameViews.isEmpty)
    }

    @Test func `progress advances from layout to list before snapshots arrive`() async throws {
        let first = try await savedScene(count: 2)
        first.controller.shutDown()

        let gate = SnapshotGate()
        let delayed = RestartingService()
        delayed.isDown = true
        let reopened = Scene(service: first.service, base: first.base, loadingDelay: .milliseconds(250)) {
            while delayed.isDown { try await Task.sleep(for: .milliseconds(10)) }
            return try await gate.connect(to: first.service)
        }
        let start = Task { await reopened.controller.start() }
        try #require(await waitUntil { reopened.canvas.loading != nil })
        let loading = try #require(reopened.canvas.loading)
        let duringConnect = loading.progress
        #expect(duringConnect > 0 && duringConnect < 1)

        delayed.isDown = false
        try #require(await waitUntil { loading.progress > duringConnect })
        await gate.releaseAll()
        try #require(await waitUntil { reopened.canvas.loading == nil })
        await start.value
    }

    @Test func `a failing service during loading clears it and shows the notice`() async throws {
        let first = try await savedScene(count: 1)
        first.controller.shutDown()

        let service = RestartingService()
        service.isDown = true
        let scene = Scene(base: first.base, loadingDelay: .milliseconds(250)) {
            while service.isDown { try await Task.sleep(for: .milliseconds(10)) }
            throw NexoError.serviceUnavailable
        }
        let start = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.loading != nil })
        // It fails only once the loading screen was seen.
        service.isDown = false
        await start.value
        #expect(scene.canvas.loading == nil)
        #expect(scene.canvas.notice?.text.text == "Não foi possível iniciar o serviço do Nexo.")
    }

    @Test(arguments: Theme.allCases)
    func `loading metrics, colors, VoiceOver and narrow window follow the design`(theme: Theme) throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let loading = LoadingView(project: "app-pedidos", progress: 0.72, theme: theme)
        scene.canvas.show(loading: loading)
        scene.window.layoutIfNeeded()

        // `TextPositionTests` checks the texts.
        #expect(loading.progressBar.frame == CGRect(x: 343, y: 342, width: 322, height: 8))
        #expect(scene.canvas.isTitleBar(CGPoint(x: 300, y: 20)))

        let tokens = Tokens.of(theme)
        let image = try scene.screenshot()
        #expect(Surface.of(.well, theme).paints(image.color(150, 420)))
        // It covers the desk up to its round corners, and nothing around it.
        #expect(loading.frame == scene.canvas.desk)
        #expect(Surface.of(.window, theme).paints(image.color(98, 74)))
        // The part that is done has a gradient of its own.
        let done = CGRect(x: 0, y: 0, width: 232, height: 8)
        for x in [20, 200] {
            #expect(image.color(439 + x, 418).isClose(Surface.progressFill.color(at: CGPoint(x: CGFloat(x) + 0.5, y: 4), in: done).color))
        }
        #expect(image.color(750, 418).isClose(tokens.progressTrack))

        // VoiceOver sees only the loading view and its progress indicator, nothing behind it.
        #expect(scene.canvas.accessibilityChildren()?.count == 1)
        #expect(scene.canvas.accessibilityChildren()?.first as? LoadingView === loading)
        #expect(loading.progressBar.isAccessibilityElement())
        #expect(loading.progressBar.accessibilityRole() == .progressIndicator)
        #expect(loading.progressBar.accessibilityValue() as? Double == 0.72)

        // Fits cleanly in the narrowest window.
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        for view in [loading.title, loading.progressBar, loading.subtitle] as [NSView] {
            #expect(loading.bounds.contains(view.frame))
        }
        #expect(loading.title.frame.maxY < loading.progressBar.frame.minY)
        #expect(loading.progressBar.frame.maxY < loading.subtitle.frame.minY)

        // A long name is shortened on the same line, and VoiceOver reads it whole.
        let name = String(repeating: "projeto-", count: 10)
        let long = LoadingView(project: name, progress: 0.72, theme: theme)
        scene.canvas.show(loading: long)
        scene.window.layoutIfNeeded()
        #expect(long.title.naturalWidth > long.title.frame.width)
        #expect(long.title.frame == loading.title.frame)
        #expect(try scene.screenshot().has(tokens.text, in: scene.canvas.convert(long.title.frame, from: long)))
        #expect(long.title.accessibilityValue() as? String == "Reabrindo \(name)")
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ScreenPolishTests {
    @Test(arguments: Theme.allCases)
    func `alert dialog follows the design metrics and paints the primary button blue`(theme: Theme) throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let dialog = DialogView(.damagedLayout, theme: theme) { _ in }
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()

        // As tall as what is in it, and in the middle.
        #expect(dialog.card.frame == CGRect(x: 291, y: 289, width: 539, height: 203))
        #expect(dialog.text.frame.minY == 64)
        #expect(dialog.secondary.frame.minY == 93)
        #expect(dialog.buttons[0].frame == CGRect(x: 156, y: 133, width: 121, height: 42))
        #expect(dialog.buttons[1].frame == CGRect(x: 287, y: 133, width: 224, height: 42))

        let tokens = Tokens.of(theme)
        let image = try scene.screenshot()
        let primary = scene.canvas.convert(dialog.buttons[1].bounds, from: dialog.buttons[1])
        #expect(Surface.of(.primary, theme, options: .current).paints(image.color(Int(primary.minX) + 8, Int(primary.midY))))

        // Focusing the primary button draws a visible blue ring separated from the button fill.
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === dialog.buttons[1])
        let focused = try scene.screenshot()
        let glow = Surface.of(.primary, theme, options: .current).glow
        #expect(Surface.of(.menu, theme).paints(focused.color(Int(primary.midX), Int(primary.minY) - 1), with: glow, at: 0.5))
        #expect(focused.color(Int(primary.midX), Int(primary.minY) - 3).isClose(tokens.accent))
    }

    @Test func `the title and the buttons of each question are where the design has them, with its weights`() {
        Fonts.register()
        let programs = [("Claude Code", "filtros"), ("npm", "api"), ("vim", "docs")].map {
            RunningProgram(id: TerminalID(), program: $0.0, folder: "/tmp/" + $0.1)
        }
        // From the left edge of the canvas to the two sides of each button.
        for (content, titleX, sides) in [
            (.closing(TerminalID(), program: "npm", folder: "/a", home: "/"), 335, [[480, 602], [612, 785]]),
            (.question(.running(programs), home: "/"), 319, [[377, 487], [497, 651], [661, 802]]),
            (.question(.layoutNotSaved, home: "/"), 319, [[354, 475], [485, 639], [649, 802]]),
            (.question(.silentService, home: "/"), 319, [[447, 568], [578, 802]]),
        ] as [(DialogContent, CGFloat, [[CGFloat]])] {
            let dialog = DialogView(content, theme: .light) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.window)
            dialog.layout()
            let card = dialog.card.frame
            #expect(card.minX + dialog.title.frame.minX == titleX, "\(content.title)")
            #expect(dialog.buttons.map { [card.minX + $0.frame.minX, card.minX + $0.frame.maxX] } == sides, "\(content.title)")
            #expect(dialog.title.font == Fonts.inter(23, weight: 600) && dialog.text.font == Fonts.inter(15, weight: 600))
            #expect(dialog.buttons.allSatisfy { $0.label.font == Fonts.inter(15, weight: $0.style == .normal ? 500 : 600) })
        }
        // A title that does not fit in the usual width makes the question wider.
        let version = DialogView(.otherVersion(HelloResponse(version: 4, terminals: []), home: "/"), theme: .light) { _ in }
        version.frame = CGRect(origin: .zero, size: Metrics.window)
        version.layout()
        #expect(abs(version.card.frame.width - 615) <= 2, "\(version.card.frame.width)")
        // The ones on the canvas are lighter.
        for style in [ActionButton.Style.canvas, .canvasPrimary] {
            #expect(ActionButton("a", style: style, theme: .light).label.font == Fonts.inter(13, weight: 400))
        }
    }

    /// With less than 600 points everything is smaller, and what does not fit in a list scrolls.
    @Test func `a low window has the compact question, and a taller one brings the other back`() throws {
        Fonts.register()
        let programs = (1...9).map { RunningProgram(id: TerminalID(), program: "npm", folder: "/tmp/\($0)") }
        let dialog = DialogView(.question(.running(programs), home: "/"), theme: .light) { _ in }
        let list = try #require(dialog.programList)
        for (size, card, title, text, button, radius) in [
            (CGSize(width: 1120, height: 600), 539, 23, 15, 42, 32), (CGSize(width: 1120, height: 599), 490, 19, 14.5, 34, 26),
            (CGSize(width: 640, height: 380), 490, 19, 14.5, 34, 26), (Metrics.window, 539, 23, 15, 42, 32),
        ] as [(CGSize, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] {
            dialog.frame = CGRect(origin: .zero, size: size)
            dialog.layoutSubtreeIfNeeded()
            #expect(dialog.card.frame.width == card && dialog.card.radius == radius, "\(size)")
            #expect(dialog.title.font.pointSize == title && dialog.text.font.pointSize == text, "\(size)")
            #expect(dialog.secondary.leadIn?.font.pointSize == text && list.rows[0].nameLabel.font.pointSize == text, "\(size)")
            #expect(dialog.buttons.allSatisfy { $0.frame.height == button && dialog.card.bounds.contains($0.frame) }, "\(size)")
            #expect(dialog.card.frame.minY >= 12 && dialog.card.frame.maxY <= size.height - 12, "\(size) \(dialog.card.frame)")
            #expect(list.canScroll && list.showsBottomFade, "\(size)")
        }
    }

    @Test(arguments: Theme.allCases)
    func `quit dialog uses its button widths, keeps comfortable spacing and works with VoiceOver`(theme: Theme) throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let programs = [
            RunningProgram(id: TerminalID(), program: "claude", folder: "/tmp/filtros"),
            RunningProgram(id: TerminalID(), program: "npm", folder: "/tmp/api"),
        ]
        let dialog = DialogView(.question(.running(programs), home: "/"), theme: theme) { _ in }
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()

        #expect(dialog.buttons.map(\.frame.width) == [110, 154, 141])
        #expect(dialog.buttons[0].style == .normal)
        #expect(dialog.buttons[1].style == .normal)
        #expect(dialog.buttons[2].style == .destructive)
        let note = try #require(dialog.note)
        #expect(dialog.buttons[0].frame.minY - note.frame.maxY >= Metrics.Modal.regular.bodyGap)

        // VoiceOver finds the modal dialog and all three buttons, and nothing behind it.
        #expect(scene.canvas.accessibilityChildren()?.count == 1)
        #expect(scene.canvas.accessibilityChildren()?.first as? DialogView === dialog)
        let children = NSAccessibility.unignoredChildren(from: dialog.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        let buttons = children.filter { $0.accessibilityRole() == .button }
        #expect(buttons == dialog.buttons)
        #expect(buttons.map { $0.accessibilityLabel() } == ["Cancelar", "Deixar rodando", "Encerrar tudo"])
        #expect(buttons.map { $0.isAccessibilityFocused() } == [true, false, false])
        scene.key("\t", code: 48)
        #expect(buttons.map { $0.isAccessibilityFocused() } == [false, true, false])
        scene.key("\t", code: 48)
        #expect(buttons.map { $0.isAccessibilityFocused() } == [false, false, true])
        let texts = children.compactMap { ($0 as? TextLabel)?.text }
        #expect(texts.contains("Em execução  ·  2 programas"))
        #expect(texts.contains("Encerrar tudo interrompe os programas. Ao reabrir, os terminais voltam com o texto anterior, prontos para novos comandos. Nada roda de novo sozinho."))
        let listRows = try #require(dialog.programList?.rows)
        #expect(listRows.map { $0.accessibilityValue() as? String } == ["claude, filtros", "npm, api"])
    }

    @Test(arguments: Theme.allCases)
    func `every dialog keeps space above its buttons in a narrow window with long names`(theme: Theme) {
        Fonts.register()
        let long = "a-program-with-a-long-name-" + String(repeating: "x", count: 30)
        let many = (1...8).map { _ in RunningProgram(id: TerminalID(), program: long, folder: "/tmp/" + long) }
        let version = HelloResponse(version: 4, terminals: many.map { .init(program: $0.program, folder: $0.folder) })
        var withGroup = DialogContent.closing(TerminalID(), program: String(long.prefix(80)), folder: "/tmp/" + long, home: "/")
        withGroup.note = "Os 32 cabos deste terminal saem, e as conversas são apagadas. " + GroupText.ends(long, sayingItKeeps: true)
        for content in [
            DialogContent.closing(TerminalID(), program: String(long.prefix(80)), folder: "/tmp/" + long, home: "/"),
            withGroup,
            .question(.running(many), home: "/"),
            .question(.layoutNotSaved, home: "/"),
            .question(.textNotSaved, home: "/"),
            .question(.notesNotSaved, home: "/"),
            .question(.silentService, home: "/"),
            .damagedLayout,
            .otherVersion(version, home: "/"),
            .otherVersionNotSaved,
        ] {
            let dialog = DialogView(content, theme: theme) { _ in }
            dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
            dialog.layout()
            #expect(dialog.bounds.contains(dialog.card.frame), "\(content.title)")
            let shownLabels = [dialog.text, dialog.secondary, dialog.note].compactMap(\.self).filter { !$0.text.isEmpty }
            let lastLabel = shownLabels.last!
            #expect(dialog.buttons[0].frame.minY - lastLabel.frame.maxY >= Metrics.Modal.compact.bodyGap, "\(content.title)")
        }
    }

    @Test(arguments: Theme.allCases)
    func `notices use amber for missing folder, neutral for reconnecting and error for failures`(theme: Theme) throws {
        let scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let tokens = Tokens.of(theme)

        let cases: [(CanvasNotice, ColorValue, String?)] = [
            (.folderMissing("/tmp/timeout"), tokens.warning, "Localizar"),
            (.reconnecting, tokens.text, nil),
            (.layoutNotSaved, tokens.error, "Tentar de novo"),
            (.textNotSaved, tokens.error, nil),
            (.textNotRemoved, tokens.error, "Voltar"),
        ]
        for (kind, expected, action) in cases {
            var clicked = 0
            scene.canvas.show(notice: kind) { clicked += 1 }
            scene.window.layoutIfNeeded()
            let notice = try #require(scene.canvas.notice)
            #expect(notice.tint == expected && notice.text.color == tokens.text.ns)
            let image = try scene.screenshot(notice, pixelsPerPoint: 2)
            #expect((kind.icon == nil) == (kind.tone == .neutral), "\(kind)")
            // In pixels. The icon is there, or the start of the text where there is none.
            #expect(image.has(expected, in: CGRect(x: 36, y: 34, width: 36, height: 36)), "\(kind)")
            #expect(notice.text.isAccessibilityElement())
            #expect(notice.text.accessibilityValue() as? String == kind.text)
            if let action {
                let button = try #require(notice.button)
                #expect(button.accessibilityLabel() == action)
                #expect(button.accessibilityPerformPress())
                #expect(clicked == 1)
            } else {
                #expect(notice.button == nil)
            }
        }
    }

    @Test func `restored text renders in ANSI 8 and follows theme changes`() async throws {
        let service = RestartingService()
        let first = Scene(connect: service.connect)
        await first.controller.start()
        first.drawArea()
        try #require(await waitUntil { first.canvas.frameViews.count == 1 })
        let opened = try #require(first.canvas.frameViews.first)
        service.current.shells[0].emit("\u{1B}[32m████\u{1B}[0m")
        try #require(await waitUntil { opened.text.contains("████") })
        #expect(await first.controller.quit())
        service.crash()

        let reopened = Scene(base: first.base, connect: service.connect)
        await reopened.controller.start()
        let frameView = try #require(reopened.canvas.frameViews.first)
        try #require(await waitUntil { frameView.text.contains("████") && frameView.text.contains("Sessão restaurada") })

        for theme in Theme.allCases {
            reopened.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
            #expect(await waitUntil { reopened.canvas.theme == theme })
            let image = try reopened.screenshot(frameView.surface)
            let palette = TerminalPalette.of(theme)
            #expect(image.has(palette.ansi[8], in: CGRect(x: 19, y: 2, width: 60, height: 24)), "\(theme)")
            #expect(!image.has(palette.ansi[2], in: CGRect(x: 19, y: 2, width: 60, height: 24)), "\(theme)")
        }
    }

    @Test(arguments: Theme.allCases)
    func `every screen renders in light and dark themes`(theme: Theme) async throws {
        let captureDir = ProcessInfo.processInfo.environment["NEXO_CAPTURE_DIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
        let suffix = theme == .light ? "light" : "dark"
        let appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)

        func capture(_ scene: Scene, _ name: String) throws {
            scene.window.appearance = appearance
            scene.window.layoutIfNeeded()
            let image = try scene.screenshot()
            #expect(image.pixelsWide == Int(Metrics.window.width))
            #expect(image.pixelsHigh == Int(Metrics.window.height))
            if let captureDir, let data = image.representation(using: .png, properties: [:]) {
                try FileManager.default.createDirectory(at: captureDir, withIntermediateDirectories: true)
                try data.write(to: captureDir.appending(path: "\(name)-\(suffix).png"))
            }
        }

        // Two live terminals (reopen + background for dialogs and notices).
        let tempRoot = TestFolder.new("capture").resolvingSymlinksInPath()
        let filtros = tempRoot.appending(path: "app-pedidos/filtros", directoryHint: .isDirectory)
        let api = tempRoot.appending(path: "app-pedidos/api", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: filtros, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: api, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let service = RestartingService()
        let first = Scene(connect: service.connect)
        first.window.appearance = appearance
        await first.controller.start()
        first.drawArea(CGRect(x: 100, y: 112, width: 460, height: 360))
        try #require(await waitUntil { first.canvas.frameViews.count == 1 })
        first.drawArea(CGRect(x: 590, y: 112, width: 474, height: 340))
        try #require(await waitUntil { first.canvas.frameViews.count == 2 })
        service.current.shells[0].folder = filtros.path
        service.current.shells[1].folder = api.path
        service.current.shells[0].emit("filtros % git status\r\n\u{1B}[32mmodified: Lista.tsx\u{1B}[0m\r\n\r\nfiltros % ")
        service.current.shells[1].emit("api % npm test\r\n\u{1B}[32m3 testes passaram\u{1B}[0m\r\n\r\napi % ")
        try #require(await waitUntil {
            first.canvas.frameViews[0].text.contains("Lista.tsx") && first.canvas.frameViews[1].text.contains("3 testes passaram")
        })
        try capture(first, "reopen")

        // Dialogs over the canvas.
        let running = [
            RunningProgram(id: first.canvas.frameViews[0].id, program: "claude", folder: "/tmp/filtros"),
            RunningProgram(id: first.canvas.frameViews[1].id, program: "npm", folder: "/tmp/api"),
        ]
        let otherHello = HelloResponse(version: 7, terminals: [
            .init(program: "claude", folder: "/tmp/filtros"),
            .init(program: "npm", folder: "/tmp/api"),
        ])
        let dialogs: [(String, DialogContent)] = [
            ("restoreDamaged", .damagedLayout),
            ("quitRunning", .question(.running(running), home: "/")),
            ("quitFailed", .question(.layoutNotSaved, home: "/")),
            ("quitTextFailed", .question(.textNotSaved, home: "/")),
            ("quitSilent", .question(.silentService, home: "/")),
            ("otherVersion", .otherVersion(otherHello, home: "/", windowVersion: 8)),
            ("closeBusy", .closing(first.canvas.frameViews[0].id, program: "npm", folder: "/tmp/api", home: "/")),
        ]
        for (name, content) in dialogs {
            first.canvas.show(dialog: DialogView(content, theme: theme) { _ in })
            try capture(first, name)
        }
        first.canvas.show(dialog: nil)

        // Notices over the canvas.
        for (name, notice) in [
            ("restorePartial", CanvasNotice.folderMissing("/tmp/timeout")),
            ("canvasSave", CanvasNotice.layoutNotSaved),
            ("reconnecting", CanvasNotice.reconnecting),
        ] {
            first.canvas.show(notice: notice)
            try capture(first, name)
        }
        first.canvas.show(notice: nil)

        // Loading screen.
        first.canvas.show(loading: LoadingView(project: "app-pedidos", progress: 0.72, theme: theme))
        try capture(first, "restoreLoading")
        first.canvas.show(loading: nil)

        // Restored after quit / restartMac (ANSI 8 grey text + Sessão restaurada + prompt).
        #expect(await first.controller.quit())
        service.crash()
        let restarted = Scene(base: first.base, connect: service.connect)
        restarted.window.appearance = appearance
        await restarted.controller.start()
        try #require(await waitUntil {
            restarted.canvas.frameViews.count == 2
                && restarted.canvas.frameViews[0].text.contains("Sessão restaurada")
                && restarted.canvas.frameViews[1].text.contains("Sessão restaurada")
        })
        // Each folder answers in its own time.
        for shell in service.current.shells { shell.emit("\(shell.folder == api.path ? "api" : "filtros") % novo-prompt") }
        try #require(await waitUntil {
            restarted.canvas.frameViews[0].text.contains("novo-prompt")
                && restarted.canvas.frameViews[1].text.contains("novo-prompt")
        })
        try capture(restarted, "restartMac")
    }
}
