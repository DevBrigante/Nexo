import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct RepeatedCrashTests {
    private let boot = UUID()
    private let other = Workspace(id: UUID(), folder: "/private")
    private let title = "O Nexo fechou ao abrir este projeto"
    private let warning = "O projeto abriu sem os terminais. Nada foi apagado."
    private let running = "Os programas continuam rodando, sem os terminais."

    /// Lose only the window, without going through its orderly shutdown path.
    private func lose(_ scene: Scene, updates: UpdateFlow? = nil) async -> Scene {
        scene.controller.connection.close()
        let next = Scene(service: scene.service, base: scene.base, home: scene.home, updates: updates)
        await start(next)
        return next
    }

    private func start(_ scene: Scene) async {
        scene.controller.environment.bootSession = { boot }
        scene.controller.environment.openingClock = ManualClock()
        await scene.controller.start()
    }

    private func repeated(running: Bool = false, updates: UpdateFlow? = nil) async throws -> (Scene, CanvasNode) {
        let first = Scene(projects: [Workspace(id: Scene.project, folder: Scene.home), other])
        await start(first)
        let frame = try await first.open(at: 45, 100)
        let node = try #require(first.controller.document.nodes.first)
        let second = await lose(first)
        #expect(second.canvas.dialog == nil)
        try #require(await waitUntil { second.canvas.frameView(frame.id)?.isAttached == true })
        if running { first.service.shells[0].inForeground = .program(name: "build", agent: nil) }
        let third = await lose(second, updates: updates)
        #expect(third.canvas.frameViews.isEmpty)
        let dialog = try await third.dialog(title)
        #expect(dialog.text.text == "Aconteceu 2 vezes seguidas em tmp.")
        return (third, node)
    }

    @Test(arguments: [true, false])
    func escapeAndCloseAlwaysKeepTheTerminalsAside(escape: Bool) async throws {
        let (scene, _) = try await repeated()
        defer { scene.controller.shutDown() }
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.appearance = NSAppearance(named: .darkAqua)
        let dialog = try await scene.dialog(title)
        #expect(scene.canvas.theme == .dark)
        #expect(dialog.bounds.contains(dialog.card.frame))
        #expect(dialog.buttons.map { $0.label.text } == ["Continuar sem os terminais", "Tentar de novo"])
        #expect(scene.window.firstResponder === dialog.buttons[0])
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === dialog.buttons[1])
        if escape { scene.esc() } else { scene.click(dialog.closeButton) }
        let notice = try await scene.notice(warning)
        #expect(scene.canvas.bounds.contains(notice.frame))
        #expect(notice.button?.label.text == "Tentar de novo")
        #expect(scene.canvas.frameViews.isEmpty && !scene.service.shells[0].terminated)
    }

    @Test func theCrashQuestionHidesWorktreesUntilItLeaves() async throws {
        let scene = Scene()
        await start(scene)
        defer { scene.controller.shutDown() }
        let area = AreaDisplay(
            id: UUID(), title: "feat/copy", isDetached: false, folder: "~/copy",
            areaFrame: CGRect(x: 60, y: 160, width: 400, height: 200), isEmpty: false, isHighlighted: false
        )
        scene.canvas.show(areas: [area])
        let view = try #require(scene.canvas.areaViews.first)
        #expect(!view.isHiddenOrHasHiddenAncestor)
        let content = DialogContent.repeatedCrash(2, project: "tmp", running: false)
        scene.canvas.show(dialog: DialogView(content, theme: .light) { _ in })
        scene.canvas.show(areas: [area])
        #expect(view.isHiddenOrHasHiddenAncestor)
        scene.canvas.show(dialog: nil)
        #expect(!view.isHiddenOrHasHiddenAncestor)
    }

    @Test func thirdCrashAndLongNameUseTwoLinesAndKeepTheWholeNameForVoiceOver() async throws {
        let (scene, _) = try await repeated()
        scene.click(try await scene.dialog(title).confirmButton)
        try #require(await waitUntil { scene.canvas.frameViews.first?.isAttached == true })
        let next = await lose(scene)
        defer { next.controller.shutDown() }
        #expect(try await next.dialog(title).text.text == "Aconteceu 3 vezes seguidas em tmp.")
        let name = String(repeating: "pedidos-e-entregas-", count: 10)
        let dialog = DialogView(.repeatedCrash(3, project: name, running: false), theme: .dark) { _ in }
        dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
        dialog.layoutSubtreeIfNeeded()
        #expect(dialog.text.lineCount(forWidth: dialog.text.frame.width) == 2)
        #expect(dialog.text.accessibilityValue() as? String == "Aconteceu 3 vezes seguidas em \(name).")
        #expect(dialog.text.frame.maxY <= dialog.secondary.frame.minY)
        #expect(dialog.bounds.contains(dialog.card.frame))
    }

    @Test func newTerminalsAndUndoSurviveTheWarningAndRestoration() async throws {
        let (scene, old) = try await repeated()
        scene.esc()
        _ = try await scene.notice(warning)
        let fresh = try await scene.open(at: 550, 420)
        let before = fresh.frame
        scene.dragAndDrop(scene.header(fresh), by: -60, -40)
        #expect(fresh.frame != before && scene.notice == warning)
        scene.shortcut("Desfazer")
        #expect(fresh.frame == before && scene.notice == warning)
        scene.dragAndDrop(scene.header(fresh), by: -50, -30)
        let moved = fresh.frame
        let closed = try await scene.open(at: 240, 180)
        scene.click(closed.closeButton)
        try #require(await waitUntil { scene.canvas.frameView(closed.id) == nil })
        scene.controller.shutDown()
        guard case .current(let saved) = scene.layoutFile.read() else {
            Issue.record("Missing layout")
            return
        }
        #expect(saved.nodes == [old, CanvasNode(terminal: fresh.id.value, frame: moved)])
        let next = Scene(service: scene.service, base: scene.base, loadingLimit: .seconds(60))
        await start(next)
        #expect(next.canvas.dialog == nil)
        _ = try await next.notice(warning)
        #expect(next.canvas.frameViews.map(\.id) == [fresh.id])
        next.window.performNoticeAction(nil)
        #expect(next.canvas.loading != nil)
        try #require(await waitUntil { next.canvas.loading == nil && next.canvas.frameViews.count == 2 })
        #expect(next.canvas.notice == nil)
        #expect(next.controller.document.nodes == saved.nodes)
        #expect(next.service.shells[0].typed.isEmpty && !next.service.shells[0].terminated)
        next.controller.shutDown()
        let restored = Scene(service: scene.service, base: scene.base)
        await start(restored)
        defer { restored.controller.shutDown() }
        #expect(restored.canvas.dialog == nil && restored.canvas.notice == nil)
        #expect(restored.controller.document.nodes == saved.nodes)
    }

    @Test func liveProgramsStayInBothQuitQuestionsAndTheNoticeChangesWhenTheyFinish() async throws {
        let (scene, _) = try await repeated(running: true)
        defer { scene.controller.shutDown() }
        let dialog = try await scene.dialog(title)
        #expect(dialog.secondary.text == "Os programas continuam rodando, mesmo sem aparecer aqui.")
        let shell = scene.service.shells[0]
        for attempt in 0...1 {
            let quit = scene.startQuitting()
            let question = try await scene.dialog("Encerrar o Nexo?")
            #expect(question.programList?.items.map(\.name) == ["build"])
            scene.esc()
            #expect(await quit.value == false)
            if attempt == 0 {
                _ = try await scene.dialog(title)
                scene.esc()
            }
            _ = try await scene.notice(running)
        }
        shell.inForeground = .shell
        shell.emit("done")
        _ = try await scene.notice(warning)
        #expect(!shell.terminated && scene.canvas.frameViews.isEmpty)
    }

    @Test func openingAFolderFromThePanelTakesPrecedenceOverTheUnansweredQuestion() async throws {
        let (scene, _) = try await repeated()
        defer { scene.controller.shutDown() }
        scene.picker.isOpen = true
        defer { scene.picker.isOpen = false }
        scene.window.switchProject(nil)
        try #require(scene.canvas.workspacePanel).model.onOpenFolder()
        #expect(scene.picker.questions.count == 1)
        #expect(scene.canvas.dialog == nil && scene.canvas.workspacePanel == nil)
        scene.picker.isOpen = false
        _ = try await scene.dialog(title)
        scene.picker.answers = [other.folder]
        scene.window.switchProject(nil)
        try #require(scene.canvas.workspacePanel).model.onOpenFolder()
        try #require(await waitUntil { scene.controller.document.id == other.id })
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        await scene.controller.enter(Scene.project)
        _ = try await scene.dialog(title)
    }

    @Test(arguments: [true, false])
    func anAvailableUpdateWaitsBehindRecoveryAndRemainsInTheMenu(useMenu: Bool) async throws {
        let engine = TestUpdater()
        engine.history.automatic = true
        engine.pause = .search
        defer { engine.clean() }
        let (scene, _) = try await repeated(updates: engine.flow)
        defer { scene.controller.shutDown() }
        scene.esc()
        _ = try await scene.notice(warning)
        try #require(await waitUntil { engine.paused })
        let notices = scene.controller.notices
        if useMenu { notices.notify(.noService) }
        engine.resume()
        try #require(await waitUntil { engine.flow.menuTitle == "Atualizar para o Nexo 1.2…" })
        let update = "O Nexo 1.2 está disponível."
        #expect(!scene.announcements.contains(update))
        if useMenu {
            #expect(scene.notice == CanvasNotice.noService.text)
            notices.dismiss(.noService)
            #expect(scene.notice == warning && engine.flow.canRunMenu)
            engine.flow.runMenu()
            scene.click(try await scene.dialog("Nexo 1.2 disponível").cancelButton)
            #expect(scene.notice == warning)
        } else {
            #expect(scene.notice == warning)
            scene.window.performNoticeAction(nil)
            _ = try await scene.notice(update)
            #expect(scene.announcements.filter { $0 == update }.count == 1)
        }
    }

    @Test func switchingProjectsDoesNotChooseAndAnUpdateWaitsForTheAnswer() async throws {
        let engine = TestUpdater()
        engine.history.automatic = false
        defer { engine.clean() }
        let (scene, _) = try await repeated(updates: engine.flow)
        defer { scene.controller.shutDown() }
        #expect(!scene.controller.canReviewUpdate && !engine.flow.canRunMenu)
        engine.flow.runMenu()
        #expect(engine.steps.isEmpty)
        scene.window.switchProject(nil)
        #expect(scene.canvas.workspacePanel != nil)
        scene.controller.closePanel()
        _ = try await scene.dialog(title)
        scene.window.switchProject(nil)
        await scene.controller.enter(other.id)
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        await scene.controller.enter(Scene.project)
        _ = try await scene.dialog(title)
        scene.esc()
        _ = try await scene.notice(warning)
        await scene.controller.enter(other.id)
        #expect(scene.canvas.notice == nil)
        await scene.controller.enter(Scene.project)
        _ = try await scene.notice(warning)
        #expect(scene.canvas.dialog == nil)
    }

    @Test(arguments: [true, false])
    func leavingWithoutAnsweringKeepsTheQuestion(systemExit: Bool) async throws {
        let (scene, _) = try await repeated()
        defer { scene.controller.shutDown() }
        #expect(await scene.controller.quit(systemExit: systemExit))
        let history = OpeningHistory(base: scene.base, boot: boot, clock: ManualClock())
        history.read()
        #expect(history.question(Scene.project) == 2)
    }

    @Test(arguments: [true, false])
    func updatingDoesNotDependOnWritingTheOpeningRecord(linked: Bool) async throws {
        let scene = Scene(), manager = FileManager.default
        defer { scene.controller.shutDown() }
        let folder = scene.base.appending(path: "openings")
        let target = scene.base.appending(path: "target")
        let record = folder.appending(path: "\(Scene.project.uuidString.lowercased()).json")
        let original = Data("unreadable".utf8)
        if linked {
            try manager.createDirectory(at: target, withIntermediateDirectories: true)
            try manager.createSymbolicLink(at: folder, withDestinationURL: target)
        } else {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try original.write(to: record)
            try #require(chmod(record.path, 0) == 0)
        }
        defer { if !linked { chmod(record.path, 0o600) } }
        await start(scene)
        _ = try await scene.open()
        #expect(await scene.controller.saveForUpdate(UpdateLoss()) == .ended)
        #expect(scene.service.shells.first?.terminated == true)
        if linked {
            #expect(try manager.contentsOfDirectory(atPath: target.path).isEmpty)
        } else {
            try #require(chmod(record.path, 0o600) == 0)
            #expect(try Data(contentsOf: record) == original)
        }
    }

    @Test func leavingForAnUpdateSavesTheChoice() async throws {
        let (scene, old) = try await repeated()
        defer { scene.controller.shutDown() }
        scene.esc()
        _ = try await scene.notice(warning)
        #expect(await scene.controller.saveForUpdate(UpdateLoss()) == .ended)
        let history = OpeningHistory(base: scene.base, boot: boot, clock: ManualClock())
        history.read()
        #expect(history.question(Scene.project) == nil)
        #expect(history.kept(Scene.project) == [TerminalID(old.id)])
    }

    @Test func aLostServiceDuringRetryKeepsTheTerminalsForAnotherAttempt() async throws {
        let (scene, _) = try await repeated()
        defer { scene.controller.shutDown() }
        scene.esc()
        _ = try await scene.notice(warning)
        scene.window.performNoticeAction(nil)
        scene.controller.connection.lost()
        _ = try await scene.notice("Não foi possível iniciar o serviço do Nexo.")
        #expect(scene.canvas.loading == nil && scene.canvas.frameViews.isEmpty)
        scene.window.performNoticeAction(nil)
        _ = try await scene.notice(warning)
        #expect(scene.canvas.frameViews.isEmpty && !scene.service.shells[0].terminated)
    }
}
