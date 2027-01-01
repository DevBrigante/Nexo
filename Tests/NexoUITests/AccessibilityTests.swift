import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import SwiftUI
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct VoiceOverAccessibilityTests {
    @Test func `notice board announces errors with high priority and avoids duplicates`() {
        let scene = Scene()
        let announce: @MainActor (String) -> Void = scene.controller.environment.announce
        let announceError: @MainActor (String) -> Void = scene.controller.environment.announceError
        announce("teste")
        announceError("erro")
        #expect(scene.announced.count == 2)
        #expect(scene.announced[0].text == "teste" && scene.announced[0].priority == .medium)
        #expect(scene.announced[1].text == "erro" && scene.announced[1].priority == .high)

        let board = NoticeBoard(canvasView: scene.canvas, environment: { scene.controller.environment })

        board.notify(.layoutNotSaved)
        #expect(scene.announced.count == 3)
        #expect(scene.announced.last?.text == CanvasNotice.layoutNotSaved.text)
        #expect(scene.announced.last?.priority == .high)

        // Repeating the notice already on top must not announce twice.
        board.notify(.layoutNotSaved)
        #expect(scene.announced.count == 3)

        // Non-error notices announce with medium priority, and temporary notices announce once.
        board.notifyForAMoment(.alreadyOpen("app-pedidos"))
        #expect(scene.announced.count == 4)
        #expect(scene.announced.last?.text == CanvasNotice.alreadyOpen("app-pedidos").text)
        #expect(scene.announced.last?.priority == .medium)

        // Layout messages announce once as before.
        board.dismissTemporary()
        board.dismiss(.layoutNotSaved)
        board.tell(.resizeCancelled)
        #expect(scene.announced.count == 5)
        #expect(scene.announced.last?.text == LayoutMessage.resizeCancelled.text)
        #expect(scene.announced.last?.priority == .medium)
    }

    @Test func `terminal frame is a selected group and screen label follows program without content`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)
        let shell = try #require(scene.service.shells.first)

        #expect(frameView.isAccessibilityElement())
        #expect(frameView.accessibilityRole() == .group)
        #expect(frameView.accessibilityLabel() == "zsh, ~")
        #expect(frameView.surface.screen.accessibilityLabel() == "zsh, ~")
        #expect(!frameView.isAccessibilitySelected())

        // Selecting updates the accessibility selected state.
        frameView.isSelected = true
        #expect(frameView.isAccessibilitySelected())
        frameView.isSelected = false
        #expect(!frameView.isAccessibilitySelected())

        // Terminal output must never enter labels or announcements.
        let line = "saida-do-terminal-123"
        shell.emit(line)
        try #require(await waitUntil { frameView.text.contains(line) })
        #expect(frameView.accessibilityLabel()?.contains(line) == false)
        #expect(frameView.surface.screen.accessibilityLabel()?.contains(line) == false)
        #expect(!scene.announcements.contains { $0.contains(line) })

        // Program changes update both frame and screen labels.
        var updated = frameView.state
        updated.agent = .claudeCode
        frameView.update(updated)
        #expect(frameView.accessibilityLabel() == "Claude Code, ~")
        #expect(frameView.surface.screen.accessibilityLabel() == "Claude Code, ~")

        updated.agent = nil
        frameView.update(updated)
        #expect(frameView.accessibilityLabel() == "zsh, ~")
        #expect(frameView.surface.screen.accessibilityLabel() == "zsh, ~")
    }

    @Test func `canvas isolates panels, bars, notice, and opening card, and frame buttons refuse covered presses`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)

        let opening = OpeningHostView(model: OpeningModel(projectName: "app-pedidos", theme: .light, onCancel: {}))
        scene.canvas.show(opening: opening)
        let children = scene.canvas.accessibilityChildren()
        #expect(children?.count == 1)
        #expect(children?.first as? OpeningHostView === opening)
        scene.canvas.show(opening: nil)
        #expect((scene.canvas.accessibilityChildren()?.count ?? 0) > 1)

        // With workspace panel open, accessibility children keep only panel, clickable bars, and visible notice.
        scene.controller.openPanel()
        let wsPanel = try #require(scene.canvas.workspacePanel)
        let wsChildren = (scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        let bars = [
            scene.canvas.workspaceStrip, scene.canvas.worktreeBar, scene.canvas.spacesButton, scene.canvas.searchButton,
        ] as [NSView]
        #expect(wsChildren == [wsPanel] + bars)

        scene.canvas.show(notice: .reconnecting)
        let notice = try #require(scene.canvas.notice)
        let wsChildrenWithNotice = (scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        #expect(wsChildrenWithNotice == [wsPanel] + bars + [notice])

        // Frame buttons refuse accessibility presses while covered by the panel.
        #expect(!frameView.enlargeButton.accessibilityPerformPress())
        #expect(scene.canvas.enlarged == nil)
        #expect(!frameView.closeButton.accessibilityPerformPress())
        #expect(scene.canvas.frameViews == [frameView])

        // Same for the worktree panel.
        scene.controller.openWorktreePanel()
        let wtPanel = try #require(scene.canvas.worktreePanel)
        let wtChildren = (scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        #expect(wtChildren == [wtPanel] + bars + [notice])
        #expect(!frameView.enlargeButton.accessibilityPerformPress())
        #expect(!frameView.closeButton.accessibilityPerformPress())
        #expect(scene.canvas.enlarged == nil && scene.canvas.frameViews == [frameView])

        // Search panel is a modal card over everything: only searchPanel is exposed and frame buttons refuse presses.
        scene.controller.openSearchPanel()
        let searchPanel = try #require(scene.canvas.searchPanel)
        let searchChildren = (scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        #expect(searchChildren == [searchPanel])
        #expect(!frameView.enlargeButton.accessibilityPerformPress())
        #expect(!frameView.closeButton.accessibilityPerformPress())
        #expect(scene.canvas.enlarged == nil && scene.canvas.frameViews == [frameView])

        // Map panel exposes only panel, clickable bars, and visible notice, and updates mapButton expanded state.
        #expect(!scene.canvas.toolbar.mapButton.isAccessibilityExpanded())
        scene.controller.openMapPanel()
        let mapPanel = try #require(scene.canvas.mapPanel)
        #expect(scene.canvas.toolbar.mapButton.isAccessibilityExpanded())
        let mapChildren = (scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        #expect(mapChildren == [mapPanel] + bars + [
            scene.canvas.zoomControls, scene.canvas.toolbar, scene.canvas.createButton, notice,
        ])
        scene.controller.closeMapPanel()
        #expect(!scene.canvas.toolbar.mapButton.isAccessibilityExpanded())

        // Worktree form, branch list and local files isolate VoiceOver to the modal card alone.
        let form = WorktreeFormView(theme: .light, clipboard: FakeClipboard()) { _ in }
        scene.canvas.show(notice: .reconnecting)
        scene.canvas.show(dialog: form)
        let formChildren = (scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        #expect(formChildren == [form])

        let branchList = BranchListView(theme: .light) { _ in }
        scene.canvas.show(dialog: branchList)
        let branchChildren = (scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        #expect(branchChildren == [branchList])

        let localFiles = LocalFilesView(theme: .light) { _ in }
        scene.canvas.show(dialog: localFiles)
        #expect((scene.canvas.accessibilityChildren() ?? []).compactMap { $0 as? NSView } == [localFiles])
        scene.canvas.show(dialog: nil)
        scene.canvas.show(notice: nil)

        // Also refused while covered by a sheet.
        scene.controller.closeWorktreePanel()
        scene.canvas.show(notice: nil)
        scene.window.folderPanel = NSWindow()
        #expect(!frameView.enlargeButton.accessibilityPerformPress())
        #expect(!frameView.closeButton.accessibilityPerformPress())
        scene.window.folderPanel = nil

        // Uncovered, both buttons accept accessibility presses again.
        #expect(frameView.enlargeButton.accessibilityPerformPress())
        #expect(scene.canvas.enlarged === frameView)
        #expect(frameView.enlargeButton.accessibilityPerformPress())
        #expect(scene.canvas.enlarged == nil)
        #expect(frameView.closeButton.accessibilityPerformPress())
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
    }

    @Test func `area view separates active from highlight, excludes title label only, and labels preparing areas`() async throws {
        let rect = CGRect(x: 100, y: 120, width: 500, height: 300)
        let activeEmpty = AreaView(
            AreaDisplay(
                id: UUID(), title: "feat/exportar", isDetached: false, folder: "~/wt/exportar",
                areaFrame: rect, isEmpty: true, isHighlighted: true, isActive: true
            ),
            theme: .light, showsEmptyContent: true
        )
        #expect(activeEmpty.isAccessibilityElement())
        #expect(activeEmpty.accessibilityRole() == .group)
        #expect(!activeEmpty.titleLabel.isAccessibilityElement())
        #expect(activeEmpty.pathLabel.isAccessibilityElement())
        #expect(activeEmpty.accessibilityLabel() == "feat/exportar, área ativa, vazia")

        // Visual highlight during drawing does not mark an inactive area as active for VoiceOver.
        activeEmpty.update(AreaDisplay(
            id: activeEmpty.areaID, title: "feat/exportar", isDetached: false, folder: "~/wt/exportar",
            areaFrame: rect, isEmpty: true, isHighlighted: true, isActive: false
        ))
        #expect(activeEmpty.isHighlighted && !activeEmpty.isActive)
        #expect(activeEmpty.accessibilityLabel() == "feat/exportar, vazia")

        activeEmpty.update(AreaDisplay(
            id: activeEmpty.areaID, title: "0a0a0a0", isDetached: true, folder: "~/wt/exportar",
            areaFrame: rect, isEmpty: false, isHighlighted: false, isActive: false
        ))
        #expect(activeEmpty.accessibilityLabel() == "0a0a0a0, HEAD destacado")

        // Preparing area announces its on-screen status text.
        activeEmpty.update(AreaDisplay(
            id: activeEmpty.areaID, title: "feat/nova", isDetached: false, folder: "~/wt/nova",
            areaFrame: rect, isEmpty: true, isHighlighted: true, isActive: true, origin: "main", isPreparing: true
        ))
        #expect(activeEmpty.accessibilityLabel() == "Preparando feat/nova…, área ativa")
        activeEmpty.update(AreaDisplay(
            id: activeEmpty.areaID, title: "feat/nova", isDetached: false, folder: "~/wt/nova",
            areaFrame: rect, isEmpty: true, isHighlighted: false, isActive: false, origin: "main", isPreparing: true
        ))
        #expect(activeEmpty.accessibilityLabel() == "Preparando feat/nova…")

        // End-to-end: starting a stroke over an inactive area highlights it without calling it active.
        let commit = String(repeating: "0a", count: 20)
        let main = Worktree(path: Scene.home, branch: "main", commit: commit, isMain: true, isCurrent: true)
        let other = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: commit)
        let service = TestService(
            inspectFolder: { folder, _ in .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil)) },
            readWorktrees: { _ in .repository([main, other], .complete) }
        )
        let scene = Scene(service: service)
        await scene.controller.start()
        let project = try #require(scene.window.controller)
        try #require(await waitUntil {
            if case .repository = project.worktrees.report { !project.worktrees.isReading } else { false }
        })
        _ = try await scene.open(at: 100, 100)
        project.choose(other)
        project.choose(main)
        scene.canvas.request(.fitAll)
        let otherArea = try #require(scene.canvas.areaViews.first { $0.areaID != nil })
        let mainArea = try #require(scene.canvas.areaViews.first { $0.areaID == nil })
        #expect(mainArea.accessibilityLabel() == "main, área ativa")
        #expect(otherArea.accessibilityLabel() == "feat/exportar, vazia")

        let shownOther = scene.canvas.shown(otherArea.areaFrame)
        scene.pickTool()
        scene.mouse(.leftMouseDown, shownOther.midX, shownOther.midY)
        #expect(otherArea.isHighlighted && !otherArea.isActive)
        #expect(otherArea.accessibilityLabel() == "feat/exportar, vazia")
        #expect(mainArea.accessibilityLabel() == "main, área ativa")
        scene.mouse(.leftMouseUp, shownOther.midX, shownOther.midY)
        scene.esc()
    }

    @Test func `welcome model announces paths for duplicate project names and destination on returning to button`() {
        let home = "/private/tmp/person"
        let first = Workspace(id: UUID(), folder: "\(home)/work/app")
        let second = Workspace(id: UUID(), folder: "\(home)/personal/app")
        let unique = Workspace(id: UUID(), folder: "\(home)/site")
        var spoken: [String] = []
        let model = WelcomeModel(
            mode: .recentOnly([first, second, unique]), theme: .light, home: home,
            onOpenFolder: {}, onSelectProject: { _ in }
        )
        model.onAnnounce = { spoken.append($0) }

        #expect(model.focus == .list && model.selectedID == first.id)

        model.moveSelection(delta: 1)
        #expect(model.selectedID == second.id)
        #expect(spoken.last == "app, ~/personal/app")

        model.moveSelection(delta: 1)
        #expect(model.selectedID == unique.id)
        #expect(spoken.last == "site")

        #expect(model.moveFocus(step: 1) && model.focus == .close)
        #expect(spoken.last == "Dispensar, botão")
        #expect(model.moveFocus(step: 1) && model.focus == .start)
        #expect(spoken.last == "Começar sem pasta, botão")
        #expect(model.moveFocus(step: 1) && model.focus == .open)
        #expect(spoken.last == "Abrir pasta…, botão")
        #expect(!model.moveFocus(step: 1))
    }

    @Test func `panel buttons expose expanded state, running dot is hidden, truncated texts speak full, and tip is hidden`() async throws {
        let scene = Scene()
        await scene.controller.start()

        // Running dot is not read separately from the workspace bar button.
        scene.canvas.workspaceBar.hasOtherRunning = true
        #expect(!scene.canvas.workspaceBar.runningDot.isAccessibilityElement())
        #expect(scene.canvas.workspaceBar.accessibilityLabel()?.contains("programas rodando em outro projeto") == true)

        // Expanded state on both panel toggle buttons.
        #expect(!scene.canvas.workspaceBar.isAccessibilityExpanded())
        #expect(!scene.canvas.worktreeBar.isAccessibilityExpanded())
        scene.controller.openPanel()
        #expect(scene.canvas.workspaceBar.isAccessibilityExpanded())
        #expect(!scene.canvas.worktreeBar.isAccessibilityExpanded())
        scene.controller.openWorktreePanel()
        #expect(!scene.canvas.workspaceBar.isAccessibilityExpanded())
        #expect(scene.canvas.worktreeBar.isAccessibilityExpanded())
        scene.controller.closeWorktreePanel()
        #expect(!scene.canvas.worktreeBar.isAccessibilityExpanded())

        // Truncated path in empty canvas keeps full text for VoiceOver.
        let longFolder = "/private/tmp/" + String(repeating: "subpasta-muito-longa/", count: 5) + "app"
        scene.canvas.emptyCanvasView.show(name: "app", folder: longFolder, home: "/Users/none", gitHint: .none)
        #expect(scene.canvas.emptyCanvasView.path.text.contains("…"))
        #expect(scene.canvas.emptyCanvasView.path.accessibilityValue() as? String == longFolder)

        // Truncated notice text keeps full text for VoiceOver.
        let longName = String(repeating: "projeto-com-nome-enorme-", count: 5)
        let notice = CanvasNotice.alreadyOpen(longName)
        scene.window.setContentSize(Metrics.minWindow)
        scene.canvas.show(notice: notice)
        scene.window.layoutIfNeeded()
        let noticeView = try #require(scene.canvas.notice)
        #expect(noticeView.text.text != notice.text)
        #expect(noticeView.text.accessibilityValue() as? String == notice.text)

        // TipView and its label are excluded from VoiceOver.
        let tip = TipView(theme: .light)
        #expect(!tip.isAccessibilityElement())
        #expect(!tip.text.isAccessibilityElement())
    }
}

