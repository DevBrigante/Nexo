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
        let next = Scene(service: scene.service, base: scene.base)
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
