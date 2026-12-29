import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoUI
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct VoiceOverAccessibilityTests {
    @Test func `notice board announces errors with high priority and avoids duplicates`() {
        let scene = Scene()
        let board = NoticeBoard(canvasView: scene.canvas, environment: { scene.controller.environment })

        board.notify(.layoutNotSaved)
        #expect(scene.announced.count == 1)
        #expect(scene.announced.last?.text == CanvasNotice.layoutNotSaved.text)
        #expect(scene.announced.last?.priority == .high)

        // Repeating the notice already on top must not announce twice.
        board.notify(.layoutNotSaved)
        #expect(scene.announced.count == 1)

        // Non-error notices announce with medium priority, and temporary notices announce once.
        board.notifyForAMoment(.alreadyOpen("app-pedidos"))
        #expect(scene.announced.count == 2)
        #expect(scene.announced.last?.text == CanvasNotice.alreadyOpen("app-pedidos").text)
        #expect(scene.announced.last?.priority == .medium)

        // Layout messages announce once as before.
        board.dismissTemporary()
        board.dismiss(.layoutNotSaved)
        board.tell(.resizeCancelled)
        #expect(scene.announced.count == 3)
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

    @Test func `canvas isolates opening card in accessibility children`() {
        let scene = Scene()
        let opening = OpeningHostView(model: OpeningModel(projectName: "app-pedidos", theme: .light, onCancel: {}))
        scene.canvas.show(opening: opening)
        let children = scene.canvas.accessibilityChildren()
        #expect(children?.count == 1)
        #expect(children?.first as? OpeningHostView === opening)

        scene.canvas.show(opening: nil)
        #expect((scene.canvas.accessibilityChildren()?.count ?? 0) > 1)
    }

    @Test func `area view is an accessible group with active and empty state`() {
        let rect = CGRect(x: 100, y: 120, width: 500, height: 300)
        let activeEmpty = AreaView(
            AreaDisplay(
                id: UUID(), title: "feat/exportar", isDetached: false, folder: "~/wt/exportar",
                areaFrame: rect, isEmpty: true, isHighlighted: true
            ),
            theme: .light, showsEmptyContent: true
        )
        #expect(activeEmpty.isAccessibilityElement())
        #expect(activeEmpty.accessibilityRole() == .group)
        #expect(activeEmpty.accessibilityLabel() == "feat/exportar, área ativa, vazia")

        activeEmpty.update(AreaDisplay(
            id: activeEmpty.areaID, title: "0a0a0a0", isDetached: true, folder: "~/wt/exportar",
            areaFrame: rect, isEmpty: false, isHighlighted: false
        ))
        #expect(activeEmpty.accessibilityLabel() == "0a0a0a0, HEAD destacado")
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
