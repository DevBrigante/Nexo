import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private final class ScreenDisk: @unchecked Sendable {
    let base: String
    private let git: LocalGit
    private let inspector: FolderInspector
    private let lock = NSLock()
    private var _answers: [String: FolderReport] = [:]
    private var _held: Set<String> = []
    private var _asked: [String] = []

    init() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "nexo-screens-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let resolved = try #require(realpath(folder.path, nil))
        defer { free(resolved) }
        base = String(cString: resolved)
        git = try #require(LocalGit(home: base))
        inspector = FolderInspector(git: git, presenceTimeout: .seconds(60), gitTimeout: .seconds(30))
    }

    func answer(_ folder: String, _ report: FolderReport) { lock.withLock { _answers[folder] = report } }
    func hold(_ folder: String) { lock.withLock { _ = _held.insert(folder) } }
    func release(_ folder: String) { lock.withLock { _ = _held.remove(folder) } }
    func wasAsked(_ folder: String) -> Bool { lock.withLock { _asked.contains(folder) } }

    @Sendable func inspect(_ folder: String, _ check: FolderCheck) async -> FolderReport {
        lock.withLock { _asked.append(folder) }
        while lock.withLock({ _held.contains(folder) }) { try? await Task.sleep(for: .milliseconds(10)) }
        if let answer = lock.withLock({ _answers[folder] }) { return answer }
        return await inspector.inspect(folder, check)
    }

    func folder(_ name: String) throws -> String {
        let path = base + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func move(_ folder: String, to name: String) throws -> String {
        let path = base + "/" + name
        try FileManager.default.moveItem(atPath: folder, toPath: path)
        return path
    }

    func close(_ folder: String) throws { try #require(chmod(folder, 0) == 0) }

    @discardableResult
    func run(_ folder: String, _ arguments: String...) async throws -> String {
        try await runGit(git, home: base, in: folder, arguments)
    }

    func repository(_ name: String, branch: String = "main") async throws -> (folder: String, commit: String) {
        let path = try folder(name)
        try await run(path, "init", "-b", branch)
        try await run(path, "commit", "--allow-empty", "-m", name)
        return (path, try await run(path, "rev-parse", "HEAD"))
    }

    func cleanUp() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] { chmod(base + "/" + name, 0o700) }
        try? FileManager.default.removeItem(atPath: base)
    }
}

