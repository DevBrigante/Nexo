import AppKit
import NexoCanvas
@testable import NexoProtocol
import NexoStorage
import NexoTestSupport
@testable import NexoUI
import Testing

/// First launch without a folder, the welcome and recent cards, the `Sem projeto` canvas, and home-folder protection.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct FirstLaunchNoProjectTests {
    private let disk = TestFolder.new("first-launch")

    private func makeFolder(_ name: String) throws -> String {
        let path = disk.appending(path: name, directoryHint: .isDirectory).path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    private func makeProject(_ name: String) throws -> Workspace {
        Workspace(id: UUID(), folder: try makeFolder(name))
    }

    private func makeHome() throws -> String {
        try makeFolder("home-\(UUID().uuidString.prefix(8))")
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: disk) }

    private func draw(_ scene: Scene, _ area: CGRect = CGRect(x: 290, y: 283, width: 540, height: 342)) {
        scene.pickTool()
        scene.mouse(.leftMouseDown, area.minX, area.minY)
        scene.mouse(.leftMouseDragged, area.maxX, area.maxY)
        scene.mouse(.leftMouseUp, area.maxX, area.maxY)
        scene.window.layoutIfNeeded()
    }

    private func askDialog(_ scene: Scene, _ area: CGRect = CGRect(x: 290, y: 283, width: 540, height: 342)) async throws -> OpenTerminalDialog {
        draw(scene, area)
        try #require(await waitUntil { scene.canvas.modal is OpenTerminalDialog })
        scene.window.layoutIfNeeded()
        return try #require(scene.canvas.modal as? OpenTerminalDialog)
    }

    private func pick(_ preset: TerminalPreset, in dialog: OpenTerminalDialog, _ scene: Scene) throws {
        scene.click(dialog.presets.options[try #require(TerminalPreset.allCases.firstIndex(of: preset))])
        scene.window.layoutIfNeeded()
    }

    private func setCommand(_ text: String, in dialog: OpenTerminalDialog) {
        dialog.command.field.stringValue = text
        dialog.command.onChange?(text)
    }

    private func menuItem(_ menuTitle: String, _ itemTitle: String) throws -> NSMenuItem {
        let menu = try #require(NexoApp.menu(connectsTerminals: true, hasNotes: true).item(withTitle: menuTitle)?.submenu)
        return try #require(menu.item(withTitle: itemTitle))
    }

    // MARK: Home folder protection (~)

    @Test func `home folder protection in Sem projeto suggests shell and warns when an agent is chosen`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let scene = Scene(home: home, projects: nil, asksWhatToOpen: true)
        await scene.controller.start()
        scene.esc()
        try #require(scene.canvas.welcomeView == nil)

        draw(scene)
        let dialog = try #require(scene.canvas.modal as? OpenTerminalDialog)
        #expect(dialog.preset == .shell && dialog.name.text == "zsh")
        #expect(!dialog.place.isHidden && dialog.place.text == "~")
        #expect(dialog.homeWarning.isHidden && !dialog.warnsAboutHome)

        // Selecting any agent shows the warning and announces it to VoiceOver.
        for agent in [TerminalPreset.claudeCode, .codex, .antigravity, .openCode] {
            try pick(agent, in: dialog, scene)
            #expect(!dialog.homeWarning.isHidden && dialog.warnsAboutHome)
            #expect(HomeWarningView.text == "O agente terá acesso à sua pasta pessoal (~).")
        }
        #expect(scene.announcements.contains(HomeWarningView.text))

        // Switching back to shell hides the warning.
        try pick(.shell, in: dialog, scene)
        #expect(dialog.homeWarning.isHidden && !dialog.warnsAboutHome)

        // Custom commands invoking an agent via absolute path, env, or npx also trigger the home warning.
        for command in ["/usr/local/bin/claude", "env claude", "npx @openai/codex"] {
            setCommand(command, in: dialog)
            #expect(!dialog.homeWarning.isHidden && dialog.warnsAboutHome, "\(command)")
        }
        setCommand("ls -la", in: dialog)
        #expect(dialog.homeWarning.isHidden && !dialog.warnsAboutHome)
        scene.esc()
    }

    @Test func `always-open skips the card in home only for shell, never for an agent, even when home is opened as a project`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let otherFolder = try makeFolder("app-pedidos")
        let other = Workspace(id: UUID(), folder: otherFolder)
        let homeProject = Workspace(id: UUID(), folder: home)
        let base = TestFolder.new("preset-home")

        // Create Scene before writing the preset so workspaces.json is written with `other`.
        let scene = Scene(base: base, home: home, projects: [other], asksWhatToOpen: true)
        let presetFile = TerminalPresetFile(base: base)
        try #require(presetFile.write(.claudeCode))
        await scene.controller.start()
        try #require(scene.controller.document.id == other.id)

        // 1. In Sem projeto with saved preset = .claudeCode: must STILL ask, starting on shell.
        await scene.controller.enter(firstProject)
        try #require(scene.controller.document.id == firstProject)
        let inNoProject = try await askDialog(scene)
        #expect(inNoProject.preset == .shell && !inNoProject.always.isOn && inNoProject.homeWarning.isHidden)
        scene.click(inNoProject.confirmButton)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        // Choosing shell without turning the switch on keeps .claudeCode saved for other projects.
        #expect(presetFile.read() == .claudeCode && scene.controller.opener.preset == .claudeCode)

        // 2. Opening ~ explicitly as a folder project: must ALSO ask, never open an agent automatically.
        scene.picker.answers = [homeProject.folder]
        await scene.controller.chooseFolder()
        let resolvedHome = FolderIdentity.withoutLinks(home)
        let openedHome = try #require(
            scene.controller.list.workspace(at: resolvedHome) ?? scene.controller.list.workspace(at: home)
        )
        #expect(openedHome.id != firstProject && scene.controller.document.id == openedHome.id)
        let inHomeProject = try await askDialog(scene)
        #expect(inHomeProject.preset == .shell && !inHomeProject.always.isOn && !inHomeProject.place.isHidden)
        try pick(.codex, in: inHomeProject, scene)
        #expect(!inHomeProject.homeWarning.isHidden && inHomeProject.warnsAboutHome)
        scene.esc()

        // 3. In a non-home project, saved .claudeCode opens directly without asking.
        await scene.controller.enter(other.id)
        try #require(scene.controller.document.id == other.id)
        draw(scene)
        try #require(await waitUntil { scene.canvas.preview == nil })
        #expect(scene.canvas.modal == nil)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })

        // 4. With saved preset = .shell, Sem projeto opens shell directly without asking.
        let shellBase = TestFolder.new("preset-shell")
        let shellScene = Scene(base: shellBase, home: home, projects: nil, asksWhatToOpen: true)
        try #require(TerminalPresetFile(base: shellBase).write(.shell))
        await shellScene.controller.start()
        shellScene.esc()
        try #require(shellScene.controller.document.id == firstProject)
        draw(shellScene)
        #expect(shellScene.canvas.modal == nil && shellScene.canvas.preview == nil)
        try #require(await waitUntil { shellScene.canvas.frameViews.count == 1 })
    }

    @Test func `a symlink leading to the home folder is protected both with and without a saved preset`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let link = disk.appending(path: "link-to-home").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: home)
        let linkProject = Workspace(id: UUID(), folder: link)

        // 1. With saved preset = .claudeCode: must ask and suggest shell.
        let withPresetBase = TestFolder.new("preset-link")
        let withPreset = Scene(base: withPresetBase, home: home, projects: [linkProject], asksWhatToOpen: true)
        try #require(TerminalPresetFile(base: withPresetBase).write(.claudeCode))
        await withPreset.controller.start()
        try #require(withPreset.controller.document.id == linkProject.id)
        let presetDialog = try await askDialog(withPreset)
        #expect(presetDialog.preset == .shell && !presetDialog.place.isHidden && presetDialog.homeWarning.isHidden)
        try pick(.claudeCode, in: presetDialog, withPreset)
        #expect(!presetDialog.homeWarning.isHidden && presetDialog.warnsAboutHome)
        withPreset.esc()

        // 2. Without any saved preset: direct path to the card still resolves the symlink before opening.
        let noPreset = Scene(home: home, projects: [linkProject], asksWhatToOpen: true)
        await noPreset.controller.start()
        try #require(noPreset.controller.document.id == linkProject.id)
        let directDialog = try await askDialog(noPreset)
        #expect(directDialog.preset == .shell && !directDialog.place.isHidden && directDialog.homeWarning.isHidden)
        try pick(.codex, in: directDialog, noPreset)
        #expect(!directDialog.homeWarning.isHidden && directDialog.warnsAboutHome)
        noPreset.esc()
    }

    @Test func `direct ancestors of the home folder are protected while siblings and subfolders are not`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let sibling = try makeFolder("home-sibling")
        let prefixSibling = try makeFolder((home as NSString).lastPathComponent + "-other")
        let subfolder = try makeFolder((home as NSString).lastPathComponent + "/subproject")
        let ancestor = Workspace(id: UUID(), folder: disk.path)
        let base = TestFolder.new("preset-ancestor")
        let scene = Scene(base: base, home: home, projects: [ancestor], asksWhatToOpen: true)
        try #require(TerminalPresetFile(base: base).write(.claudeCode))
        await scene.controller.start()
        try #require(scene.controller.document.id == ancestor.id)

        #expect(scene.controller.opener.isHome(home))
        #expect(scene.controller.opener.isHome(disk.path))
        #expect(scene.controller.opener.isHome("/"))
        #expect(!scene.controller.opener.isHome(sibling))
        #expect(!scene.controller.opener.isHome(prefixSibling))
        #expect(!scene.controller.opener.isHome(subfolder))

        let dialog = try await askDialog(scene)
        #expect(dialog.preset == .shell && !dialog.place.isHidden)
        scene.esc()
    }

    @Test func `legacy list starting with home separates Sem projeto and remembers switching to another project on reopen`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let projectA = try makeProject("projeto-a")
        let base = TestFolder.new("legacy-list")
        let scene = Scene(base: base, home: home, projects: [Workspace(id: firstProject, folder: home), projectA])
        await scene.controller.start()

        // First launch adopts the legacy home entry as Sem projeto and keeps projectA in the list.
        #expect(scene.controller.document.id == firstProject && scene.canvas.welcomeView == nil)
        #expect(scene.controller.list.workspaces.map(\.id) == [projectA.id])

        // Entering projectA and reopening returns to projectA rather than reverting to Sem projeto.
        await scene.controller.enter(projectA.id)
        try #require(scene.controller.document.id == projectA.id)
        let reopened = await scene.reopen()
        #expect(reopened.controller.document.id == projectA.id && reopened.canvas.welcomeView == nil)
    }

    // MARK: First launch, non-effective vs effective dismissal, and unreadable/newer list

    @Test func `firstLaunch stays across non-effective actions and reopens until an effective action dismisses it`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let scene = Scene(home: home, projects: nil, elementTypes: [NoteFrameView.type])
        await scene.controller.start()

        let welcome = try #require(scene.canvas.welcomeView)
        #expect(welcome.model.mode == .firstLaunch)
        #expect(welcome.accessibilityLabel() == "Boas-vindas ao Nexo")
        #expect(welcome.model.closeTitle == "Dispensar boas-vindas")
        #expect(!scene.canvas.workspaceStrip.isHidden && !scene.canvas.toolbar.isHidden && !scene.canvas.createButton.isHidden)
        #expect(scene.canvas.worktreeBar.isHidden && scene.canvas.emptyCanvasView.isHidden)

        // Non-effective 1: cancelling folder picker.
        scene.picker.answers = [nil]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)

        // Non-effective 2: choosing a folder that fails to open (missing path).
        scene.picker.answers = [disk.appending(path: "does-not-exist").path]
        await scene.controller.chooseFolder()
        if scene.canvas.dialog != nil { scene.esc() }
        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)

        // Non-effective 3: opening and closing Search, Map, and project list without switching.
        try #require(scene.controller.openSearchPanel())
        scene.esc()
        #expect(scene.canvas.searchPanel == nil && scene.canvas.welcomeView?.model.mode == .firstLaunch)

        scene.controller.openMapPanel()
        try #require(scene.canvas.mapPanel != nil)
        scene.esc()
        #expect(scene.canvas.mapPanel == nil && scene.canvas.welcomeView?.model.mode == .firstLaunch)

        try #require(scene.controller.openPanel())
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil && scene.canvas.welcomeView?.model.mode == .firstLaunch)

        // Selecting Sem projeto again without switching projects also does not dismiss firstLaunch.
        await scene.controller.enter(firstProject)
        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        #expect(!NoProjectFile(base: scene.base).read().isWelcomeSeen)

        // Non-effective 4: panning and zooming on the empty canvas.
        scene.scroll(40, 20, at: CGPoint(x: 150, y: 150))
        scene.pinch(to: 1.2, at: CGPoint(x: 150, y: 150))
        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        #expect(!NoProjectFile(base: scene.base).read().isWelcomeSeen)

        // Reopening before any effective action shows firstLaunch again.
        let second = await scene.reopen()
        #expect(second.canvas.welcomeView?.model.mode == .firstLaunch)

        // Esc with nothing over it dismisses welcome, announces, focuses +, and shows the empty Sem projeto state.
        second.esc()
        #expect(second.canvas.welcomeView == nil)
        #expect(second.announcements.contains("Canvas sem projeto"))
        #expect(second.canvas.focusedControl === second.canvas.createButton)
        #expect(!second.canvas.emptyCanvasView.isHidden && !second.canvas.emptyCanvasView.hasProject)
        #expect(second.canvas.emptyCanvasView.title.text == "Sem projeto")
        #expect(!second.canvas.emptyCanvasView.openFolderButton.isHidden)
        #expect(NoProjectFile(base: second.base).read() == NoProjectFile.State(isWelcomeSeen: true, isLastOpen: true))

        // Reopening after dismissal returns directly to Sem projeto without welcome.
        let third = await second.reopen()
        #expect(third.canvas.welcomeView == nil && !third.canvas.emptyCanvasView.isHidden)

        // Creating >= 1 local note hides the empty state and persists across reopen.
        try #require(await waitUntil { !third.controller.notes.isReading })
        third.canvas.onDrawArea?(NoteFrameView.element, CGRect(x: 200, y: 200, width: 320, height: 240), false)
        #expect(third.canvas.emptyCanvasView.isHidden)
        let fourth = await third.reopen()
        #expect(fourth.canvas.welcomeView == nil && fourth.canvas.emptyCanvasView.isHidden)
        #expect(fourth.canvas.elementViews.count == 1)
    }

    @Test func `starting creation from + dismisses firstLaunch and persists seen state`() async throws {
        defer { cleanUp() }
        let scene = Scene(home: try makeHome(), projects: nil, elementTypes: [NoteFrameView.type])
        await scene.controller.start()
        try #require(scene.canvas.welcomeView?.model.mode == .firstLaunch)

        // Opening the + menu does not dismiss yet; Esc closes only the + menu.
        scene.click(scene.canvas.createButton)
        let menu = try #require(scene.canvas.createMenu)
        #expect(menu.items.map(\.choice) == [.terminal, .element(NoteFrameView.element), .wire])
        #expect(menu.item(.worktree) == nil)
        scene.esc()
        #expect(scene.canvas.createMenu == nil && scene.canvas.welcomeView?.model.mode == .firstLaunch)

        // Picking Terminal from + dismisses welcome and marks it as seen.
        scene.pickTool()
        #expect(scene.canvas.welcomeView == nil)
        #expect(NoProjectFile(base: scene.base).read() == NoProjectFile.State(isWelcomeSeen: true, isLastOpen: true))
    }

    @Test func `unreadable and newer-version workspace lists never show Bem-vindo ao Nexo`() async throws {
        defer { cleanUp() }
        // 1. Unreadable list (permission 000).
        let unreadableBase = TestFolder.new("unreadable-list")
        try FileManager.default.createDirectory(at: unreadableBase, withIntermediateDirectories: true)
        try DataStore(base: unreadableBase, appVersion: DataStore.initialAppVersion).openWindow().close()
        let listURL = unreadableBase.appending(path: "workspaces.json")
        try Data(#"{"version":1,"workspaces":[]}"#.utf8).write(to: listURL)
        try #require(chmod(listURL.path, 0) == 0)
        defer { _ = chmod(listURL.path, 0o600) }
        let unreadableScene = Scene(base: unreadableBase, home: try makeHome())
        await unreadableScene.controller.start()
        #expect(unreadableScene.canvas.welcomeView == nil)
        #expect(unreadableScene.canvas.notice?.notice == .listNotSaved)

        // 2. Newer version list.
        let newerBase = TestFolder.new("newer-list")
        try FileManager.default.createDirectory(at: newerBase, withIntermediateDirectories: true)
        try DataStore(base: newerBase, appVersion: DataStore.initialAppVersion).openWindow().close()
        try Data(#"{"version":99,"workspaces":[]}"#.utf8).write(to: newerBase.appending(path: "workspaces.json"))
        let newerScene = Scene(base: newerBase, home: try makeHome())
        await newerScene.controller.start()
        #expect(newerScene.canvas.welcomeView == nil)
        #expect(newerScene.canvas.notice?.notice == .newerList)
    }

    // MARK: Top strip, list, sidebar, menus, search, map, and terminals without project

    @Test func `Sem projeto stays fixed in list and sidebar without menu, hides from strip with 5+ projects, and speaks background running`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let projects = try ["alfa", "beta", "gama", "delta", "epsilon"].map(makeProject)
        let scene = Scene(home: home, projects: projects)
        await scene.controller.start()

        // With 5 projects and a folder project open, Sem projeto is not in the top strip.
        #expect(!scene.canvas.workspaceStrip.tabs.map(\.name.text).contains("Sem projeto"))

        // Enter Sem projeto: it appears at the end of the top strip, and worktree bar is hidden.
        await scene.controller.enter(firstProject)
        #expect(scene.canvas.workspaceStrip.tabs.last?.name.text == "Sem projeto")
        #expect(scene.canvas.workspaceStrip.openTab?.id == firstProject)
        #expect(scene.canvas.worktreeBar.isHidden)

        // Open a terminal with a foreground program in Sem projeto, then switch back to alfa.
        let frameView = try await scene.open(at: 200, 200)
        scene.service.shells[0].inForeground = .program(name: "python3", agent: nil)
        scene.service.shells[0].emit("ready")
        try #require(await waitUntil { frameView.state.program == "python3" })
        // Footer and enlarged terminal never show a branch, even if the shell reports one after cd.
        var withBranch = frameView.state
        withBranch.branch = "main"
        frameView.update(withBranch)
        #expect(frameView.branch.text.isEmpty)
        scene.click(frameView.enlargeButton)
        #expect(scene.canvas.enlarged === frameView && scene.canvas.enlargedLabel == nil)
        scene.click(scene.canvas.exitButton)

        await scene.controller.enter(projects[0].id)
        try #require(scene.controller.openPanel())
        let panel = try #require(scene.canvas.workspacePanel)
        // Sem projeto stays accessible even under a filter with zero matches, has no project menu, and announces background running.
        panel.model.query = "zzz-sem-resultado"
        #expect(panel.model.results.isEmpty)
        #expect(panel.model.navigableItems.last == .project(firstProject))
        panel.model.moveSelection(delta: 1)
        #expect(panel.model.selectedID == firstProject)
        #expect(!panel.model.focusOrder.contains(.options))
        #expect(panel.model.spokenNoProject == "Sem projeto, 1 terminal, em execução em segundo plano")
        scene.esc()

        // Sidebar keeps Sem projeto fixed too, without a context menu.
        scene.controller.openSidebar()
        let sidebar = try #require(scene.canvas.sidebar)
        #expect(sidebar.model.navigableItems.last == .project(firstProject))
        #expect(sidebar.model.spokenNoProject == "Sem projeto, 1 terminal, em execução em segundo plano")
        scene.controller.closeSidebar()
    }

    @Test func `Mac menu, Search, and Map respect Sem projeto without scanning home`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        try "secret".write(toFile: home + "/pessoal.txt", atomically: true, encoding: .utf8)
        let scene = Scene(home: home, projects: nil, elementTypes: [NoteFrameView.type, MarkdownFrameView.type])
        await scene.controller.start()
        scene.esc()

        // Mac menus: Projeto > Worktrees… disabled; Novo projeto…, Abrir pasta…, Trocar de projeto…, Abrir Markdown… active.
        scene.window.onOpenMarkdown = { [weak controller = scene.controller] in controller?.files.askFile() }
        #expect(!scene.window.validateMenuItem(try menuItem("Projeto", "Worktrees…")))
        #expect(scene.window.validateMenuItem(try menuItem("Projeto", "Novo projeto…")))
        #expect(scene.window.validateMenuItem(try menuItem("Projeto", "Abrir pasta…")))
        #expect(scene.window.validateMenuItem(try menuItem("Projeto", "Trocar de projeto…")))
        #expect(scene.window.validateMenuItem(try menuItem("Nota", "Abrir Markdown…")))

        // Add a terminal and a local note, then verify Search has nil fileScope (never scans ~) and finds local items only.
        _ = try await scene.open(at: 200, 200)
        try #require(await waitUntil { !scene.controller.notes.isReading })
        scene.canvas.onDrawArea?(NoteFrameView.element, CGRect(x: 560, y: 200, width: 300, height: 220), false)
        try #require(scene.controller.openSearchPanel())
        let search = try #require(scene.canvas.searchPanel)
        #expect(search.model.fileScope == nil)
        search.model.query = "pessoal"
        #expect(!search.model.isLoadingFiles && search.model.results.isEmpty)
        search.model.query = "zsh"
        #expect(search.model.results.count == 1)
        scene.esc()

        // Map works without a worktrees section.
        scene.controller.openMapPanel()
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.branchContent == .noProject)
        scene.esc()
    }

    // MARK: Keyboard, VoiceOver, and 640 x 480 geometry

    @Test func `non-modal Tab order and 640x480 card placement match the design for firstLaunch and recentOnly`() async throws {
        defer { cleanUp() }
        let home = try makeHome()
        let scene = Scene(home: home, projects: nil)
        await scene.controller.start()

        let welcome = try #require(scene.canvas.welcomeView)
        #expect(scene.window.firstResponder === welcome)
        #expect(welcome.model.focus == .open)

        // Tab past .open leaves the card to the rail controls, then wraps back to .close -> .start -> .open.
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === scene.canvas && scene.canvas.focusedControl === scene.canvas.createButton)
        var safety = 0
        while scene.window.firstResponder !== welcome && safety < 20 {
            scene.key("\t", code: 48)
            safety += 1
        }
        #expect(scene.window.firstResponder === welcome && welcome.model.focus == .close)
        scene.key("\t", code: 48)
        #expect(welcome.model.focus == .start)
        scene.key("\t", code: 48)
        #expect(welcome.model.focus == .open)

        // 640 x 480 geometry: width 464 starting at x = 88, clear of Mac buttons (78) and floating + (18..74).
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(welcome.frame.origin.x == 88 && welcome.frame.width == 464)
        #expect(welcome.frame.minX > scene.canvas.createButton.frame.maxX)
        #expect(welcome.frame.minY >= 48 && scene.canvas.bounds.contains(welcome.frame))

        // Same 640 x 480 geometry and non-modal Tab order for recentOnly with >3 projects (scrolling list).
        let recents = try ["a", "b", "c", "d", "e"].map(makeProject)
        let recentCard = WelcomeHostView(model: WelcomeModel(
            mode: .recentOnly(recents), theme: .light, home: home, onOpenFolder: {}, onSelectProject: { _ in }
        ))
        scene.canvas.show(welcome: recentCard)
        scene.window.layoutIfNeeded()
        #expect(recentCard.accessibilityLabel() == "Retomar um projeto")
        #expect(recentCard.model.closeTitle == "Dispensar")
        #expect(recentCard.model.focus == .list && recentCard.model.selectedID == recents[0].id)
        for expected in [WelcomeModel.Focus.close, .start, .open] {
            scene.key("\t", code: 48)
            #expect(recentCard.model.focus == expected)
        }
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === scene.canvas && scene.canvas.focusedControl === scene.canvas.createButton)
        #expect(recentCard.frame.origin.x == 88 && recentCard.frame.width == 464)
        #expect(recentCard.frame.minX > scene.canvas.createButton.frame.maxX)
        #expect(recentCard.frame.minY >= 48 && scene.canvas.bounds.contains(recentCard.frame))
    }
}
