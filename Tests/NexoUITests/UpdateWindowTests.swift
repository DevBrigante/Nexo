import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoUI
import NexoUpdate
import Testing

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct UpdateWindowTests {
    private func start(_ engine: TestUpdater) async -> Scene {
        engine.history.automatic = false
        let scene = Scene(updates: engine.flow)
        await scene.controller.start()
        return scene
    }

    private func begin(_ engine: TestUpdater, in scene: Scene) async throws {
        engine.flow.runMenu()
        let offer = try await scene.dialog("Nexo 1.2 disponível")
        #expect(scene.window.firstResponder === offer.cancelButton)
        scene.click(offer.confirmButton)
    }

    @Test func `without an engine the app has neither update command nor prompt`() async {
        let scene = Scene()
        await scene.controller.start()
        defer { scene.controller.shutDown() }
        let items = NexoApp.menu().items.first?.submenu?.items ?? []
        #expect(items.map(\.title) == ["Ocultar Nexo", "", "Encerrar Nexo"])
        #expect(scene.controller.updates == nil && scene.canvas.dialog == nil)
    }

    @Test func `first project asks once and the menu follows the stored choice and active operation`() async throws {
        let engine = TestUpdater()
        defer { engine.clean() }
        let scene = Scene(projects: nil, updates: engine.flow)
        await scene.controller.start()
        defer { scene.controller.shutDown() }
        #expect(scene.canvas.dialog == nil && engine.steps.isEmpty)
        scene.picker.answers = [scene.home]
        await scene.controller.chooseFolder()
        let ask = try await scene.dialog("Buscar atualizações automaticamente?")
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === ask.confirmButton)
        scene.esc()
        #expect(engine.history.automatic == false && engine.steps.isEmpty)
        let menu = try #require(NexoApp.menu(updates: engine.flow).items.first?.submenu)
        let command = menu.items[0], automatic = menu.items[1]
        #expect(command.title == "Buscar atualizações…" && automatic.state == .off)
        #expect(automatic.title == "Buscar atualizações automaticamente")
        engine.pause = .search
        menu.performActionForItem(at: 1)
        try #require(await waitUntil { engine.paused })
        #expect(automatic.state == .on && command.title == "Cancelar atualização")
        #expect(scene.canvas.notice == nil)
        engine.resume()
        _ = try await scene.notice("O Nexo 1.2 está disponível.")
        #expect(command.title == "Atualizar para o Nexo 1.2…")
        menu.performActionForItem(at: 0)
        scene.click(try await scene.dialog("Nexo 1.2 disponível").cancelButton)
        #expect(scene.canvas.dialog == nil && engine.packages.isEmpty)
    }

    @Test func `a queued menu search waits for the success notice to leave the canvas`() async throws {
        let engine = TestUpdater()
        engine.history.automatic = false
        engine.history.record(from: "1.0", to: "1.1")
        let scene = Scene(noticeDuration: .seconds(60), updates: engine.flow)
        defer { scene.controller.shutDown(); engine.clean() }
        engine.flow.runMenu()
        await scene.controller.start()
        _ = try await scene.notice("O Nexo foi atualizado para a versão 1.1.")
        #expect(engine.steps.isEmpty)
        scene.controller.notices.dismissTemporary()
        _ = try await scene.dialog("Nexo 1.2 disponível")
        #expect(engine.steps == [.search])
    }

    @Test func `cancelling the folder picker without a project reveals a pending update`() async throws {
        let engine = TestUpdater()
        engine.history.automatic = false
        let scene = Scene(projects: nil, updates: engine.flow)
        defer { scene.controller.shutDown(); engine.clean() }
        await scene.controller.start()
        scene.picker.isOpen = true
        let picking = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { !scene.picker.questions.isEmpty })
        engine.flow.runMenu()
        try #require(await waitUntil { if case .found = engine.flow.state { true } else { false } })
        #expect(scene.canvas.dialog == nil)
        scene.picker.isOpen = false
        await picking.value
        _ = try await scene.dialog("Nexo 1.2 disponível")
    }

    @Test(arguments: [TestUpdater.Step.search, .download, .verify])
    func `notice actions cancel each operation without taking terminal focus`(step: TestUpdater.Step) async throws {
        let engine = TestUpdater(), scene = await start(engine)
        defer { scene.controller.shutDown(); engine.clean() }
        let frame = try await scene.open()
        scene.click(frame.enlargeButton)
        try #require(scene.canvas.enlarged === frame)
        engine.pause = step
        if step == .search { engine.flow.runMenu() } else { try await begin(engine, in: scene) }
        try #require(await waitUntil { engine.paused })
        #expect(frame.isFocused)
        if step == .download {
            let board = scene.controller.notices
            let before = scene.announcements
            engine.progress?(7_000_000, 18_000_000)
            #expect(scene.announcements == before)
            board.notifyForAMoment(.textNotSaved)
            #expect(scene.announcements == before)
            #expect(scene.canvas.notice?.notice == .update(.downloading("1.2", received: 7_000_000, total: 18_000_000)))
            board.notify(.layoutNotSaved)
            engine.progress?(8_000_000, 18_000_000)
            #expect(scene.canvas.notice?.notice == .layoutNotSaved && frame.isFocused)
            #expect(engine.flow.menuTitle == "Cancelar atualização")
            board.dismiss(.layoutNotSaved)
            _ = try await scene.notice("Baixando o Nexo 1.2…  8 de 18 MB")
        }
        let cancel = try #require(scene.canvas.notice?.button)
        #expect(cancel.label.text == "Cancelar")
        if step == .download {
            let point = scene.center(cancel)
            scene.mouse(.leftMouseDown, point.x, point.y)
            for mb in 9...12 {
                engine.progress?(Int64(mb) * 1_000_000, 18_000_000)
                #expect(scene.canvas.notice?.button === cancel)
                #expect(scene.canvas.notice?.text.accessibleText == "Baixando o Nexo 1.2…  \(mb) de 18 MB")
            }
            scene.mouse(.leftMouseUp, point.x, point.y)
        } else { scene.click(cancel) }
        engine.resume()
        try #require(await waitUntil { engine.resumed == 1 })
        #expect(engine.flow.state == .idle && frame.isFocused)
        #expect(scene.canvas.enlarged === frame && engine.installed.isEmpty)
        if step == .download {
            #expect(scene.canvas.notice?.notice == .textNotSaved)
            #expect(scene.announcements.last == CanvasNotice.textNotSaved.text)
        }
    }

    @Test func `an idle command line defers for recent keys but never asks to stop a program`() async throws {
        let engine = TestUpdater(), scene = await start(engine)
        defer { scene.controller.shutDown(); engine.clean() }
        let frame = try await scene.open(), instant = ContinuousClock.now
        engine.flow.now = { instant }
        engine.pause = .download
        try await begin(engine, in: scene)
        try #require(await waitUntil { engine.paused && frame.isFocused })
        scene.key("a", code: 0)
        try #require(await waitUntil { scene.service.shells[0].typed.contains("a") })
        engine.resume()
        let ready = try await scene.notice("O Nexo 1.2 está pronto para instalar.")
        #expect(!scene.service.shells[0].terminated && frame.isFocused)
        scene.click(try #require(ready.button))
        try #require(await waitUntil { scene.quitRequests == 1 })
        #expect(scene.service.shells[0].terminated && engine.installed == engine.packages)
        #expect(await scene.controller.quit())
    }

    @Test func `a download survives another project and another question then rechecks every program`() async throws {
        let engine = TestUpdater()
        engine.history.automatic = false
        let other = Workspace(id: UUID(), folder: "/private")
        let scene = Scene(projects: [Workspace(id: Scene.project, folder: Scene.home), other], updates: engine.flow)
        defer { scene.controller.shutDown(); engine.clean() }
        await scene.controller.start()
        _ = try await scene.open()
        engine.pause = .download
        try await begin(engine, in: scene)
        try #require(await waitUntil { engine.paused })
        await scene.controller.enter(other.id)
        try #require(scene.controller.document.id == other.id)
        let frame = try await scene.open()
        let shells = scene.service.shells
        shells[1].inForeground = .program(name: "vim", agent: nil)
        scene.click(frame.closeButton)
        let close = try await scene.dialog("Fechar este terminal?")
        engine.resume()
        try #require(await waitUntil { if case .waiting = engine.flow.state { true } else { false } })
        #expect(scene.canvas.dialog === close)
        scene.esc()
        let first = try await scene.dialog("Encerrar tudo e atualizar?")
        #expect(first.programItems.map(\.name) == ["vim"])
        shells[0].job = .program(name: "npm", agent: nil)
        scene.click(first.confirmButton)
        try #require(await waitUntil { scene.canvas.dialog?.programItems.count == 2 })
        let second = try await scene.dialog("Encerrar tudo e atualizar?")
        #expect(second.programItems.map(\.name) == ["npm", "vim"])
        #expect(shells.allSatisfy { !$0.terminated })
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === second.confirmButton)
        scene.click(second.closeButton)
        #expect(engine.installed.isEmpty)
        let quitting = scene.startQuitting()
        let ordinary = try await scene.dialog("Encerrar o Nexo?")
        #expect(ordinary.titles == ["Cancelar", "Deixar rodando", "Encerrar tudo"])
        scene.esc()
        #expect(await quitting.value == false)
        #expect(engine.installed.isEmpty && shells.allSatisfy { !$0.terminated })
        try await begin(engine, in: scene)
        scene.click(try await scene.dialog("Encerrar tudo e atualizar?").confirmButton)
        try #require(await waitUntil { scene.quitRequests == 1 })
        #expect(engine.packages.count == 1 && engine.installed == engine.packages)
        #expect(shells.allSatisfy(\.terminated))
    }

    @Test(arguments: [true, false])
    func `ordinary quit only releases a download after consent`(stay: Bool) async throws {
        let engine = TestUpdater(), scene = await start(engine)
        defer { scene.controller.shutDown(); engine.clean() }
        _ = try await scene.open()
        scene.service.shells[0].job = .program(name: "vim", agent: nil)
        engine.pause = .download
        try await begin(engine, in: scene)
        try #require(await waitUntil { engine.paused })
        let quitting = scene.startQuitting()
        let dialog = try await scene.dialog("Encerrar o Nexo?")
        #expect(engine.discarded.isEmpty)
        if stay {
            engine.resume()
            try #require(await waitUntil { if case .waiting = engine.flow.state { true } else { false } })
            #expect(scene.canvas.dialog === dialog && engine.installed.isEmpty)
            scene.esc()
            #expect(await quitting.value == false)
            _ = try await scene.dialog("Encerrar tudo e atualizar?")
            #expect(engine.discarded.isEmpty && engine.packages.count == 1)
        } else {
            scene.click(dialog.confirmButton)
            #expect(await quitting.value)
            engine.resume()
            try #require(await waitUntil { engine.resumed == 1 })
            #expect(engine.discarded == engine.packages)
        }
        #expect(engine.installed.isEmpty)
    }

    enum Saving: CaseIterable { case succeeds, fails, silent }

    @Test(arguments: Saving.allCases)
    func `system exit waits within its budget for an update save and never installs`(saving: Saving) async throws {
        let engine = TestUpdater(), service = RestartingService()
        engine.history.automatic = false
        let scene = Scene(service: service.current, updates: engine.flow, connect: service.connect)
        defer { service.holdsSave = false; scene.controller.shutDown(); engine.clean() }
        await scene.controller.start()
        let frame = try await scene.open()
        try #require(await waitUntil { service.text(frame.id) != nil })
        service.holdsSave = true
        try await begin(engine, in: scene)
        try #require(await waitUntil { service.requests.contains { if case .quit(_, true, _) = $0 { true } else { false } } })
        let paths = [service.folder.path, service.folder.path + "/text"]
        defer { paths.forEach { chmod($0, 0o700) } }
        if saving == .fails {
            paths.forEach { chmod($0, 0o500) }
            service.current.shells[0].emit("changed")
            try #require(await waitUntil { frame.text.contains("changed") })
        }
        let delegate = NexoApp.AppDelegate()
        delegate.controller = scene.controller
        scene.controller.environment.systemExitLimit = saving == .silent ? .zero : .seconds(60)
        var ready = false
        #expect(delegate.reply(systemExit: true) { ready = true } == .terminateLater)
        #expect(!ready && engine.discarded == engine.packages)
        if saving != .silent { service.holdsSave = false }
        try #require(await waitUntil { ready })
        #expect(engine.installed.isEmpty && scene.canvas.dialog == nil)
        #expect(service.requests.contains(.systemExit) == (saving == .fails))
        if saving == .succeeds { #expect(service.current.shells[0].terminated) }
    }

    @Test(arguments: [TestUpdater.Step.download, .install])
    func `the system can always exit before and after service shutdown`(step: TestUpdater.Step) async throws {
        let engine = TestUpdater(), scene = await start(engine)
        defer { scene.controller.shutDown(); engine.clean() }
        _ = try await scene.open()
        engine.pause = step
        try await begin(engine, in: scene)
        try #require(await waitUntil { engine.paused })
        let delegate = NexoApp.AppDelegate()
        delegate.controller = scene.controller
        var ready = false
        #expect(delegate.reply(systemExit: true) { ready = true } == .terminateLater)
        try #require(await waitUntil { ready })
        engine.resume()
        try #require(await waitUntil { engine.resumed == 1 })
        #expect(scene.service.shells[0].terminated && scene.quitRequests == 0)
        #expect(engine.installed.count == (step == .install ? 1 : 0))
    }

    @Test func `ordinary quit works after a stalled install times out`() async throws {
        let engine = TestUpdater(), scene = await start(engine), clock = ManualClock()
        defer { scene.controller.shutDown(); engine.clean() }
        engine.flow.installClock = clock
        engine.pause = .install
        try await begin(engine, in: scene)
        try #require(await waitUntil { engine.paused && !clock.waits.isEmpty })
        #expect(await scene.controller.quit() == false)
        clock.advance(by: engine.flow.installLimit)
        try #require(await waitUntil { scene.quitRequests == 1 })
        #expect(await scene.controller.quit())
    }

    @Test func `a final inspection catches a changed program in the same terminal and new choices`() async throws {
        let engine = TestUpdater(), scene = await start(engine)
        defer { scene.controller.shutDown(); engine.clean() }
        let frame = try await scene.open(), shell = scene.service.shells[0]
        shell.inForeground = .program(name: "vim", agent: nil)
        let approved = try #require(await scene.controller.inspectUpdateLoss())
        #expect(approved.programs.first?.id == frame.id)
        shell.inForeground = .program(name: "node", agent: nil)
        let latest = try #require(await scene.controller.inspectUpdateLoss())
        let connection = scene.controller.connection
        let changed = await connection.endForUpdate(approved, within: .seconds(60)) { [] }
        #expect(changed == .changed(latest) && !shell.terminated)
        let deferred = await connection.endForUpdate(latest, within: .seconds(60), canEnd: { false }) { [] }
        #expect(deferred == .waiting && !shell.terminated)
        let deferredWhileChanged = await connection.endForUpdate(approved, within: .seconds(60), canEnd: { false }) { [] }
        #expect(deferredWhileChanged == .waiting && !shell.terminated)
        let conflict = UpdateLoss.Conflict(project: UUID(), branch: "timeout", choices: [Data([0]): .source])
        let again = await connection.endForUpdate(latest, within: .seconds(60)) { [conflict] }
        #expect(again == .changed(UpdateLoss(programs: latest.programs, conflicts: [conflict])))
        #expect(!shell.terminated && engine.installed.isEmpty)
    }

    enum Preserved: CaseIterable { case layout, list, session, damaged }

    @Test(arguments: Preserved.allCases)
    func `updates preserve the same read only files as ordinary quit`(kind: Preserved) async throws {
        let engine = TestUpdater(), service = RestartingService()
        engine.history.automatic = false
        let scene = Scene(service: service.current, updates: engine.flow, connect: service.connect)
        defer { scene.controller.shutDown(); engine.clean() }
        let file: URL
        switch kind {
        case .layout: file = scene.json
        case .list: file = scene.base.appending(path: "workspaces.json")
        case .session: file = service.folder.appending(path: "terminals.json")
        case .damaged:
            file = scene.json
            try scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: []))
            try FileManager.default.copyItem(at: file, to: file.appendingPathExtension("previous"))
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let contents = Data((kind == .damaged ? "{" : #"{"version":99,"groups":[]}"#).utf8)
        try contents.write(to: file)
        let opening = Task { await scene.controller.start() }
        if kind == .damaged { scene.click(try await scene.dialog("Layout indisponível").cancelButton) }
        await opening.value
        if kind != .list { _ = try await scene.open() }
        try await begin(engine, in: scene)
        try #require(await waitUntil { scene.quitRequests == 1 })
        #expect(scene.service.shells.allSatisfy(\.terminated) && engine.installed == engine.packages)
        #expect(try Data(contentsOf: file) == contents)
    }

    @Test func `a failed layout write checks the data volume before giving advice`() async throws {
        let engine = TestUpdater(), scene = await start(engine)
        defer { scene.controller.shutDown(); engine.clean() }
        _ = try await scene.open()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scene.folder.path)
        defer { chmod(scene.folder.path, 0o700) }
        _ = try await scene.open()
        scene.controller.environment.availableBytes = { _ in 0 }
        try await begin(engine, in: scene)
        let failed = try await scene.dialog("Não foi possível salvar os terminais")
        #expect(failed.secondary.text == "Libere espaço e tente de novo.")
        #expect(scene.service.shells.allSatisfy { !$0.terminated } && engine.installed.isEmpty)
    }

    @Test(arguments: [0, 100_000_000, nil] as [Int?])
    func `failed storage leaves the service live and retry asks about a new job`(bytes: Int?) async throws {
        let engine = TestUpdater(), service = RestartingService()
        engine.history.automatic = false
        let scene = Scene(service: service.current, updates: engine.flow, connect: service.connect)
        defer { scene.controller.shutDown(); engine.clean() }
        await scene.controller.start()
        let base = scene.base
        var measured: URL?
        scene.controller.environment.availableBytes = { measured = $0; return bytes }
        let frame = try await scene.open(), shell = service.current.shells[0]
        try #require(await waitUntil { service.text(frame.id) != nil })
        let paths = [service.folder.path, service.folder.path + "/text"]
        paths.forEach { chmod($0, 0o500) }
        defer { paths.forEach { chmod($0, 0o700) } }
        shell.emit("changed")
        try #require(await waitUntil { frame.text.contains("changed") })
        try await begin(engine, in: scene)
        let failed = try await scene.dialog("Não foi possível salvar os terminais")
        #expect(measured == base)
        #expect(failed.secondary.text == (bytes == 0 ? "Libere espaço e tente de novo." : "Tente de novo."))
        #expect(!shell.terminated && engine.installed.isEmpty)
        paths.forEach { chmod($0, 0o700) }
        shell.job = .program(name: "npm", agent: nil)
        scene.click(failed.confirmButton)
        let confirmation = try await scene.dialog("Encerrar tudo e atualizar?")
        #expect(confirmation.programItems.map(\.name) == ["npm"])
        #expect(!shell.terminated && engine.installed.isEmpty && engine.packages.count == 1)
    }
}