private func makeProject(_ folder: String, commit: String? = nil) -> Workspace {
    var workspace = Workspace(id: UUID(), folder: folder)
    workspace.firstCommit = commit
    return workspace
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspaceScreensTests {
    private let disk: ScreenDisk

    init() throws { disk = try ScreenDisk() }

    private func makeScene(
        projects: [Workspace]? = nil,
        openingDelay: Duration = .milliseconds(300),
        noticeDuration: Duration = .seconds(5)
    ) -> Scene {
        Scene(
            service: TestService(inspectFolder: disk.inspect),
            openingDelay: openingDelay,
            noticeDuration: noticeDuration,
            projects: projects
        )
    }

    // MARK: S1 · firstLaunch, empty canvas, alreadyOpen

    @Test func `empty list shows firstLaunch, opening shows empty canvas, and reopening active notifies alreadyOpen`() async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: nil, noticeDuration: .milliseconds(250))
        await scene.controller.start()

        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        #expect(scene.canvas.workspaceBar.isHidden && scene.canvas.toolbar.isHidden && scene.canvas.zoomControls.isHidden)
        #expect(scene.canvas.emptyCanvasView.isHidden)
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(try #require(scene.canvas.welcomeView?.frame)))

        // Cancelling the folder picker keeps firstLaunch and an empty list.
        scene.picker.answers = [nil]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        #expect(scene.controller.list.workspaces.isEmpty)

        // Opening a folder leaves firstLaunch and displays the empty canvas.
        let appFolder = try disk.folder("app-pedidos")
        scene.picker.answers = [appFolder]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.welcomeView == nil)
        #expect(!scene.canvas.workspaceBar.isHidden && !scene.canvas.toolbar.isHidden && !scene.canvas.zoomControls.isHidden)
        #expect(scene.canvas.workspaceBar.name.text == "app-pedidos")
        #expect(!scene.canvas.emptyCanvasView.isHidden)
        #expect(scene.canvas.emptyCanvasView.title.text == "app-pedidos")
        #expect(scene.canvas.emptyCanvasView.path.text.hasSuffix("app-pedidos"))
        #expect(scene.canvas.emptyCanvasView.hint.text == "Clique no ícone de terminal e desenhe a área no canvas.")

        // Choosing the active folder again shows alreadyOpen with "Ver projetos", which opens the panel.
        scene.picker.answers = [appFolder]
        await scene.controller.chooseFolder()
        let notice = try #require(scene.canvas.notice)
        #expect(notice.text.text == "app-pedidos já está aberto.")
        #expect(notice.button?.label.text == "Ver projetos")
        scene.window.layoutIfNeeded()
        scene.click(try #require(notice.button))
        #expect(scene.canvas.notice == nil && scene.canvas.workspacePanel != nil)
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil)

        // The temporary notice also disappears automatically.
        scene.picker.answers = [appFolder]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.notice?.notice == .alreadyOpen("app-pedidos"))
        #expect(await waitUntil { scene.canvas.notice == nil })

        // Activating the tool hides the empty canvas hint; cancelling brings it back.
        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        scene.pickTool()
        #expect(scene.canvas.emptyCanvasView.isHidden)
        scene.esc()
        #expect(!scene.canvas.emptyCanvasView.isHidden)

        // Opening a terminal hides the empty canvas hint; closing it brings it back.
        let frameView = try await scene.open()
        #expect(scene.canvas.emptyCanvasView.isHidden)
        scene.click(frameView.closeButton)
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(!scene.canvas.emptyCanvasView.isHidden)
    }

    // MARK: S2 · Git hints on empty canvas and branch in preview

    @Test func `empty canvas hints and terminal preview reflect Git state and reread on tool activation`() async throws {
        defer { disk.cleanUp() }
        let plain = try disk.folder("plain")
        let empty = try disk.folder("empty")
        try await disk.run(empty, "init", "-b", "main")
        let (detached, _) = try await disk.repository("detached")
        try await disk.run(detached, "checkout", "--detach")
        let (feature, _) = try await disk.repository("feature", branch: "feature/filtros")
        let broken = try await disk.repository("broken").folder
        try "garbage".write(toFile: broken + "/.git/HEAD", atomically: true, encoding: .utf8)

        let scene = makeScene(projects: nil)
        await scene.controller.start()

        let cases: [(folder: String, branch: String?, footnote: String?)] = [
            (plain, "Sem Git", "Abra uma pasta com Git para usar worktrees."),
            (empty, "main", "Faça o primeiro commit para criar uma worktree."),
            (detached, "HEAD destacado", nil),
            (feature, "feature/filtros", nil),
            (broken, nil, nil),
        ]

        for entry in cases {
            scene.picker.answers = [entry.folder]
            await scene.controller.chooseFolder()
            let emptyView = scene.canvas.emptyCanvasView
            if let footnote = entry.footnote {
                #expect(!emptyView.footnote.isHidden && emptyView.footnote.text == footnote)
            } else {
                #expect(emptyView.footnote.isHidden)
            }
            scene.pickTool()
            scene.mouse(.leftMouseDown, 100, 100)
            scene.mouse(.leftMouseDragged, 640, 442)
            let preview = try #require(scene.canvas.preview)
            preview.layoutSubtreeIfNeeded()
            if let branch = entry.branch {
                #expect(!preview.branch.isHidden && preview.branch.text == branch)
            } else {
                #expect(preview.branch.isHidden)
            }
            scene.esc()
        }

        // Switching branch in the active repository is picked up when activating the tool.
        scene.picker.answers = [feature]
        await scene.controller.chooseFolder()
        try await disk.run(feature, "checkout", "-b", "fix/busca")
        scene.pickTool()
        #expect(await waitUntil { scene.canvas.newTerminalBranch == "fix/busca" })
        // A branch that does not fit next to the folder hides the branch and keeps only the folder.
        let longBranch = String(repeating: "very-long-branch-", count: 4)
        try await disk.run(feature, "checkout", "-b", longBranch)
        scene.esc()
        scene.pickTool()
        #expect(await waitUntil { scene.canvas.newTerminalBranch == longBranch })
        scene.mouse(.leftMouseDown, 100, 100)
        scene.mouse(.leftMouseDragged, 439, 299)
        let narrowPreview = try #require(scene.canvas.preview)
        narrowPreview.layoutSubtreeIfNeeded()
        #expect(narrowPreview.branch.isHidden && !narrowPreview.folder.text.isEmpty)
        scene.esc()
    }

    // MARK: S2(f) & S8 · Opening card after 300 ms and cancellation

    @Test func `a slow folder shows Lendo o projeto after the delay and Esc or Cancelar aborts it`() async throws {
        defer { disk.cleanUp() }
        let first = makeProject(try disk.folder("first"))
        let slow = try disk.folder("projeto-lento")
        let scene = makeScene(projects: [first], openingDelay: .milliseconds(60))
        await scene.controller.start()
        let frameView = try await scene.open()

        disk.hold(slow)
        scene.picker.answers = [slow]
        let task = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { disk.wasAsked(slow) })
        // Not yet shown before the delay finishes, then appears.
        #expect(await waitUntil { scene.canvas.openingView != nil })
        let opening = try #require(scene.canvas.openingView)
        #expect(opening.model.projectName == "projeto-lento")
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(opening.frame))

        // Live terminals keep receiving input while the slow folder is being inspected.
        scene.type("echo ok")
        #expect(await waitUntil { scene.service.shells[0].typed == "echo ok\r" })

        // Esc cancels the slow reading and returns to the previous canvas without adding a project.
        scene.esc()
        #expect(scene.canvas.openingView == nil)
        disk.release(slow)
        await task.value
        #expect(scene.controller.list.workspaces.map(\.id) == [first.id])
        #expect(scene.canvas.frameViews.map(\.id) == [frameView.id])
    }

    // MARK: S6 · Workspace panel, filter, keyboard, running dot, scroll, narrow window

    @Test func `panel filters, navigates with keyboard, shows running dots, blocks canvas scroll, and fits in 640x480`() async throws {
        defer { disk.cleanUp() }
        let (appFolder, _) = try await disk.repository("app-pedidos", branch: "main")
        let saoFolder = try disk.folder("São João")
        let apiXFolder = try disk.folder("x/api")
        let apiYFolder = try disk.folder("y/api")

        let app = makeProject(appFolder)
        let sao = makeProject(saoFolder)
        let apiX = makeProject(apiXFolder)
        let apiY = makeProject(apiYFolder)

        let scene = makeScene(projects: [app, sao, apiX, apiY])
        scene.window.setContentSize(Metrics.minWindow)
        await scene.controller.start()

        // 1 terminal in app-pedidos, 2 in São João (one running sleep 60).
        let client = try #require(scene.controller.connection.client)
        _ = try await client.request(
            .open(id: TerminalID(), project: app.id, folder: app.folder, grid: Grid(columns: 63, rows: 13)),
            as: TerminalState.self
        )
        _ = try await client.request(
            .open(id: TerminalID(), project: sao.id, folder: sao.folder, grid: Grid(columns: 63, rows: 13)),
            as: TerminalState.self
        )
        _ = try await client.request(
            .open(id: TerminalID(), project: sao.id, folder: sao.folder, grid: Grid(columns: 63, rows: 13)),
            as: TerminalState.self
        )
        try #require(await waitUntil { scene.service.shells.count == 3 })
        scene.service.shells[1].inForeground = .program("sleep")
        scene.service.shells[1].emit("tick")

        // In 640×480 the workspace bar does not overlap the toolbar, and the free title-bar strip still moves the window.
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.workspaceBar.frame.maxX < scene.canvas.toolbar.frame.minX)
        #expect(scene.canvas.isTitleBar(CGPoint(x: scene.canvas.toolbar.frame.maxX + 40, y: 20)))

        // Blue dot on workspace bar with required accessibility label. That the service tells it within 3 seconds is in
        // `ServiceCoreTests`.
        #expect(await waitUntil { scene.canvas.workspaceBar.hasOtherRunning })
        #expect(!scene.canvas.workspaceBar.runningDot.isHidden)
        #expect(scene.canvas.workspaceBar.runningDot.accessibilityLabel() == "programas rodando em outro projeto")
        #expect(scene.canvas.workspaceBar.accessibilityLabel()?.contains("programas rodando em outro projeto") == true)

        // Open panel with ⇧⌘O (menu action).
        let menu = NexoApp.menu().item(withTitle: "Projeto")?.submenu
        let switchItem = try #require(menu?.item(withTitle: "Trocar de projeto…"))
        #expect(switchItem.keyEquivalent == "o" && switchItem.keyEquivalentModifierMask == [.command, .shift])
        #expect(scene.window.validateMenuItem(switchItem))
        scene.window.switchProject(nil)

        let panel = try #require(scene.canvas.workspacePanel)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(panel.frame))
        #expect(panel.frame.width == Metrics.WorkspacePanel.wideWidth)
        #expect(panel.model.selectedID == app.id)
        #expect(panel.model.hasRunning(sao.id))
        #expect(!panel.model.hasRunning(app.id))

        // Wait for Git read of app-pedidos and São João to populate branch / Sem Git.
        #expect(await waitUntil { scene.controller.list.workspace(app.id)?.branch == "main" })
        // Populate usesGit on São João as if previously visited.
        await scene.controller.enter(sao.id)
        #expect(await waitUntil { scene.controller.list.workspace(sao.id)?.usesGit == false })
        await scene.controller.enter(app.id)
        scene.window.switchProject(nil)
        let reopenedPanel = try #require(scene.canvas.workspacePanel)
        scene.window.layoutIfNeeded()

        #expect(reopenedPanel.model.results.map(\.id) == [app.id, sao.id, apiX.id, apiY.id])
        #expect(reopenedPanel.model.subtitle(of: scene.controller.list.workspace(app.id)!) == "main  ·  1 terminal")
        #expect(reopenedPanel.model.subtitle(of: scene.controller.list.workspace(sao.id)!) == "Sem Git  ·  2 terminais")
        let apiXSub = reopenedPanel.model.subtitle(of: scene.controller.list.workspace(apiX.id)!)
        let apiYSub = reopenedPanel.model.subtitle(of: scene.controller.list.workspace(apiY.id)!)
        #expect(apiXSub.contains("x/api") && apiXSub.hasSuffix("Vazio"))
        #expect(apiYSub.contains("y/api") && apiYSub.hasSuffix("Vazio"))

        // Filter field has focus and accessibility label.
        #expect(await waitUntil { reopenedPanel.filterField != nil })
        let field = try #require(reopenedPanel.filterField)
        #expect(field.accessibilityLabel() == "Filtrar projetos")
        reopenedPanel.focusFilter()
        let responder = scene.window.firstResponder
        #expect(responder === field || responder === field.currentEditor())

        // Filter: "sao", "api", "zzz", then clear.
        reopenedPanel.model.query = "sao"
        #expect(reopenedPanel.model.results.map(\.id) == [sao.id])
        #expect(reopenedPanel.model.backgroundProjects.map(\.id) == [app.id])

        reopenedPanel.model.query = "api"
        #expect(reopenedPanel.model.results.map(\.id) == [apiX.id, apiY.id])
        #expect(reopenedPanel.model.backgroundProjects.map(\.id) == [app.id, sao.id])

        reopenedPanel.model.query = "zzz"
        #expect(reopenedPanel.model.results.isEmpty)
        reopenedPanel.model.clearFilter()
        #expect(reopenedPanel.model.results.map(\.id) == [app.id, sao.id, apiX.id, apiY.id])
        #expect(reopenedPanel.model.selectedID == app.id)

        // Scrolling over the panel does not move the canvas camera, and cursor returns nil.
        let cameraBefore = scene.canvas.camera
        let overPanel = scene.center(reopenedPanel)
        scene.scroll(0, -120, at: overPanel)
        #expect(scene.canvas.camera == cameraBefore)
        #expect(scene.canvas.keepsScrollInOverlay(at: overPanel))

        // Down arrow + Return (real key events through CanvasWindow) opens São João and puts it first; the blue dot disappears.
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125)
        #expect(reopenedPanel.model.selectedID == sao.id)
        scene.key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126)
        #expect(reopenedPanel.model.selectedID == app.id)
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125)
        #expect(reopenedPanel.model.selectedID == sao.id)
        scene.key("\r", code: 36)
        #expect(scene.canvas.workspacePanel == nil)
        #expect(await waitUntil { scene.controller.document.id == sao.id })
        #expect(scene.controller.list.workspaces.first?.id == sao.id)
        #expect(!scene.canvas.workspaceBar.hasOtherRunning)
        #expect(scene.canvas.workspaceBar.runningDot.isHidden)

        // Clicking the workspace bar opens the panel; Esc, X, and clicking outside close it without switching.
        scene.click(scene.canvas.workspaceBar)
        #expect(scene.canvas.workspacePanel != nil)
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == sao.id)

        scene.click(scene.canvas.workspaceBar)
        scene.canvas.workspacePanel?.model.onClose()
        #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == sao.id)

        scene.click(scene.canvas.workspaceBar)
        let outside = CGPoint(x: scene.canvas.bounds.maxX - 20, y: scene.canvas.bounds.midY)
        scene.click(at: outside)
        #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == sao.id)
    }

    // MARK: The keyboard, and the words of a row

    @Test func `however the panel ends without a switch, the terminal in use gets the keyboard back`() async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), moved = makeProject(disk.base + "/site-pessoal")
        let slow = try disk.folder("lento")
        let scene = makeScene(projects: [app, moved], openingDelay: .milliseconds(20))
        await scene.controller.start()
        let frameView = try await scene.open(at: 60, 100)

        func openPanel() throws -> WorkspacePanelModel {
            scene.window.switchProject(nil)
            let panel = try #require(scene.canvas.workspacePanel)
            panel.focusFilter()
            #expect(!frameView.isFocused)
            return panel.model
        }

        // Return on the project that is already on the screen. Holding it down does not reach the program.
        _ = try openPanel()
        scene.key("\r", code: 36)
        #expect(scene.canvas.workspacePanel == nil && frameView.isFocused)
        scene.key("\r", code: 36, isRepeat: true)
        scene.type("echo ok")
        #expect(await waitUntil { scene.service.shells[0].typed.hasSuffix("echo ok\r") })
        #expect(scene.service.shells[0].typed == "echo ok\r")

        // A project whose folder is gone.
        try openPanel().onSelect(moved.id)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(frameView.isOutlined)
        scene.esc()
        #expect(scene.canvas.dialog == nil && frameView.isFocused)

        // Another folder: given up, the one already open, and one that is not there.
        try openPanel().onOpenFolder()
        #expect(await waitUntil { scene.picker.questions.count == 1 })
        #expect(frameView.isFocused)
        scene.picker.answers = [app.folder]
        try openPanel().onOpenFolder()
        #expect(await waitUntil { scene.canvas.notice?.notice == .alreadyOpen("app-pedidos") })
        #expect(frameView.isFocused)
        scene.picker.answers = [disk.base + "/gone"]
        try openPanel().onOpenFolder()
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.esc()
        #expect(frameView.isFocused)

        // With the panel still open, a question or a slow reading takes its place.
        _ = try openPanel()
        scene.picker.answers = [disk.base + "/gone"]
        await scene.controller.chooseFolder()
        try #require(scene.canvas.dialog != nil && scene.canvas.workspacePanel == nil)
        #expect(frameView.isOutlined)
        scene.esc()
        #expect(frameView.isFocused)

        _ = try openPanel()
        disk.hold(slow)
        scene.picker.answers = [slow]
        let choosing = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(scene.canvas.workspacePanel == nil)
        scene.esc()
        disk.release(slow)
        await choosing.value
        #expect(frameView.isFocused)

        // Without a terminal in use, none gets it.
        scene.click(at: CGPoint(x: 700, y: 700))
        _ = try openPanel()
        scene.key("\r", code: 36)
        #expect(!frameView.isFocused && scene.window.firstResponder === scene.canvas)
    }

    /// The columns of the second line of a row that have something written, in a picture of the panel.
    private struct Subtitle {
        let image: NSBitmapImageRep
        /// In pixels, as the columns.
        let area: CGRect
        let scale: Int

        private func column(_ x: Int) -> [ColorValue] { (Int(area.minY)..<Int(area.maxY)).map { image.color(x, $0) } }

        private var written: [Int] {
            let background = image.color(Int(area.minX), Int(area.maxY) - 1)
            return (Int(area.minX)..<Int(area.maxX)).filter { x in !column(x).allSatisfy { $0.isClose(background) } }
        }

        @MainActor private func columns(of text: String) -> Int {
            (Int((text as NSString).size(withAttributes: [.font: Fonts.rowSubtitle]).width) - 2) * scale
        }

        @MainActor func start(_ text: String) throws -> [ColorValue] {
            let first = try #require(written.first)
            return (first..<first + columns(of: text)).flatMap(column)
        }

        @MainActor func end(_ text: String) throws -> [ColorValue] {
            let last = try #require(written.last)
            return (last - columns(of: text) + 1...last).flatMap(column)
        }
    }

    /// The rows of a panel with 12 terminals in each project, but none in the last one.
    /// On a screen of 2 pixels per point a text may start at half a point, and only a picture with the same pixels has it sharp.
    private func subtitles(
        _ projects: [Workspace], width: CGFloat, scale: Int, query: String = "", badge: FolderBadge? = nil
    ) throws -> [Subtitle] {
        typealias P = Metrics.WorkspacePanel
        let model = WorkspacePanelModel(
            theme: .light, list: WorkspaceList(projects), activeID: projects[0].id, home: "/home",
            onSelect: { _ in }, onOpenFolder: {}, onClose: {}
        )
        for project in projects.dropLast() { model.terminalCounts[project.id] = 12 }
        for project in projects.suffix(2) { model.folderBadges[project.id] = badge }
        if !query.isEmpty { model.query = query }
        try #require(model.results == projects)
        let scene = Scene(), host = WorkspacePanelHostView(model: model)
        scene.window.scale = CGFloat(scale)
        scene.canvas.addSubview(host)
        host.place(in: scene.canvas.bounds)
        host.setFrameSize(CGSize(width: width, height: P.height))
        host.layoutSubtreeIfNeeded()
        let image = try scene.screenshot(host, pixelsPerPoint: scale)
        let list = host.bounds.height - P.footerPadding - Metrics.Dialog.buttonHeight - P.footerTop
        let label = Fonts.fieldLabel, labelHeight = (label.ascender - label.descender + label.leading).rounded(.up)
        let top = P.header + Metrics.border + P.contentPadding + labelHeight + P.fieldSpacing + P.fieldHeight + P.footerTop
        try #require(top < list)
        let left = P.listHorizontalPadding + P.rowLeading + P.rowIcon + P.rowIconGap
        let right = width - P.listHorizontalPadding - P.rowTrailing - P.rowArrow
        return projects.indices.map { index in
            let row = top + P.rowSpacing + CGFloat(index) * (P.rowHeight + P.rowSpacing)
            let area = CGRect(x: left, y: row + P.rowHeight / 2 + 3, width: right - left, height: 18)
            return Subtitle(image: image, area: area.applying(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))), scale: scale)
        }
    }

    @Test(arguments: [Metrics.WorkspacePanel.width, Metrics.WorkspacePanel.wideWidth], [1, 2])
    func `whatever comes before it, the number of terminals shows whole in its row`(width: CGFloat, scale: Int) throws {
        defer { disk.cleanUp() }
        func same(_ a: [ColorValue], _ b: [ColorValue]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { $0.isClose($1) } }
        func project(_ folder: String, _ branch: String) -> Workspace {
            var workspace = makeProject(folder)
            workspace.usesGit = true
            workspace.branch = branch
            return workspace
        }
        let long = String(repeating: "nome-comprido/", count: 6)

        // The first one is selected, and has other colors.
        let rows = try subtitles([
            project("/a/first", "main"), project("/a/short", "x"), project("/a/common", "feature/PROJ-123-nova-tela-de-pedidos"),
            project("/a/long", long), project("/a/lost", "main"), project("/a/empty", "main"),
        ], width: width, scale: scale, badge: .volumeMissing)
        let count = try rows[1].end("12 terminais")
        for index in 2...4 { #expect(same(try rows[index].end("12 terminais"), count), "\(index)") }
        // What takes the place of the branch is said whole too.
        #expect(same(try rows[4].start("Disco desconectado"), try rows[5].start("Disco desconectado")))

        // Filtering shows the path.
        let filtered = try subtitles([
            project("/a/first", "main"), project("/a/b", "main"), project("/a/" + long + "app", "main"), project("/a/last", "main"),
        ], width: width, scale: scale, query: "a")
        #expect(same(try filtered[2].end("12 terminais"), try filtered[1].end("12 terminais")))
    }

    @Test(arguments: [Metrics.minWindow, Metrics.window], ["projeto-", "W", "um nome "])
    func `a long name does not hide what a notice or a dialog says after it`(window: CGSize, part: String) throws {
        defer { disk.cleanUp() }
        let name = String(String(repeating: part, count: 80).prefix(80)), scene = Scene()
        scene.window.setContentSize(window)
        for (notice, ending) in [
            (CanvasNotice.alreadyOpen(name), " já está aberto."), (.otherLayoutNotSaved(makeProject("/a/" + name)), " neste Mac."),
        ] {
            scene.canvas.show(notice: notice)
            scene.window.layoutIfNeeded()
            let view = try #require(scene.canvas.notice)
            #expect(view.text.naturalWidth <= view.text.frame.width && view.text.text.hasSuffix(ending))
        }
        let content = FolderProblem.volumeMissing.dialog(project: name, folder: "/Volumes/a/" + name, home: "/")
        let dialog = DialogView(content, theme: .light, onCancel: {}, onConfirm: {})
        dialog.frame = CGRect(origin: .zero, size: window)
        dialog.layout()
        let whole = (dialog.text.text as NSString).boundingRect(
            with: CGSize(width: dialog.text.frame.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
            attributes: [.font: dialog.text.font]
        )
        #expect(whole.height.rounded(.up) <= dialog.text.frame.height)
    }

    // MARK: S7 · Folder problem badges in panel and menu disabled during dialog

    @Test func `panel distinguishes moved, unavailable, disconnected volume, and denied folders, and menu disables during dialog`() async throws {
        defer { disk.cleanUp() }
        let active = makeProject(try disk.folder("app-pedidos"))
        let moved = makeProject(disk.base + "/site-pessoal")
        let slow = makeProject(try disk.folder("lento"))
        let volume = makeProject("/Volumes/nexo-teste-ausente/biblioteca")
        let closed = makeProject(try disk.folder("Fechada/fechado"))
        disk.answer(slow.folder, .notResponding)
        try disk.close(disk.base + "/Fechada")

        let scene = makeScene(projects: [active, moved, slow, volume, closed])
        await scene.controller.start()
        scene.window.switchProject(nil)

        let panel = try #require(scene.canvas.workspacePanel)
        #expect(await waitUntil {
            panel.model.folderBadges[moved.id] == .moved
                && panel.model.folderBadges[slow.id] == .notResponding
                && panel.model.folderBadges[volume.id] == .volumeMissing
                && panel.model.folderBadges[closed.id] == .denied
        })
        #expect(panel.model.subtitle(of: moved) == "Pasta movida")
        #expect(panel.model.subtitle(of: slow) == "Pasta indisponível")
        #expect(panel.model.subtitle(of: volume) == "Disco desconectado")
        #expect(panel.model.subtitle(of: closed) == "Sem acesso")
        scene.esc()

        // Menu items disable while a dialog is open.
        let menu = try #require(NexoApp.menu().item(withTitle: "Projeto")?.submenu)
        let openItem = try #require(menu.item(withTitle: "Abrir pasta…"))
        let switchItem = try #require(menu.item(withTitle: "Trocar de projeto…"))
        #expect(scene.window.validateMenuItem(openItem) && scene.window.validateMenuItem(switchItem))

        await scene.controller.enter(moved.id)
        try #require(scene.canvas.dialog != nil)
        #expect(!scene.window.validateMenuItem(openItem) && !scene.window.validateMenuItem(switchItem))
        scene.esc()
        #expect(scene.window.validateMenuItem(openItem) && scene.window.validateMenuItem(switchItem))
    }

    // MARK: S11(b) · Starting with last project missing opens dialog over recentOnly

    @Test func `starting with missing last project shows dialog over recentOnly`() async throws {
        defer { disk.cleanUp() }
        let site = makeProject(disk.base + "/site-pessoal")
        let other = makeProject(try disk.folder("other"))
        let scene = makeScene(projects: [site, other])
        scene.window.setContentSize(Metrics.minWindow)
        await scene.controller.start()

        #expect(scene.canvas.welcomeView?.model.mode == .recentOnly([site, other]))
        #expect(scene.canvas.dialog?.title.text == "Localizar site-pessoal")
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(try #require(scene.canvas.welcomeView?.frame)))

        // Dismissing the dialog leaves recentOnly on screen; choosing another project enters it.
        scene.esc()
        #expect(scene.canvas.dialog == nil && scene.canvas.welcomeView?.model.mode == .recentOnly([site, other]))
        await scene.controller.enter(other.id)
        #expect(scene.canvas.welcomeView == nil && scene.controller.document.id == other.id)
    }

    // MARK: S9 · Green located notice with and without restored terminals

    @Test(arguments: Theme.allCases)
    func `locating a folder shows green notice with Layout restaurado only when terminals are alive`(theme: Theme) async throws {
        defer { disk.cleanUp() }
        let (appFolder, appCommit) = try await disk.repository("app-pedidos")
        let draftFolder = try disk.folder("rascunho")
        let app = makeProject(appFolder, commit: appCommit)
        let draft = makeProject(draftFolder)

        let scene = makeScene(projects: [app, draft], noticeDuration: .milliseconds(250))
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        _ = try await scene.open(at: 100, 100)

        let movedApp = try disk.move(appFolder, to: "app-novo")
        let movedDraft = try disk.move(draftFolder, to: "rascunho-novo")

        // Project with a live terminal -> "Pasta localizada. Layout restaurado."
        scene.picker.answers = [movedApp]
        await scene.controller.locate(app.id)
        let restoredNotice = try #require(scene.canvas.notice)
        #expect(restoredNotice.text.text == "Pasta localizada. Layout restaurado.")
        #expect(restoredNotice.button?.label.text == "Ver pasta")
        #expect(restoredNotice.text.color == Tokens.of(theme).success.ns)
        scene.window.layoutIfNeeded()
        scene.click(try #require(restoredNotice.button))
        #expect(scene.revealedFolders == [movedApp])

        // Project without terminals -> "Pasta localizada." (no "Layout restaurado."), auto-dismisses.
        scene.picker.answers = [movedDraft]
        await scene.controller.locate(draft.id)
        let emptyNotice = try #require(scene.canvas.notice)
        #expect(emptyNotice.text.text == "Pasta localizada.")
        #expect(emptyNotice.button?.label.text == "Ver pasta")
        #expect(await waitUntil { scene.canvas.notice == nil })
    }

    // MARK: Appearance, cursor, and 640×480 fit in both themes

    @Test(arguments: Theme.allCases)
    func `workspace bar, running dot, notices, and cursor behave properly in both themes`(theme: Theme) async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos"))
        let other = makeProject(try disk.folder("site-pessoal"))
        let scene = makeScene(projects: [app, other])
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()

        let tokens = Tokens.of(theme)
        scene.canvas.workspaceBar.hasOtherRunning = true
        scene.window.layoutIfNeeded()
        let bar = scene.canvas.workspaceBar
        #expect(bar.frame == CGRect(x: 88, y: 12, width: 172, height: 38))
        let shot = try scene.screenshot()
        #expect(shot.color(Int(bar.frame.minX) + 6, Int(bar.frame.minY) + 6).isClose(tokens.toolbarBackground))
        let dotRect = scene.canvas.convert(bar.runningDot.bounds, from: bar.runningDot)
        #expect(shot.has(tokens.blue, in: dotRect))

        // Hovering the workspace bar shows the pointing hand cursor; hovering the panel leaves cursor management to the panel.
        scene.window.sendEvent(scene.pointer(.mouseMoved, scene.center(bar)))
        #expect(NSCursor.current == .pointingHand)

        scene.window.switchProject(nil)
        let panel = try #require(scene.canvas.workspacePanel)
        scene.window.layoutIfNeeded()
        NSCursor.iBeam.set()
        scene.window.sendEvent(scene.pointer(.mouseMoved, scene.center(panel)))
        #expect(NSCursor.current == .iBeam)
        scene.esc()

        // New notices fit in the smallest window (640×480) without clipping.
        scene.window.setContentSize(Metrics.minWindow)
        for kind in [
            CanvasNotice.alreadyOpen("app-pedidos"),
            .folderLocated(path: app.folder, restored: true),
            .folderLocated(path: app.folder, restored: false),
        ] {
            scene.canvas.show(notice: kind)
            scene.window.layoutIfNeeded()
            let notice = try #require(scene.canvas.notice)
            #expect(scene.canvas.bounds.contains(notice.frame))
            #expect(notice.text.frame.width >= notice.text.naturalWidth)
        }
    }
}