/// A text with an accent waiting, whose keys never get to macOS.
private final class ComposingText: NSTextView {
    private(set) var keys = 0
    var isComposing = true

    override func hasMarkedText() -> Bool { isComposing }
    override func markedRange() -> NSRange { isComposing ? NSRange(location: 0, length: 1) : NSRange(location: NSNotFound, length: 0) }
    override func keyDown(with event: NSEvent) { keys += 1 }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct KeyboardAccessibilityTests {
    private func item(_ menuTitle: String, action: Selector) throws -> NSMenuItem {
        let menu = try #require(NexoApp.menu().item(withTitle: menuTitle)?.submenu)
        return try #require(menu.items.first { $0.action == action })
    }

    @Test func `new menu items have no shortcuts, validate properly, and follow button paths`() async throws {
        let scene = Scene()
        await scene.controller.start()

        let enlarge = try item("Terminal", action: #selector(CanvasWindow.toggleEnlargedTerminal))
        let toCanvas = try item("Terminal", action: #selector(CanvasWindow.returnFocusToCanvas))
        let worktrees = try item("Projeto", action: #selector(CanvasWindow.toggleWorktreePanel))
        let noticeAction = try item("Projeto", action: #selector(CanvasWindow.performNoticeAction))

        // No new keyboard shortcuts.
        for menuItem in [enlarge, toCanvas, worktrees, noticeAction] {
            #expect(menuItem.keyEquivalent.isEmpty)
        }

        // Without terminals or notice: enlarge, focus-to-canvas, and notice action are disabled; Worktrees is enabled.
        #expect(!scene.window.validateMenuItem(enlarge))
        #expect(enlarge.title == "Ampliar terminal")
        #expect(!scene.window.validateMenuItem(toCanvas))
        #expect(scene.window.validateMenuItem(worktrees))
        #expect(!scene.window.validateMenuItem(noticeAction))

        // Worktrees menu item toggles the worktree panel just like the bar button.
        scene.window.toggleWorktreePanel(nil)
        #expect(scene.canvas.worktreePanel != nil)
        scene.window.toggleWorktreePanel(nil)
        #expect(scene.canvas.worktreePanel == nil)

        // With a focused terminal: enlarge and focus-to-canvas are enabled.
        let frameView = try await scene.open(at: 120, 120)
        #expect(frameView.isFocused)
        #expect(scene.window.validateMenuItem(enlarge))
        #expect(enlarge.title == "Ampliar terminal")
        #expect(scene.window.validateMenuItem(toCanvas))

        // Enlarging via menu switches title to "Voltar ao canvas" and disables Worktrees and focus-to-canvas.
        scene.window.toggleEnlargedTerminal(nil)
        #expect(scene.canvas.enlarged === frameView)
        #expect(scene.window.validateMenuItem(enlarge))
        #expect(enlarge.title == "Voltar ao canvas")
        #expect(!scene.window.validateMenuItem(worktrees))
        #expect(!scene.window.validateMenuItem(toCanvas))

        // Returning to canvas via menu restores normal view and focus.
        scene.window.toggleEnlargedTerminal(nil)
        #expect(scene.canvas.enlarged == nil && frameView.isFocused)

        // Returning focus to canvas takes focus off the terminal without sending keys to the shell.
        scene.window.returnFocusToCanvas(nil)
        #expect(!frameView.isFocused && scene.window.firstResponder === scene.canvas)
        #expect(!scene.window.validateMenuItem(toCanvas))

        // Visible notice with action updates the menu title to the button's text and triggers it.
        var triggered = false
        scene.canvas.show(notice: .folderLocated(path: scene.home, restored: false)) { triggered = true }
        #expect(scene.window.validateMenuItem(noticeAction))
        #expect(noticeAction.title == "Ver pasta")
        scene.window.performNoticeAction(nil)
        #expect(triggered)

        // Notice without action keeps the menu item disabled.
        scene.canvas.show(notice: .reconnecting)
        #expect(!scene.window.validateMenuItem(noticeAction))
    }

    @Test func `workspace panel Tab stays inside panel, Return respects focused button, and filter shows focus`() async throws {
        let other = Workspace(id: UUID(), folder: "/private/tmp/other")
        let main = Workspace(id: Scene.project, folder: Scene.home)
        let scene = Scene(projects: [main, other])
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)
        let shell = try #require(scene.service.shells.first)

        scene.controller.openPanel()
        let panel = try #require(scene.canvas.workspacePanel)
        try #require(await waitUntil { panel.filterField?.currentEditor() != nil })
        #expect(panel.model.focus == .filter)
        #expect(panel.model.isFilterFocused)
        // Freshly opened panel keeps the gray field border with no blue focus ring until Tab/Shift+Tab.
        #expect(!panel.model.showsFocusRing)
        let tokens = Tokens.of(.light)
        let filterLeftRing = CGRect(x: 11, y: 33, width: 4, height: 8)
        let initialShot = try scene.screenshot(panel)
        #expect(!initialShot.has(tokens.accent, in: filterLeftRing))

        // Tabbing through all panel stops never leaks to the terminal behind it, and brings back the blue ring on filter.
        var visited: [WorkspacePanelModel.Focus] = [panel.model.focus]
        for _ in 0..<panel.model.focusOrder.count {
            scene.key("\t", code: 48)
            visited.append(panel.model.focus)
            #expect(panel.model.showsFocusRing)
            #expect(!frameView.isFocused)
            #expect(!(scene.window.firstResponder is TerminalScreenView))
        }
        #expect(visited.contains(.openFolder) && visited.contains(.close))
        #expect(panel.model.focus == .filter && panel.model.isFilterFocused && panel.model.showsFocusRing)
        #expect(try scene.screenshot(panel).has(tokens.accent, in: filterLeftRing))
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(shell.typed.isEmpty)

        // Typing hides the focus ring; Shift+Tab brings it back; clicking inside the panel hides it again.
        scene.key("a")
        #expect(!panel.model.showsFocusRing)
        #expect(try !scene.screenshot(panel).has(tokens.accent, in: filterLeftRing))
        panel.model.query = ""
        scene.key("\t", .shift, code: 48)
        #expect(panel.model.showsFocusRing)
        scene.click(at: CGPoint(x: panel.frame.minX + 24, y: panel.frame.minY + 37))
        #expect(!panel.model.showsFocusRing)

        func tab(to target: WorkspacePanelModel.Focus, in host: WorkspacePanelHostView) throws {
            var steps = 0
            while host.model.focus != target && steps < host.model.focusOrder.count {
                scene.key("\t", code: 48)
                steps += 1
            }
            try #require(host.model.focus == target)
        }

        // Return while focused on Close closes the panel instead of opening a project.
        try tab(to: .close, in: panel)
        #expect(!panel.model.isFilterFocused)
        scene.key("\r", code: 36)
        #expect(scene.canvas.workspacePanel == nil)

        // Return while focused on Clear filter clears the filter and returns focus to the field.
        scene.controller.openPanel()
        let panel2 = try #require(scene.canvas.workspacePanel)
        try #require(await waitUntil { panel2.filterField != nil })
        panel2.model.query = "zzz-sem-resultado"
        try tab(to: .clearFilter, in: panel2)
        scene.key("\r", code: 36)
        #expect(panel2.model.query.isEmpty)
        #expect(panel2.model.focus == .filter)
        #expect(scene.canvas.workspacePanel != nil)

        // Return while focused on Open folder opens the folder picker instead of confirming a row.
        try tab(to: .openFolder, in: panel2)
        scene.key("\r", code: 36)
        #expect(await waitUntil { !scene.picker.questions.isEmpty })
        #expect(scene.canvas.workspacePanel == nil)
    }

    @Test func `workspace panel arrows from buttons move focus to list and missing list restores real filter focus`() async throws {
        let a = Workspace(id: UUID(), folder: "/private/tmp/a")
        let b = Workspace(id: UUID(), folder: "/private/tmp/b")
        var selected: [UUID] = []
        var openedFolder = 0
        var closed = 0
        let scene = Scene(projects: [a, b])
        let model = WorkspacePanelModel(
            theme: .light, list: WorkspaceList([a, b]), activeID: a.id, home: "/private/tmp",
            onSelect: { selected.append($0) }, onOpenFolder: { openedFolder += 1 }, onClose: { closed += 1 }
        )
        let panel = WorkspacePanelHostView(model: model)
        scene.canvas.show(panel: panel)
        try #require(await waitUntil { panel.filterField?.currentEditor() != nil })

        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        func tab(to target: WorkspacePanelModel.Focus) throws {
            var steps = 0
            while model.focus != target && steps < model.focusOrder.count {
                scene.key("\t", code: 48)
                steps += 1
            }
            try #require(model.focus == target)
        }

        // Tab -> Open folder -> Down -> Return selects from the list instead of opening the folder picker.
        try tab(to: .openFolder)
        scene.key(down)
        #expect(model.focus == .list && model.selectedID == b.id)
        scene.key("\r", code: 36)
        #expect(selected == [b.id] && openedFolder == 0 && closed == 0)

        // Same from Close.
        selected = []
        model.selectedID = a.id
        try tab(to: .close)
        scene.key(down)
        #expect(model.focus == .list && model.selectedID == b.id)
        scene.key("\r", code: 36)
        #expect(selected == [b.id] && closed == 0)

        // Same from Clear filter when a background project keeps the list visible.
        selected = []
        model.terminalCounts = [b.id: 1]
        model.query = "zzz"
        try tab(to: .clearFilter)
        scene.key(down)
        #expect(model.focus == .list && model.selectedID == b.id)
        scene.key("\r", code: 36)
        #expect(selected == [b.id] && model.query == "zzz")

        // When the list disappears while focused, keyboard focus actually moves back to the filter field.
        #expect(model.focus == .list && scene.window.firstResponder === panel)
        model.terminalCounts = [:]
        #expect(model.focus == .filter)
        #expect(model.isFilterFocused)
        let field = try #require(panel.filterField)
        #expect(scene.window.firstResponder === field || scene.window.firstResponder === field.currentEditor())
    }

    /// What SwiftUI does about a change, such as giving the keyboard to another view, comes in a later turn.
    private func settle(_ scene: Scene) async {
        for _ in 0..<5 {
            scene.window.layoutIfNeeded()
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        }
        scene.window.layoutIfNeeded()
    }

    /// Where the buttons of a panel are, in its own points.
    private func buttons(in panel: NSView) -> [CGRect] {
        func areas(_ view: NSView) -> [ClickArea] {
            view.subviews.flatMap { view in (view as? ClickArea).map { [$0] } ?? areas(view) }
        }
        return areas(panel).map { panel.convert($0.bounds, from: $0) }
    }

    /// Whether the ring is drawn at the left of this button, next to it or with the gap of the buttons in between.
    private func hasRing(_ scene: Scene, _ panel: NSView, _ button: CGRect) throws -> Bool {
        let reach = Metrics.Button.ringGap + Metrics.focus
        let strip = CGRect(x: button.minX - reach, y: button.midY - 4, width: reach, height: 8)
        return try scene.screenshot(panel).has(Tokens.of(.light).accent, in: strip)
    }

    @Test func `in the search, the ring and the keys stay with what Tab got to`() async throws {
        let items = ["feat/a", "feat/b"].map { name in
            SearchItem(
                target: .worktree("path:/private/tmp/" + name), kind: .worktree, icon: .symbol(.branch), title: name,
                subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: name, path: "~/" + name,
                action: .area(UUID())
            )
        }
        let scene = Scene()
        var opened: [SearchItem.Action] = [], closed = 0
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: items, recentItems: items,
            onOpen: { opened.append($0) }, onClose: { closed += 1 }
        )
        let panel = SearchPanelHostView(model: model)
        scene.canvas.show(searchPanel: panel)
        try #require(await waitUntil { panel.searchField?.currentEditor() != nil })
        for letter in "fea" { scene.key(String(letter)) }
        await settle(scene)
        try #require(model.query == "fea" && model.results.count == 2)
        // The button that closes is the last thing in the card, below the rows.
        let close = try #require(buttons(in: panel).max { $0.minY < $1.minY })

        scene.key("\t", code: 48)
        await settle(scene)
        #expect(model.focus == .list && scene.window.firstResponder === panel)
        #expect(try !hasRing(scene, panel, close))
        scene.key("\t", code: 48)
        await settle(scene)
        #expect(scene.window.firstResponder === panel && !model.isFieldFocused)
        #expect(try hasRing(scene, panel, close))
        for (key, code) in [("\r", 36), (" ", 49)] as [(String, UInt16)] {
            closed = 0
            scene.key(key, code: code)
            await settle(scene)
            #expect(closed == 1 && opened.isEmpty)
        }

        // Around to the field, and back to the list: a letter goes on with the text, wherever the ring was.
        scene.key("\t", code: 48)
        await settle(scene)
        #expect(model.isFieldFocused && panel.searchField?.currentEditor() === scene.window.firstResponder)
        #expect(try !hasRing(scene, panel, close))
        for (stops, letter) in [(1, "t"), (2, "/")] {
            for _ in 0..<stops { scene.key("\t", code: 48) }
            await settle(scene)
            try #require(scene.window.firstResponder === panel)
            scene.key(letter)
            await settle(scene)
            #expect(model.isFieldFocused && panel.searchField?.currentEditor() === scene.window.firstResponder)
            #expect(try !hasRing(scene, panel, close))
        }
        #expect(model.query == "feat/" && panel.searchField?.stringValue == "feat/")
        #expect(opened.isEmpty && closed == 1)

        // Without results there is another button.
        scene.key("x")
        await settle(scene)
        try #require(model.results.isEmpty)
        let clear = try #require(buttons(in: panel).min { $0.minY < $1.minY })
        scene.key("\t", code: 48)
        await settle(scene)
        #expect(scene.window.firstResponder === panel)
        #expect(try hasRing(scene, panel, clear))
        scene.key("\r", code: 36)
        await settle(scene)
        #expect(model.query.isEmpty && model.isFieldFocused && closed == 1)
    }

    @Test func `in the panel of the projects, the ring and the keys stay with what Tab got to`() async throws {
        let projects = ["alfa", "beta"].map { Workspace(id: UUID(), folder: "/private/tmp/" + $0) }
        let scene = Scene(projects: projects)
        var selected: [UUID] = [], openedFolder = 0, closed = 0, spoken: [String] = []
        let model = WorkspacePanelModel(
            theme: .light, list: WorkspaceList(projects), activeID: projects[0].id, home: "/private/tmp",
            onSelect: { selected.append($0) }, onOpenFolder: { openedFolder += 1 }, onClose: { closed += 1 }
        )
        model.onAnnounce = { spoken.append($0) }
        let panel = WorkspacePanelHostView(model: model)
        scene.canvas.show(panel: panel)
        try #require(await waitUntil { panel.filterField?.currentEditor() != nil })
        await settle(scene)
        // Both are below the list, and "Fechar" at the end.
        let bottom = try #require(buttons(in: panel).map(\.midY).max())
        let last = buttons(in: panel).filter { abs($0.midY - bottom) <= 1 }.sorted { $0.minX < $1.minX }
        try #require(last.count == 2)
        let openFolder = last[0], close = last[1]

        scene.key("\t", code: 48)
        await settle(scene)
        #expect(model.focus == .list && scene.window.firstResponder === panel)
        // The menu of the row and the form of a new one are tested with the rest of the looks of a project.
        for focus in [WorkspacePanelModel.Focus.options, .newWorkspace] {
            scene.key("\t", code: 48)
            #expect(model.focus == focus && scene.window.firstResponder === panel)
        }
        for (button, other) in [(openFolder, close), (close, openFolder)] {
            scene.key("\t", code: 48)
            await settle(scene)
            #expect(scene.window.firstResponder === panel && !model.isFilterFocused)
            #expect(try hasRing(scene, panel, button))
            #expect(try !hasRing(scene, panel, other))
            (openedFolder, closed) = (0, 0)
            for (key, code) in [("\r", 36), (" ", 49)] as [(String, UInt16)] { scene.key(key, code: code) }
            await settle(scene)
            #expect(openedFolder == (button == openFolder ? 2 : 0) && closed == (button == close ? 2 : 0))
        }
        #expect(spoken == [
            "alfa", "Opções de alfa, botão", "Novo projeto…, botão", "Abrir outra pasta…, botão", "Fechar, botão",
        ])

        // On the list, on "Abrir outra pasta…" and on "Fechar", a letter goes on with the text.
        scene.key("\t", code: 48)
        for (stops, letter) in [(1, "b"), (4, "e"), (5, "t")] {
            for _ in 0..<stops { scene.key("\t", code: 48) }
            await settle(scene)
            try #require(scene.window.firstResponder === panel)
            scene.key(letter)
            await settle(scene)
            #expect(model.isFilterFocused && panel.filterField?.currentEditor() === scene.window.firstResponder)
        }
        #expect(model.query == "bet" && panel.filterField?.stringValue == "bet")
        #expect(selected.isEmpty && scene.canvas.workspacePanel === panel)
    }

    enum Panel: CaseIterable { case search, projects }

    /// One of the panels with a field, open on the canvas with two rows, `alfa` and `beta`.
    @MainActor private struct OpenPanel {
        let host: NSView
        let field: @MainActor () -> NSTextField?
        let query: @MainActor () -> String
        let write: @MainActor (String) -> Void
        let apply: @MainActor (Theme) -> Void
        let refresh: @MainActor () -> Void
        let isOpen: @MainActor () -> Bool
        let opened: @MainActor () -> Int
        let isOnField: @MainActor () -> Bool
        let isOnList: @MainActor () -> Bool
        let isOnClose: @MainActor () -> Bool
        let hasRing: @MainActor () -> Bool

        var editor: NSTextView? { field()?.currentEditor() as? NSTextView }
        var hasKeyboard: Bool { editor.map { $0 === host.window?.firstResponder } ?? false }
    }

    private func open(_ kind: Panel, in scene: Scene, spoken: @escaping (String) -> Void = { _ in }) async throws -> OpenPanel {
        let canvas = scene.canvas, names = ["alfa", "beta"]
        let count = Count()
        let panel: OpenPanel
        switch kind {
        case .search:
            let items = names.map { name in
                SearchItem(
                    target: .worktree("path:/private/tmp/" + name), kind: .worktree, icon: .symbol(.branch), title: name,
                    subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: name, path: "~/" + name,
                    action: .area(UUID())
                )
            }
            let model = SearchPanelModel(
                theme: .light, projectName: "app", items: items, recentItems: items,
                onOpen: { _ in count.value += 1 }, onClose: { canvas.show(searchPanel: nil) }
            )
            model.onAnnounce = spoken
            canvas.onDismissSearch = { canvas.show(searchPanel: nil) }
            let host = SearchPanelHostView(model: model)
            canvas.show(searchPanel: host)
            panel = OpenPanel(
                host: host, field: { host.searchField }, query: { model.query }, write: { model.query = $0 },
                apply: { host.apply($0) }, refresh: { model.items = model.items.reversed() }, isOpen: { canvas.searchPanel === host },
                opened: { count.value }, isOnField: { model.focus == .field }, isOnList: { model.focus == .list },
                isOnClose: { model.focus == .close }, hasRing: { model.showsFocusRing }
            )
        case .projects:
            let projects = names.map { Workspace(id: UUID(), folder: "/private/tmp/" + $0) }
            let model = WorkspacePanelModel(
                theme: .light, list: WorkspaceList(projects), activeID: projects[0].id, home: "/private/tmp",
                onSelect: { _ in count.value += 1 }, onOpenFolder: {}, onClose: { canvas.show(panel: nil) }
            )
            model.onAnnounce = spoken
            canvas.onDismissPanel = { canvas.show(panel: nil) }
            let host = WorkspacePanelHostView(model: model)
            canvas.show(panel: host)
            panel = OpenPanel(
                host: host, field: { host.filterField }, query: { model.query }, write: { model.query = $0 },
                apply: { host.apply($0) }, refresh: { model.terminalCounts = [projects[1].id: 2] },
                isOpen: { canvas.workspacePanel === host },
                opened: { count.value }, isOnField: { model.focus == .filter }, isOnList: { model.focus == .list },
                isOnClose: { model.focus == .close }, hasRing: { model.showsFocusRing }
            )
        }
        try #require(await waitUntil { panel.hasKeyboard })
        await settle(scene)
        return panel
    }

    @MainActor private final class Count { var value = 0 }

    @Test(arguments: Panel.allCases)
    func `an accent that waits for its letter keeps the keys, and Esc takes only the accent away`(kind: Panel) async throws {
        let scene = Scene(), panel = try await open(kind, in: scene)
        scene.key("a")
        await settle(scene)
        let editor = try #require(panel.editor), field = try #require(panel.field())
        func compose() throws {
            editor.setMarkedText(
                "´", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0)
            )
            try #require(editor.hasMarkedText())
        }
        try compose()

        // What arrives meanwhile leaves it there.
        panel.refresh()
        panel.apply(.dark)
        await settle(scene)
        #expect(editor.hasMarkedText() && panel.hasKeyboard && editor.string == "a´")
        panel.write("alf")
        await settle(scene)
        #expect(editor.hasMarkedText() && editor.string == "a´")

        // Every command is for whoever composes, and one of them ends it.
        func isTaken(_ command: Selector) -> Bool? { field.delegate?.control?(field, textView: editor, doCommandBy: command) }
        for command in [
            #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertNewline(_:)),
            #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)),
        ] {
            #expect(isTaken(command) == false)
        }
        #expect(panel.isOpen() && panel.opened() == 0 && panel.isOnField() && editor.hasMarkedText())
        #expect(isTaken(#selector(NSResponder.cancelOperation(_:))) == true)
        #expect(panel.isOpen() && !editor.hasMarkedText() && editor.string == "a")

        try compose()
        scene.esc()
        #expect(panel.isOpen() && !editor.hasMarkedText())
        // Without an accent it closes the panel.
        scene.esc()
        #expect(!panel.isOpen())
    }

    /// What Esc finds in the field: an accent that waits, one that already got its letter, or none.
    enum Accent: CaseIterable { case waiting, written, none }

    /// With an accent waiting, macOS gives the key to the field, writes what waited, and only then sends the command.
    @Test(arguments: Panel.allCases, Accent.allCases)
    func `Esc takes away the accent that macOS has just written, and closes the panel when none waited`(
        kind: Panel, accent: Accent
    ) async throws {
        let scene = Scene(), panel = try await open(kind, in: scene), nowhere = NSRange(location: NSNotFound, length: 0)
        scene.key("al")
        await settle(scene)
        let editor = try #require(panel.editor), field = try #require(panel.field())
        func press(_ key: String, code: UInt16, writing text: String) throws {
            // In the middle of the text.
            editor.setSelectedRange(NSRange(location: 1, length: 0))
            editor.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: nowhere)
            try #require(editor.hasMarkedText())
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: scene.window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code
            ))
            #expect(!scene.window.keeps(event))
            editor.insertText(text, replacementRange: nowhere)
            try #require(!editor.hasMarkedText() && editor.string == "a\(text)l")
        }
        switch accent {
        case .waiting:
            try press("\u{1B}", code: 53, writing: "´")
            let command = #selector(NSResponder.cancelOperation(_:))
            #expect(field.delegate?.control?(field, textView: editor, doCommandBy: command) == true)
            #expect(panel.isOpen() && editor.string == "al" && panel.query() == "al")
            #expect(editor.selectedRange() == NSRange(location: 1, length: 0))
            await settle(scene)
            #expect(panel.isOpen() && panel.hasKeyboard && field.stringValue == "al")
        case .written: try press("a", code: 0, writing: "á")
        case .none: break
        }
        scene.esc()
        #expect(!panel.isOpen())
    }

    /// The input method may take the accent away by itself, and then no command comes with the key.
    @Test(arguments: Panel.allCases)
    func `an accent that Esc found waiting counts only for that key`(kind: Panel) async throws {
        let scene = Scene(), panel = try await open(kind, in: scene), field = try #require(panel.field())
        await settle(scene)
        let editor = ComposingText(frame: .zero)
        try #require(scene.window.contentView).addSubview(editor)
        try #require(scene.window.makeFirstResponder(editor))
        editor.string = "alfa"
        scene.esc()
        #expect(editor.keys == 1 && panel.isOpen())
        editor.isComposing = false
        // As `⌘.` does, after something else was pasted.
        editor.string = "alfa e beta"
        #expect(field.delegate?.control?(field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) == true)
        #expect(!panel.isOpen() && editor.string == "alfa e beta")
    }

    @Test(arguments: Panel.allCases)
    func `Space opens the selected row, and held on a button that gives the field back it writes nothing`(
        kind: Panel
    ) async throws {
        let scene = Scene(), panel = try await open(kind, in: scene)
        scene.key("\t", code: 48)
        try #require(panel.isOnList())
        scene.key(" ", code: 49)
        for _ in 0..<3 { scene.key(" ", code: 49, isRepeat: true) }
        #expect(panel.opened() == 1 && panel.query().isEmpty)

        // The button that shows without results.
        panel.write("zzz")
        await settle(scene)
        try #require(panel.isOnField())
        scene.key("\t", code: 48)
        await settle(scene)
        scene.key(" ", code: 49)
        #expect(panel.query().isEmpty && panel.hasKeyboard)
        for _ in 0..<3 { scene.key(" ", code: 49, isRepeat: true) }
        await settle(scene)
        #expect(panel.query().isEmpty && panel.field()?.stringValue == "")

        // Pressed again it is of the field, held or not.
        scene.key(" ", code: 49)
        scene.key(" ", code: 49, isRepeat: true)
        #expect(panel.field()?.stringValue == "  " && panel.opened() == 1)
    }

    /// A family, the flag of the rainbow and the one of England: parts joined by characters that alone write nothing.
    private static let joinedEmoji = [
        "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
    ]

    @Test(arguments: Panel.allCases)
    func `an emoji of many parts typed out of the field arrives whole`(kind: Panel) async throws {
        for emoji in Self.joinedEmoji {
            let scene = Scene(), panel = try await open(kind, in: scene)
            scene.key("\t", code: 48)
            await settle(scene)
            // Alone they write nothing.
            for scalar in ["\u{200D}", "\u{E0067}", "\u{FEFF}"] { scene.key(scalar) }
            await settle(scene)
            #expect(panel.isOnList() && panel.query().isEmpty)
            scene.key(emoji)
            await settle(scene)
            #expect(panel.isOnField() && panel.hasKeyboard)
            #expect(Array(panel.query().unicodeScalars) == Array(emoji.unicodeScalars))
        }
    }

    @Test func `an emoji of many parts typed before the field of the search exists arrives whole`() throws {
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: Self.joinedEmoji[0], charactersIgnoringModifiers: Self.joinedEmoji[0], isARepeat: false, keyCode: 0
        ))
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: [], recentItems: [], onOpen: { _ in }, onClose: {}
        )
        let isTaken = SearchPanelHostView(model: model).takeEarlyText(key)
        #expect(isTaken && Array(model.query.unicodeScalars) == Array(Self.joinedEmoji[0].unicodeScalars))
    }

    @Test(arguments: Panel.allCases)
    func `an arrow to the side leaves the ring on the button, which is what Return presses`(kind: Panel) async throws {
        let scene = Scene(), panel = try await open(kind, in: scene)
        scene.key("\t", .shift, code: 48)
        await settle(scene)
        try #require(panel.isOnClose() && panel.hasRing())
        for (arrow, code) in [(NSLeftArrowFunctionKey, 123), (NSRightArrowFunctionKey, 124)] as [(Int, UInt16)] {
            scene.key(String(UnicodeScalar(arrow)!), [.function, .numericPad], code: code)
            #expect(panel.isOnClose() && panel.hasRing())
        }
        scene.key("\r", code: 36)
        #expect(!panel.isOpen() && panel.opened() == 0)
    }

    @Test(arguments: Panel.allCases)
    func `a press in the box of the field or in an empty part of the card gives the keyboard back to the field`(
        kind: Panel
    ) async throws {
        let scene = Scene(), panel = try await open(kind, in: scene)
        let field = try #require(panel.field())
        let text = scene.canvas.convert(field.bounds, from: field)
        let margin = CGPoint(x: text.minX - 5, y: text.midY)
        let card = scene.canvas.searchPanel?.cardFrame ?? panel.host.frame
        // Above the field, inside the card's top padding.
        let empty = CGPoint(x: text.minX, y: card.minY + 6)
        scene.key("a")
        for (count, point) in [margin, empty].enumerated() {
            await settle(scene)
            scene.key("\t", .shift, code: 48)
            await settle(scene)
            try #require(panel.isOnClose() && panel.hasRing() && !panel.hasKeyboard)
            scene.click(at: point)
            #expect(panel.isOnField() && panel.hasKeyboard && !panel.hasRing())
            scene.key("\r", code: 36)
            #expect(panel.isOpen() && panel.opened() == count + 1)
            // It goes on with the text.
            scene.key(count == 0 ? "l" : "f")
            #expect(panel.query() == (count == 0 ? "al" : "alf"))
        }

        // The box alone takes the keyboard from the list, where what is selected shows.
        await settle(scene)
        scene.key("\t", code: 48)
        try #require(panel.isOnList())
        scene.click(at: empty)
        #expect(panel.isOnList())
        scene.click(at: margin)
        #expect(panel.isOnField() && panel.hasKeyboard)
    }

    @Test(arguments: Panel.allCases)
    func `Tab before the field exists is not undone when it comes`(kind: Panel) async throws {
        let scene = Scene(), workspace = Workspace(id: UUID(), folder: "/private/tmp/alfa")
        let host: NSView, field: @MainActor () -> NSTextField?, isOnClose: @MainActor () -> Bool
        let focusField: @MainActor () -> Void, goBack: @MainActor () -> Void
        switch kind {
        case .search:
            let panel = SearchPanelHostView(model: SearchPanelModel(
                theme: .light, projectName: "app", items: [], recentItems: [], onOpen: { _ in }, onClose: {}
            ))
            (host, field, isOnClose) = (panel, { panel.searchField }, { panel.model.focus == .close })
            (focusField, goBack) = ({ panel.focusSearch() }, { panel.moveFocus(step: -1) })
        case .projects:
            let panel = WorkspacePanelHostView(model: WorkspacePanelModel(
                theme: .light, list: WorkspaceList([workspace]), activeID: workspace.id, home: "/private/tmp",
                onSelect: { _ in }, onOpenFolder: {}, onClose: {}
            ))
            (host, field, isOnClose) = (panel, { panel.filterField }, { panel.model.focus == .close })
            (focusField, goBack) = ({ panel.focusFilter() }, { panel.moveFocus(step: -1) })
        }
        // Without its content the panel has no field yet, however fast SwiftUI is.
        let content = try #require(host.subviews.first)
        content.removeFromSuperview()
        scene.canvas.addSubview(host)
        host.frame = scene.canvas.bounds
        focusField()
        try #require(field() == nil)
        goBack()
        try #require(isOnClose() && scene.window.firstResponder === host)

        host.addSubview(content)
        content.frame = host.bounds
        try #require(await waitUntil {
            scene.window.layoutIfNeeded()
            return field() != nil
        })
        await settle(scene)
        #expect(isOnClose() && scene.window.firstResponder === host)
    }

    @Test(arguments: Panel.allCases)
    func `each button Tab gets to is told once, with what it is, and the keyboard stays with the panel`(kind: Panel) async throws {
        var spoken: [String] = []
        let scene = Scene(), panel = try await open(kind, in: scene, spoken: { spoken.append($0) })
        panel.write("zzz")
        await settle(scene)
        spoken = []
        repeat {
            scene.key("\t", code: 48)
            await settle(scene)
            #expect(panel.isOnField() == panel.hasKeyboard)
        } while !panel.isOnField() && spoken.count < 6
        #expect(spoken == (kind == .search
            ? ["Limpar busca, botão", "Fechar, botão"]
            : ["Limpar filtro, botão", "Sem projeto", "Novo projeto…, botão", "Abrir outra pasta…, botão", "Fechar, botão"]))
    }

    @Test(arguments: Panel.allCases)
    func `getting to the list with Tab tells the selected row, as the arrows do`(kind: Panel) async throws {
        var spoken: [String] = []
        let scene = Scene(), panel = try await open(kind, in: scene, spoken: { spoken.append($0) })
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125)
        let selected = try #require(spoken.last)
        #expect(selected.contains("beta"))
        spoken = []
        scene.key("\t", code: 48)
        #expect(panel.isOnList() && spoken == [selected])
        // Coming back to it from the button after it too.
        scene.key("\t", code: 48)
        spoken = []
        scene.key("\t", .shift, code: 48)
        #expect(panel.isOnList() && spoken == [selected])
    }

    @Test func `Esc closes the search and the panel of the projects from a button`() async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.controller.openPanel()
        let panel = try #require(scene.canvas.workspacePanel)
        try #require(await waitUntil { panel.filterField?.currentEditor() != nil })
        scene.key("\t", .shift, code: 48)
        await settle(scene)
        try #require(panel.model.focus == .close && scene.window.firstResponder === panel)
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil)

        try #require(scene.controller.openSearchPanel())
        let search = try #require(scene.canvas.searchPanel)
        try #require(await waitUntil { search.searchField?.currentEditor() != nil })
        scene.key("\t", .shift, code: 48)
        await settle(scene)
        try #require(search.model.focus == .close && scene.window.firstResponder === search)
        scene.esc()
        #expect(scene.canvas.searchPanel == nil)
    }

    @Test func `worktree panel Tab, Shift+Tab, Return, and Space traverse and activate controls`() throws {
        let commit = String(repeating: "0a", count: 20)
        let main = Worktree(path: "/private/tmp", branch: "main", commit: commit, isMain: true, isCurrent: true)
        let other = Worktree(path: "/private/tmp/wt-b", branch: "feat/b", commit: commit)

        // List with "Nova worktree" row enabled.
        var selected: [String] = [], created = 0, closed = 0
        let scene = Scene()
        let listModel = WorktreePanelModel(
            theme: .light, report: .repository([main, other], .complete), isReading: false, activeFolder: nil,
            onCanvasFolders: [], onSelect: { selected.append($0.path) }, onRetry: {}, onClose: { closed += 1 }
        )
        listModel.canCreate = true
        listModel.onCreate = { created += 1 }
        let panel = WorktreePanelHostView(model: listModel)
        scene.canvas.show(worktreePanel: panel)
        #expect(listModel.focusOrder == [.list, .create, .close])
        #expect(listModel.focus == .list && !listModel.showsFocusRing)

        // Tab -> Nova worktree, Space and Return activate it.
        scene.key("\t", code: 48)
        #expect(listModel.focus == .create && listModel.showsFocusRing)
        scene.key(" ", code: 49)
        scene.key("\r", code: 36)
        #expect(created == 2 && selected.isEmpty && closed == 0)

        // Tab -> Fechar, Space and Return activate it.
        scene.key("\t", code: 48)
        #expect(listModel.focus == .close && listModel.showsFocusRing)
        scene.key(" ", code: 49)
        scene.key("\r", code: 36)
        #expect(closed == 2)

        // Shift+Tab -> Nova worktree -> list, Space selects the worktree.
        scene.key("\u{19}", .shift, code: 48)
        #expect(listModel.focus == .create)
        scene.key("\t", .shift, code: 48)
        #expect(listModel.focus == .list && listModel.selectedPath == main.path)
        scene.key(" ", code: 49)
        #expect(selected == [main.path])

        // Clicking inside the panel clears the focus ring.
        scene.click(at: CGPoint(x: panel.frame.midX, y: panel.frame.midY))
        #expect(!listModel.showsFocusRing)

        // Without "Nova worktree", Tab alternates between list and Close.
        listModel.canCreate = false
        #expect(listModel.focusOrder == [.list, .close])

        // On read error, Tab traverses Retry and Close; Return and Space activate the focused button.
        var retried = 0, retryClosed = 0
        let retryModel = WorktreePanelModel(
            theme: .light, report: .unreadable, isReading: false, activeFolder: nil, onCanvasFolders: [],
            onSelect: { _ in }, onRetry: { retried += 1 }, onClose: { retryClosed += 1 }
        )
        scene.canvas.show(worktreePanel: WorktreePanelHostView(model: retryModel))
        #expect(retryModel.content == .unreadable && retryModel.focusOrder == [.retry, .close])
        #expect(retryModel.focus == .retry)
        scene.key("\r", code: 36)
        scene.key(" ", code: 49)
        #expect(retried == 2 && retryClosed == 0)

        scene.key("\t", code: 48)
        #expect(retryModel.focus == .close && retryModel.showsFocusRing)
        scene.key(" ", code: 49)
        scene.key("\r", code: 36)
        #expect(retryClosed == 2)

        scene.key("\t", .shift, code: 48)
        #expect(retryModel.focus == .retry)
        scene.key(" ", code: 49)
        #expect(retried == 3)

        // While loading (and in .noRepository), Return/Space do not close until Tab/Shift+Tab chooses Close.
        var loadingSelected: [String] = [], loadingClosed = 0
        let loadingModel = WorktreePanelModel(
            theme: .light, report: nil, isReading: true, activeFolder: nil, onCanvasFolders: [],
            onSelect: { loadingSelected.append($0.path) }, onRetry: {}, onClose: { loadingClosed += 1 }
        )
        scene.canvas.show(worktreePanel: WorktreePanelHostView(model: loadingModel))
        #expect(loadingModel.content == .loading && loadingModel.focusOrder == [.close] && loadingModel.focus == .close)
        scene.key("\r", code: 36)
        scene.key(" ", code: 49)
        #expect(loadingClosed == 0 && loadingSelected.isEmpty)

        // Once the list arrives without Tab having chosen Close, focus moves to the list and Return selects the row.
        loadingModel.report = .repository([main, other], .complete)
        loadingModel.isReading = false
        #expect(loadingModel.focus == .list && loadingModel.selectedPath == main.path)
        scene.key("\r", code: 36)
        #expect(loadingSelected == [main.path] && loadingClosed == 0)

        // If the user Tabs to Close during loading and the list arrives afterwards, focus stays on Close and Return closes.
        var tabbedSelected: [String] = [], tabbedClosed = 0
        let tabbedLoading = WorktreePanelModel(
            theme: .light, report: nil, isReading: true, activeFolder: nil, onCanvasFolders: [],
            onSelect: { tabbedSelected.append($0.path) }, onRetry: {}, onClose: { tabbedClosed += 1 }
        )
        scene.canvas.show(worktreePanel: WorktreePanelHostView(model: tabbedLoading))
        scene.key("\t", code: 48)
        #expect(tabbedLoading.focus == .close && tabbedLoading.showsFocusRing)
        tabbedLoading.report = .repository([main, other], .complete)
        tabbedLoading.isReading = false
        #expect(tabbedLoading.focus == .close)
        scene.key("\r", code: 36)
        #expect(tabbedClosed == 1 && tabbedSelected.isEmpty)

        // Same guard in .noRepository: Return/Space ignore Close until Tab chooses it.
        var noRepoClosed = 0
        let noRepoModel = WorktreePanelModel(
            theme: .light, report: .noRepository, isReading: false, activeFolder: nil, onCanvasFolders: [],
            onSelect: { _ in }, onRetry: {}, onClose: { noRepoClosed += 1 }
        )
        scene.canvas.show(worktreePanel: WorktreePanelHostView(model: noRepoModel))
        scene.key("\r", code: 36)
        scene.key(" ", code: 49)
        #expect(noRepoClosed == 0)
        scene.key("\t", code: 48)
        scene.key("\r", code: 36)
        #expect(noRepoClosed == 1)
    }

    @Test func `welcome card ignores keys while covered by workspace panel with marked text or worktree panel`() async throws {
        let a = Workspace(id: UUID(), folder: "/private/tmp/a")
        let b = Workspace(id: UUID(), folder: "/private/tmp/b")
        var openedFolder = 0, selectedProjects: [UUID] = []
        let scene = Scene(projects: [a, b])
        let welcomeModel = WelcomeModel(
            mode: .recentOnly([a, b]), theme: .light, home: "/private/tmp",
            onOpenFolder: { openedFolder += 1 }, onSelectProject: { selectedProjects.append($0) }
        )
        scene.canvas.show(welcome: WelcomeHostView(model: welcomeModel))
        let panelModel = WorkspacePanelModel(
            theme: .light, list: WorkspaceList([a, b]), activeID: nil, home: "/private/tmp",
            onSelect: { _ in }, onOpenFolder: {}, onClose: {}
        )
        let panel = WorkspacePanelHostView(model: panelModel)
        scene.canvas.show(panel: panel)
        try #require(await waitUntil { panel.filterField?.currentEditor() is NSTextView })
        let editor = try #require(panel.filterField?.currentEditor() as? NSTextView)
        editor.setMarkedText("´", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try #require(editor.hasMarkedText())

        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        scene.key(down)
        scene.key("\t", code: 48)
        scene.key("\r", code: 36)
        #expect(welcomeModel.selectedID == a.id && openedFolder == 0 && selectedProjects.isEmpty)
        #expect(scene.canvas.workspacePanel === panel)

        // Same while covered by the worktree panel.
        scene.canvas.show(panel: nil)
        let wtModel = WorktreePanelModel(
            theme: .light, report: .noRepository, isReading: false, activeFolder: nil, onCanvasFolders: [],
            onSelect: { _ in }, onRetry: {}, onClose: {}
        )
        scene.canvas.show(worktreePanel: WorktreePanelHostView(model: wtModel))
        scene.key(down)
        scene.key("\t", code: 48)
        scene.key("\r", code: 36)
        #expect(welcomeModel.selectedID == a.id && openedFolder == 0 && selectedProjects.isEmpty)
    }

    @Test func `held Return, Enter, and Esc do not repeat actions or leak behind panels and welcome`() async throws {
        let other = Workspace(id: UUID(), folder: "/private/tmp/other")
        let main = Workspace(id: Scene.project, folder: Scene.home)
        let scene = Scene(projects: [main, other])
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)
        let shell = try #require(scene.service.shells.first)

        // After typing in a terminal (`tookKey == false`), held keys started in the terminal keep reaching it.
        scene.key("x")
        scene.key("x", isRepeat: true)
        scene.key("\r", code: 36)
        scene.key("\r", code: 36, isRepeat: true)
        scene.key("\u{1B}", code: 53)
        scene.key("\u{1B}", code: 53, isRepeat: true)
        try #require(await waitUntil { shell.typed == "xx\r\r\u{1B}\u{1B}" })
        scene.controller.openPanel()
        let panel = try #require(scene.canvas.workspacePanel)
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(scene.canvas.workspacePanel === panel)

        // Real Esc dismisses once, and held repeats do not reach the terminal behind it.
        scene.esc()
        for _ in 0..<3 { scene.key("\u{1B}", code: 53, isRepeat: true) }
        #expect(scene.canvas.workspacePanel == nil && frameView.isFocused)
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(shell.typed == "xx\r\r\u{1B}\u{1B}")

        // With a selected terminal on canvas, holding Return on panel Close closes once and does not enlarge the terminal.
        scene.window.returnFocusToCanvas(nil)
        scene.key("\t", code: 48)
        try #require(frameView.isSelected && scene.window.firstResponder === scene.canvas)
        scene.controller.openWorktreePanel()
        let wtPanel = try #require(scene.canvas.worktreePanel)
        var steps = 0
        repeat {
            scene.key("\t", code: 48)
            steps += 1
        } while wtPanel.model.focus != .close && steps < wtPanel.model.focusOrder.count
        try #require(wtPanel.model.focus == .close && wtPanel.model.showsFocusRing)
        scene.key("\r", code: 36)
        scene.key("\r", code: 36, isRepeat: true)
        scene.key("\u{03}", code: 76, isRepeat: true)
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.enlarged == nil && frameView.isSelected)

        // On the welcome card, held Return triggers once and repeated Esc is swallowed.
        var selectedProjects: [UUID] = []
        let welcome = WelcomeHostView(model: WelcomeModel(
            mode: .recentOnly([main, other]), theme: .light, home: "/private/tmp",
            onOpenFolder: {}, onSelectProject: { selectedProjects.append($0) }
        ))
        scene.canvas.show(welcome: welcome)
        scene.key("\r", code: 36)
        scene.key("\r", code: 36, isRepeat: true)
        scene.key("\u{03}", code: 76, isRepeat: true)
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(selectedProjects == [main.id] && scene.canvas.welcomeView === welcome)
    }

    @Test func `search panel supports Tab, Space, focus rings, result announcements, and duplicate paths`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let frameView = try await scene.open(at: 120, 120)
        let shell = try #require(scene.service.shells.first)

        let wtA = SearchItem(
            target: .worktree("path:/private/tmp/wt-a"), kind: .worktree, icon: .symbol(.branch), title: "feat/dup",
            subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: "wt-a",
            path: "~/wt-a", action: .area(UUID())
        )
        let wtB = SearchItem(
            target: .worktree("path:/private/tmp/wt-b"), kind: .worktree, icon: .symbol(.branch), title: "feat/dup",
            subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: "wt-b",
            path: "~/wt-b", action: .area(UUID())
        )
        let unique = SearchItem(
            target: .worktree("path:/private/tmp/wt-c"), kind: .worktree, icon: .symbol(.branch), title: "fix/unico",
            subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: "wt-c",
            path: "~/wt-c", action: .area(UUID())
        )
        var opened: [SearchItem.Action] = [], closed = 0, spoken: [String] = []
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: [wtA, wtB, unique], recentItems: [wtA, wtB],
            onOpen: { opened.append($0) }, onClose: { closed += 1 }
        )
        model.onAnnounce = { spoken.append($0) }
        let panel = SearchPanelHostView(model: model)
        scene.canvas.show(searchPanel: panel)
        try #require(await waitUntil { panel.searchField?.currentEditor() != nil })

        // Starts on search field with no focus ring; Tab cycles stops without leaking to terminal.
        #expect(model.focus == .field && model.isFieldFocused && !model.showsFocusRing)
        #expect(model.focusOrder == [.field, .list, .close])
        for _ in 0..<model.focusOrder.count {
            scene.key("\t", code: 48)
            #expect(model.showsFocusRing)
            #expect(!frameView.isFocused && !(scene.window.firstResponder is TerminalScreenView))
        }
        #expect(model.focus == .field && model.isFieldFocused && model.showsFocusRing)
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(shell.typed.isEmpty)

        // Click inside card hides focus ring; Shift+Tab brings it back on Close; Space activates Close.
        scene.click(at: CGPoint(x: panel.cardFrame.midX, y: panel.cardFrame.maxY - model.layout.padding / 2))
        #expect(!model.showsFocusRing && opened.isEmpty && closed == 0)
        scene.key("\t", .shift, code: 48)
        #expect(model.focus == .close && model.showsFocusRing)
        scene.key(" ", code: 49)
        #expect(closed == 1)

        // Arrow from Close enters list and announces duplicate item with its path; Return opens it.
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        scene.key(down)
        #expect(model.focus == .list && model.selectedTarget == wtB.target)
        #expect(spoken.last == "\(wtB.spokenName), ~/wt-b")
        scene.key("\r", code: 36)
        #expect(opened == [wtB.action])

        // Filtering announces result counts and "Nenhum resultado" without repeating unchanged counts.
        spoken = []
        model.query = "feat"
        #expect(spoken == ["2 resultados"])
        model.query = "feat/"
        #expect(spoken == ["2 resultados"])
        model.query = "unico"
        #expect(spoken == ["2 resultados", "1 resultado"])
        model.query = "zzz"
        #expect(spoken == ["2 resultados", "1 resultado", "Nenhum resultado"])
        model.query = "zzzz"
        #expect(spoken == ["2 resultados", "1 resultado", "Nenhum resultado"])
        #expect(!model.showsFocusRing)

        // Clear search button is reachable via Tab, activated by Space, and restores real keyboard focus to field.
        #expect(model.focusOrder == [.field, .clearSearch, .close])
        scene.key("\t", code: 48)
        #expect(model.focus == .clearSearch && model.showsFocusRing)
        scene.key(" ", code: 49)
        #expect(model.query.isEmpty && model.focus == .field && model.isFieldFocused)
        let field = try #require(panel.searchField)
        #expect(scene.window.firstResponder === field || scene.window.firstResponder === field.currentEditor())
    }

    @Test func `map panel supports Tab, Space, focus rings, area announcements, and terminal keyboard precedence`() async throws {
        let commit = String(repeating: "0a", count: 20)
        let main = Worktree(path: Scene.home, branch: "main", commit: commit, isMain: true, isCurrent: true)
        let filtros = Worktree(path: "/private/tmp/wt-filtros", branch: "feat/filtros", commit: commit)
        let service = TestService(
            inspectFolder: { folder, _ in .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil)) },
            readWorktrees: { _ in .repository([main, filtros], .complete) }
        )
        let scene = Scene(service: service)
        await scene.controller.start()
        let project = try #require(scene.window.controller)
        try #require(await waitUntil {
            if case .repository = project.worktrees.report { !project.worktrees.isReading } else { false }
        })
        let frameView = try await scene.open(at: 100, 100)
        let shell = try #require(scene.service.shells.first)

        // Open map: canvas has keyboard, Tab moves between list and Close with blue ring, click hides ring.
        scene.controller.openMapPanel()
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.focusOrder == [.list, .close] && map.model.focus == .list && !map.model.showsFocusRing)
        scene.key("\t", code: 48)
        #expect(map.model.focus == .close && map.model.showsFocusRing)
        // On its margin: a click in the miniature goes to an area and closes the map.
        scene.click(at: CGPoint(x: map.frame.midX, y: map.frame.minY + Metrics.Map.padding / 2))
        #expect(scene.canvas.mapPanel === map && !map.model.showsFocusRing)

        // When terminal takes keyboard while map is open, Tab and Space go to the terminal.
        scene.click(frameView.surface)
        try #require(frameView.isFocused)
        scene.key("\t", code: 48)
        scene.key(" ", code: 49)
        try #require(await waitUntil { shell.typed == "\t " })
        #expect(scene.canvas.mapPanel === map && !map.model.showsFocusRing)

        // Choosing an area in the map (via branch list or minimap) announces the chosen area.
        scene.window.returnFocusToCanvas(nil)
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        scene.key(up)
        #expect(map.model.selectedID == CanvasController.worktreeKey(filtros))
        scene.key(" ", code: 49)
        #expect(scene.canvas.mapPanel == nil && scene.announcements.last == "feat/filtros")

        scene.controller.openMapPanel()
        let map2 = try #require(scene.canvas.mapPanel)
        map2.model.onSelectArea(nil)
        #expect(scene.canvas.mapPanel == nil && scene.announcements.last == "main")

        // Retry stop is reachable via Tab on unreadable state; loading/noRepository ignores Return on Close until Tabbed.
        var retried = 0, closed = 0
        let retryModel = MapPanelModel(
            theme: .light, areas: [], terminals: [], branchContent: .unreadable,
            onSelectArea: { _ in }, onSelectBranch: { _ in }, onRetry: { retried += 1 }, onClose: { closed += 1 }
        )
        scene.canvas.show(mapPanel: MapPanelHostView(model: retryModel))
        #expect(retryModel.focusOrder == [.retry, .close] && retryModel.focus == .retry)
        scene.key(" ", code: 49)
        #expect(retried == 1)
        scene.key("\t", code: 48)
        #expect(retryModel.focus == .close && retryModel.showsFocusRing)
        scene.key("\r", code: 36)
        #expect(closed == 1)

        var loadingClosed = 0
        let loadingModel = MapPanelModel(
            theme: .light, areas: [], terminals: [], branchContent: .loading,
            onSelectArea: { _ in }, onSelectBranch: { _ in }, onRetry: {}, onClose: { loadingClosed += 1 }
        )
        scene.canvas.show(mapPanel: MapPanelHostView(model: loadingModel))
        scene.key("\r", code: 36)
        scene.key(" ", code: 49)
        #expect(loadingClosed == 0)
        scene.key("\t", code: 48)
        scene.key("\r", code: 36)
        #expect(loadingClosed == 1)
    }

    @Test func `welcome card handles arrows and Return and regains focus after dialog`() {
        let a = Workspace(id: UUID(), folder: "/private/tmp/a")
        let b = Workspace(id: UUID(), folder: "/private/tmp/b")
        var openedFolder = 0
        var selectedProjects: [UUID] = []
        let scene = Scene(projects: nil)
        let model = WelcomeModel(
            mode: .recentOnly([a, b]), theme: .light, home: "/private/tmp",
            onOpenFolder: { openedFolder += 1 }, onSelectProject: { selectedProjects.append($0) }
        )
        let welcome = WelcomeHostView(model: model)
        scene.canvas.show(welcome: welcome)
        #expect(scene.window.firstResponder === welcome)
        #expect(model.focus == .list && model.selectedID == a.id)

        // Return on the list opens the selected recent project; Down arrow moves to the next one.
        scene.key("\r", code: 36)
        #expect(selectedProjects == [a.id] && openedFolder == 0)
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        scene.key(down)
        #expect(model.selectedID == b.id)
        scene.key("\r", code: 36)
        #expect(selectedProjects == [a.id, b.id])

        // Tabbing to Open folder lets Return trigger it.
        for expected in [WelcomeModel.Focus.close, .start, .open] {
            scene.key("\t", code: 48)
            #expect(model.focus == expected)
        }
        scene.key("\r", code: 36)
        #expect(openedFolder == 1)

        // Opening and dismissing a dialog returns keyboard focus to the welcome card.
        let dialog = DialogView(.damagedLayout, theme: .light) { _ in scene.canvas.show(dialog: nil) }
        scene.canvas.show(dialog: dialog)
        #expect(scene.window.firstResponder === dialog.cancelButton)
        scene.esc()
        #expect(scene.canvas.dialog == nil)
        #expect(scene.window.firstResponder === welcome)
    }

    @Test func `dialog handles Shift+Tab arriving as tab with shift modifier`() {
        let scene = Scene()
        let dialog = DialogView(.question(.layoutNotSaved, home: scene.home), theme: .light) { _ in }
        scene.canvas.show(dialog: dialog)
        #expect(scene.window.firstResponder === dialog.buttons[0])

        scene.key("\t", .shift, code: 48)
        #expect(scene.window.firstResponder === dialog.buttons[2])
        scene.key("\t", .shift, code: 48)
        #expect(scene.window.firstResponder === dialog.buttons[1])
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === dialog.buttons[2])
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ReduceMotionTests {
    @Test func `indeterminate bar stays still when reduce motion is enabled`() async throws {
        let width = Metrics.Opening.barWidth
        let segment = width * Metrics.Opening.barSegmentRatio
        #expect(IndeterminateBar.segmentOffset(width: width, segment: segment, phase: 1, reduceMotion: true) == 0)
        #expect(IndeterminateBar.segmentOffset(width: width, segment: segment, phase: 1, reduceMotion: false) == width - segment)

        let scene = Scene(), tokens = Tokens.of(.light)
        let host = NSHostingView(
            rootView: IndeterminateBar(tokens: tokens, reduceMotion: true)
        )
        // Away from the title bar, whose safe area pushes what SwiftUI draws.
        host.safeAreaRegions = []
        host.frame = CGRect(x: 100, y: 300, width: width, height: Metrics.Opening.barHeight)
        scene.canvas.addSubview(host)
        scene.window.layoutIfNeeded()

        let left = CGRect(x: 0, y: 0, width: segment, height: Metrics.Opening.barHeight)
        let right = CGRect(x: width - segment, y: 0, width: segment, height: Metrics.Opening.barHeight)
        func blueColumns(in shot: NSBitmapImageRep) -> [Int] {
            let midY = Int(Metrics.Opening.barHeight / 2)
            return (0..<Int(width)).filter { shot.color($0, midY).isClose(tokens.accent) }
        }

        let first = try scene.screenshot(host)
        let firstBlue = blueColumns(in: first)
        #expect(!firstBlue.isEmpty)
        #expect(first.has(tokens.accent, in: left))
        #expect(!first.has(tokens.accent, in: right))

        try await Task.sleep(for: .milliseconds(300))
        let second = try scene.screenshot(host)
        #expect(blueColumns(in: second) == firstBlue)
        #expect(second.has(tokens.accent, in: left))
        #expect(!second.has(tokens.accent, in: right))
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct NarrowWindowLayoutTests {
    @Test func `empty canvas footnote clears the end of the desk and visible notice in short windows and stays put at 1120x780`() throws {
        for gitHint in [EmptyCanvasView.GitHint.noGit, .noCommits] {
            let scene = Scene()
            scene.canvas.emptyCanvasView.show(name: "biblioteca", folder: "/private/tmp/biblioteca", home: "/private/tmp", gitHint: gitHint)
            func shown(_ frame: CGRect) -> CGRect { scene.canvas.convert(frame, from: scene.canvas.emptyCanvasView) }

            // At 1120×780, footnote stays at its exact design offset from the hint, with or without a notice.
            scene.window.setContentSize(Metrics.window)
            scene.window.layoutIfNeeded()
            let regularHintMidY = scene.canvas.emptyCanvasView.hint.frame.midY
            let regularFootnote = scene.canvas.emptyCanvasView.footnote.frame
            #expect(abs((regularFootnote.midY - regularHintMidY) - Metrics.EmptyCanvas.footnoteGap) <= 1)

            scene.canvas.show(notice: .layoutNotSaved)
            scene.window.layoutIfNeeded()
            let regularNotice = try #require(scene.canvas.notice)
            #expect(scene.canvas.emptyCanvasView.footnote.frame == regularFootnote)
            #expect(!shown(regularFootnote).intersects(regularNotice.frame))
            scene.canvas.show(notice: nil)
            scene.window.layoutIfNeeded()
            #expect(scene.canvas.emptyCanvasView.footnote.frame == regularFootnote)

            // At 640×580 and 640×480, footnote stays on the desk, and clears a notice that appears or leaves.
            for size in [CGSize(width: 640, height: 580), Metrics.minWindow] {
                scene.window.setContentSize(size)
                scene.window.layoutIfNeeded()
                let withoutNotice = scene.canvas.emptyCanvasView.footnote.frame
                let hint = scene.canvas.emptyCanvasView.hint.frame
                #expect(shown(withoutNotice).maxY < scene.canvas.desk.maxY)
                #expect(withoutNotice.minY > hint.maxY)

                scene.canvas.show(notice: .layoutNotSaved)
                scene.window.layoutIfNeeded()
                let notice = try #require(scene.canvas.notice)
                let withNotice = scene.canvas.emptyCanvasView.footnote.frame
                #expect(shown(withNotice).maxY < notice.frame.minY)
                #expect(withNotice.minY > hint.maxY)
                #expect(!shown(withNotice).intersects(notice.frame))
                #expect(!withNotice.intersects(hint))
                #expect(withNotice.minY <= withoutNotice.minY)

                scene.canvas.show(notice: nil)
                scene.window.layoutIfNeeded()
                #expect(scene.canvas.emptyCanvasView.footnote.frame == withoutNotice)
            }
        }
    }

    @Test func `dialog with long list stays inside 640x480 window without pushing title or buttons`() throws {
        let scene = Scene()
        let programs = (1...20).map {
            RunningProgram(id: TerminalID(), program: "programa-muito-longo-\($0)", folder: "\(scene.home)/pasta-muito-longa-\($0)")
        }
        let dialog = DialogView(.question(.running(programs), home: scene.home), theme: .light) { _ in }
        scene.window.setContentSize(Metrics.minWindow)
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()

        let list = try #require(dialog.programList)
        #expect(scene.canvas.bounds.contains(dialog.card.frame))
        #expect(dialog.title.frame.maxY <= dialog.text.frame.minY)
        #expect(dialog.text.text == "Em execução  ·  20 programas")
        #expect(dialog.text.frame.maxY <= list.frame.minY)
        #expect(list.frame.maxY < dialog.secondary.frame.minY)
        #expect((dialog.note?.frame.maxY ?? dialog.secondary.frame.maxY) < dialog.buttons[0].frame.minY)
        #expect(dialog.buttons.allSatisfy { dialog.card.bounds.contains($0.frame) })
        // The rows are lower at 640×480, and the list has room for as many as in a larger window.
        #expect(list.frame.height == 170 && list.canScroll)

        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(dialog.card.frame))
        #expect(list.frame.height == 190 && list.canScroll)
    }

    @Test func `occupied dialog respects secondary width and pitch while clamping tall text at 640x480`() throws {
        let scene = Scene()
        var content = DialogContent.notCreated(.folderOccupied, folder: "/private/tmp/ocupada", home: "/private/tmp")
        content.text = (1...24).map { "caminho-muito-longo-\($0)/pasta" }.joined(separator: " ")
        content.textLines = 12
        let dialog = DialogView(content, theme: .light) { _ in }
        let measures = Metrics.Modal.compact, expectedWidth = measures.line(Metrics.Modal.occupiedLine)

        scene.window.setContentSize(Metrics.minWindow)
        scene.canvas.show(dialog: dialog)
        scene.window.layoutIfNeeded()

        #expect(dialog.secondary.linePitch == measures.textLine)
        #expect(dialog.secondary.frame.width == expectedWidth)
        #expect(dialog.secondary.frame.height == 2 * measures.textLine)
        #expect(scene.canvas.bounds.contains(dialog.card.frame))
        #expect(dialog.text.frame.maxY < dialog.secondary.frame.minY)
        #expect(dialog.secondary.frame.maxY < dialog.buttons[0].frame.minY)
        #expect(dialog.buttons.allSatisfy { dialog.card.bounds.contains($0.frame) })
    }

    @Test func `notice does not cover recent projects card at 640x480 and keeps regular layout at 1120x780`() throws {
        let projects = [
            Workspace(id: UUID(), folder: "/private/tmp/app-pedidos"),
            Workspace(id: UUID(), folder: "/private/tmp/site-pessoal"),
            Workspace(id: UUID(), folder: "/private/tmp/biblioteca"),
        ]
        let scene = Scene(projects: nil)
        let welcome = WelcomeHostView(model: WelcomeModel(
            mode: .recentOnly(projects), theme: .light, home: "/Users/none", onOpenFolder: {}, onSelectProject: { _ in }
        ))
        scene.canvas.show(welcome: welcome)

        // At 1120×780, showing a notice does not move the recent card.
        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        let regularWelcome = welcome.frame
        scene.canvas.show(notice: .newerList)
        scene.window.layoutIfNeeded()
        let notice = try #require(scene.canvas.notice)
        #expect(welcome.frame == regularWelcome)
        #expect(!notice.frame.intersects(welcome.frame))

        // At 640×480, the notice stays inside the window and does not overlap the recent projects card.
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(notice.frame))
        #expect(scene.canvas.bounds.contains(welcome.frame))
        #expect(!notice.frame.intersects(welcome.frame))
        #expect(welcome.frame.maxY <= notice.frame.minY)
    }
}
