import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
import NexoStorage
import NexoTestSupport
@testable import NexoUI
import NexoUpdate
import Synchronization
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
        let items = NexoApp.menu(channel: .production).items.first?.submenu?.items ?? []
        #expect(items.filter { !$0.isSeparatorItem }.map(\.title)
            == ["Sobre o Nexo", "Conexão entre agentes…", "Enviar feedback…", "Ocultar Nexo", "Encerrar Nexo"])
        #expect(scene.controller.updates == nil && scene.canvas.dialog == nil)
        // Without a configured public key (such as the default build or tests), the real updater stays disabled.
        #expect(NexoApp.makeUpdates(channel: .production) == nil)
        #expect(NexoApp.makeUpdates(channel: .staging) == nil)
        #expect(NexoApp.makeUpdates(channel: .debug) == nil)
    }

    @Test(arguments: AppChannel.allCases)
    func `only the production channel shows update items after about and before hide and quit`(channel: AppChannel) throws {
        let engine = TestUpdater()
        defer { engine.clean() }
        let menu = try #require(NexoApp.menu(channel: channel, updates: engine.flow).items.first?.submenu)
        #expect(menu.title == channel.name)
        let titles = menu.items.map { $0.isSeparatorItem ? "" : $0.title }
        if channel == .production {
            #expect(titles == [
                "Sobre o Nexo", "",
                "Buscar atualizações…", "Buscar atualizações automaticamente", "",
                "Conexão entre agentes…", "Enviar feedback…", "",
                "Ocultar Nexo", "", "Encerrar Nexo",
            ])
            #expect(NexoApp.updates(for: channel, engine.flow) === engine.flow)
        } else {
            #expect(titles == [
                "Sobre o \(channel.name)", "",
                "Conexão entre agentes…", "Enviar feedback…", "",
                "Ocultar \(channel.name)", "", "Encerrar \(channel.name)",
            ])
            #expect(NexoApp.updates(for: channel, engine.flow) == nil)
        }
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
        let menu = try #require(NexoApp.menu(channel: .production, updates: engine.flow).items.first?.submenu)
        let command = menu.items[2], automatic = menu.items[3]
        #expect(command.title == "Buscar atualizações…" && automatic.state == .off)
        #expect(automatic.title == "Buscar atualizações automaticamente")
        engine.pause = .search
        menu.performActionForItem(at: 3)
        try #require(await waitUntil { engine.paused })
        #expect(automatic.state == .on && command.title == "Cancelar atualização")
        #expect(scene.canvas.notice == nil)
        engine.resume()
        _ = try await scene.notice("O Nexo 1.2 está disponível.")
        #expect(command.title == "Atualizar para o Nexo 1.2…")
        menu.performActionForItem(at: 2)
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
        #expect(shells.allSatisfy { $0.terminated })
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
        try #require(await waitUntil { service.requests.contains { if case .quit(_, _, true, _) = $0 { true } else { false } } })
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
        try DataStore(base: scene.base, appVersion: DataStore.initialAppVersion).openWindow().close()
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

    @Test func `updates stay idle and keep the installation receipt until data opens`() async throws {
        let engine = TestUpdater(), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); engine.clean() }
        engine.history.automatic = true
        engine.history.record(from: "1.0", to: "1.1")
        let scene = Scene(updates: engine.flow)
        defer { scene.controller.shutDown() }
        scene.controller.environment.openData = { _, _, _ in
            _ = gate.wait(timeout: .now() + .seconds(30))
            throw DataStore.Problem.newer
        }
        let opening = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.isOpeningData })
        #expect(engine.flow.state == .opening && engine.steps.isEmpty)
        #expect(scene.canvas.notice == nil && scene.canvas.dialog == nil)
        #expect(engine.history.defaults.data(forKey: "updates.receipt") != nil)
        gate.signal()
        let dialog = try await scene.dialog("Estes dados são de uma versão mais nova")
        scene.click(dialog.cancelButton)
        await opening.value
        #expect(scene.quitRequests == 1 && engine.flow.state == .opening && engine.steps.isEmpty)
        #expect(scene.canvas.notice == nil)
        #expect(engine.history.takeOutcome(current: "1.1") == .updated)
    }

    @Test(arguments: [false, true])
    func `quitting before data opens follows data safety without waiting for updates or installing`(
        systemExit: Bool
    ) async throws {
        let engine = TestUpdater(), gate = DispatchSemaphore(value: 0), clock = ManualClock()
        defer { gate.signal(); engine.clean() }
        engine.history.automatic = true
        let scene = Scene(updates: engine.flow)
        defer { scene.controller.shutDown() }
        scene.controller.environment.silenceClock = clock
        let open = scene.controller.environment.openData
        scene.controller.environment.openData = { base, version, willCapture in
            _ = gate.wait(timeout: .now() + .seconds(30))
            return try open(base, version, willCapture)
        }
        engine.flow.runMenu()
        let opening = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.isOpeningData })
        if systemExit {
            #expect(await scene.controller.quit(systemExit: true))
            #expect(scene.canvas.dialog == nil)
        } else {
            let quitting = scene.startQuitting()
            try #require(await waitUntil { clock.waits == [.seconds(60)] })
            clock.advance(by: .seconds(60))
            let dialog = try await scene.dialog("O serviço do Nexo não respondeu")
            scene.click(dialog.buttons[1])
            #expect(await quitting.value)
        }
        gate.signal()
        await opening.value
        #expect(engine.flow.state == .leaving && engine.installed.isEmpty && engine.steps.isEmpty)
    }

    @Test func `quitting during data opening with running programs asks about them and never installs`() async throws {
        let engine = TestUpdater(), service = TestService(), gate = DispatchSemaphore(value: 0), clock = ManualClock()
        defer { gate.signal(); engine.clean() }
        let first = Scene(service: service)
        await first.controller.start()
        _ = try await first.open()
        service.shells[0].inForeground = .program(name: "vim", agent: nil)
        first.controller.shutDown()

        engine.history.automatic = false
        let scene = Scene(service: service, base: first.base, updates: engine.flow)
        defer { scene.controller.shutDown() }
        scene.controller.environment.silenceClock = clock
        let open = scene.controller.environment.openData
        scene.controller.environment.openData = { base, version, willCapture in
            _ = gate.wait(timeout: .now() + .seconds(30))
            return try open(base, version, willCapture)
        }
        let opening = Task { await scene.controller.start() }
        let quitting = scene.startQuitting()
        try #require(await waitUntil { clock.waits == [.seconds(60)] })
        gate.signal()
        let dialog = try await scene.dialog("Encerrar o Nexo?")
        #expect(dialog.text.text == "Em execução  ·  1 programa")
        #expect(dialog.programItems.map(\.name) == ["vim"])
        scene.click(dialog.cancelButton)
        #expect(await quitting.value == false)
        await opening.value
        #expect(engine.installed.isEmpty && !service.shells[0].terminated)
    }

    @Test func `system exit shares one time limit across update saving and service shutdown`() async throws {
        let engine = TestUpdater(), service = RestartingService(), clock = ManualClock()
        engine.history.automatic = false
        let scene = Scene(service: service.current, updates: engine.flow, connect: service.connect)
        defer { service.holdsSave = false; scene.controller.shutDown(); engine.clean() }
        await scene.controller.start()
        let frame = try await scene.open()
        try #require(await waitUntil { service.text(frame.id) != nil })
        service.holdsSave = true
        service.mutesSystemExit = true
        try await begin(engine, in: scene)
        try #require(await waitUntil { service.requests.contains { if case .quit(_, _, true, _) = $0 { true } else { false } } })
        let paths = [service.folder.path, service.folder.path + "/text"]
        paths.forEach { chmod($0, 0o500) }
        defer { paths.forEach { chmod($0, 0o700) } }
        service.current.shells[0].emit("changed")
        try #require(await waitUntil { frame.text.contains("changed") })

        let delegate = NexoApp.AppDelegate()
        delegate.controller = scene.controller
        scene.controller.environment.systemExitClock = clock
        scene.controller.environment.systemExitLimit = .milliseconds(2500)
        var ready = false
        #expect(delegate.reply(systemExit: true) { ready = true } == .terminateLater)
        try #require(await waitUntil { clock.waits == [.milliseconds(2500)] })
        clock.advance(by: .milliseconds(1500))
        #expect(!ready)
        service.holdsSave = false
        try #require(await waitUntil { service.requests.contains(.systemExit) && clock.waits == [.milliseconds(1000)] })
        #expect(!ready && scene.canvas.dialog == nil && engine.installed.isEmpty)
        clock.advance(by: .milliseconds(999))
        try #require(await waitUntil { clock.waits == [.milliseconds(1)] })
        #expect(!ready)
        clock.advance(by: .milliseconds(1))
        try #require(await waitUntil { clock.waits.isEmpty && ready })
        #expect(scene.canvas.dialog == nil && engine.installed.isEmpty)
    }

    @Test func `update shutdown requires open data and releases the data lock before handing off to the installer`() async throws {
        let engine = TestUpdater()
        engine.history.automatic = false
        let scene = Scene(updates: engine.flow)
        defer { scene.controller.shutDown(); engine.clean() }
        #expect(await scene.controller.saveForUpdate(UpdateLoss()) == .failed)
        #expect(scene.service.connections == 0 && engine.installed.isEmpty)

        await scene.controller.start()
        _ = try await scene.open()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: scene.folder.path)
        defer { chmod(scene.folder.path, 0o700) }
        _ = try await scene.open()
        try await begin(engine, in: scene)
        let failed = try await scene.dialog("Não foi possível salvar os terminais")
        #expect(scene.service.shells.allSatisfy { !$0.terminated } && engine.installed.isEmpty)
        chmod(scene.folder.path, 0o700)
        #expect(throws: DataStore.Problem.self) {
            try DataStore(base: scene.base, appVersion: "2.0.0", format: 2).openWindow().close()
        }

        engine.pause = .install
        scene.click(failed.confirmButton)
        try #require(await waitUntil { engine.paused })
        #expect(scene.service.shells.allSatisfy(\.terminated) && engine.installed == engine.packages)
        if case .current(let saved) = scene.layoutFile.read() {
            #expect(saved.nodes.count == 2)
        } else {
            Issue.record("expected saved layout before install")
        }
        let next = try DataStore(base: scene.base, appVersion: "2.0.0", format: 2).openWindow()
        try next.close()
        engine.resume()
        try #require(await waitUntil { scene.quitRequests == 1 })
        #expect(await scene.controller.quit())
    }

    enum RetryCause: CaseIterable { case dataError, otherVersion }

    @Test(arguments: RetryCause.allCases)
    func `retrying after an opening failure or another service version resumes updates once`(cause: RetryCause) async throws {
        let engine = TestUpdater()
        defer { engine.clean() }
        engine.history.automatic = true
        engine.history.record(from: "1.0", to: "1.1")
        let scene = Scene(noticeDuration: .seconds(60), updates: engine.flow)
        defer { scene.controller.shutDown() }

        switch cause {
        case .dataError:
            let problems = Mutex<[DataStore.Problem]>([.unreadable, .openingNoSpace])
            scene.controller.environment.openData = { base, version, willCapture in
                if let problem = problems.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { throw problem }
                return try DataStore(base: base, appVersion: version).openWindow(willCapture: willCapture)
            }
            let starting = Task { await scene.controller.start() }
            for _ in 0..<2 {
                let dialog = try await scene.dialog("Não foi possível abrir os dados do Nexo")
                #expect(engine.flow.state == .opening && engine.steps.isEmpty && scene.canvas.notice == nil)
                scene.click(dialog.confirmButton)
            }
            await starting.value
        case .otherVersion:
            let clock = ManualClock(), peers = Mutex<[Channel]>([])
            defer { peers.withLock { $0.forEach { $0.close() } } }
            let lock = try DataStore(base: scene.base, appVersion: "0.1.0").openService()
            defer { try? lock.close() }
            scene.controller.environment.silenceClock = clock
            scene.controller.environment.openData = { base, _, willCapture in
                try DataStore(base: base, appVersion: "0.2.0", format: 2).openWindow(willCapture: willCapture)
            }
            scene.controller.environment.connectIfRunning = {
                let (windowSide, serviceSide) = try TestService.pair()
                peers.withLock { $0.append(serviceSide) }
                return windowSide
            }
            let starting = Task { await scene.controller.start() }
            try #require(await waitUntil { clock.waits == [.seconds(3)] })
            clock.advance(by: .seconds(3))
            await starting.value
            let first = try await scene.notice(CanvasNotice.otherVersion.text)
            #expect(engine.flow.state == .opening && engine.steps.isEmpty)
            #expect(engine.history.defaults.data(forKey: "updates.receipt") != nil)

            scene.click(try #require(first.button))
            try #require(await waitUntil { clock.waits == [.seconds(3)] })
            clock.advance(by: .seconds(3))
            let second = try await scene.notice(CanvasNotice.otherVersion.text)
            #expect(engine.flow.state == .opening && engine.steps.isEmpty)
            #expect(engine.history.defaults.data(forKey: "updates.receipt") != nil)

            try lock.close()
            scene.click(try #require(second.button))
        }

        _ = try await scene.notice("O Nexo foi atualizado para a versão 1.1.")
        #expect(engine.steps.isEmpty)
        scene.controller.notices.dismissTemporary()
        _ = try await scene.notice("O Nexo 1.2 está disponível.")
        #expect(engine.steps == [.search])
    }

    private func dataSnapshot(_ root: URL) throws -> [String: Data] {
        let base = root.standardizedFileURL.path
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [:] }
        var files: [String: Data] = [:]
        for case let url as URL in items {
            guard try url.resourceValues(forKeys: Set(keys)).isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            let relative = path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path
            files[relative] = try Data(contentsOf: url)
        }
        return files
    }

    @Test func `data files stay byte identical across camera movement and shutdown after update lock release`() async throws {
        let engine = TestUpdater(), clock = ManualClock()
        engine.history.automatic = false
        let scene = Scene(updates: engine.flow)
        defer { scene.controller.shutDown(); engine.clean() }
        await scene.controller.start()
        _ = try await scene.open()

        engine.pause = .install
        try await begin(engine, in: scene)
        try #require(await waitUntil { engine.paused })

        let before = try dataSnapshot(scene.base)
        try #require(!before.isEmpty)
        scene.controller.environment.cameraSaveClock = clock
        scene.canvas.onCamera?(.pan(CGSize(width: 120, height: 80)))
        try #require(await waitUntil { clock.waits == [.milliseconds(500)] && scene.controller.hasPendingCameraSave })
        clock.advance(by: .milliseconds(500))
        try #require(await waitUntil { !scene.controller.hasPendingCameraSave })
        #expect(try dataSnapshot(scene.base) == before)

        scene.controller.shutDown()
        #expect(try dataSnapshot(scene.base) == before)
        engine.resume()
    }

    @Test func `a folder choice arriving after update shutdown neither reconnects nor changes data`() async throws {
        let engine = TestUpdater(), other = TestFolder.new()
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: other); engine.clean() }
        engine.history.automatic = false
        let scene = Scene(updates: engine.flow)
        defer { scene.controller.shutDown() }
        await scene.controller.start()
        _ = try await scene.open()

        scene.picker.isOpen = true
        scene.picker.answers = [other.path]
        let choosing = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { !scene.picker.questions.isEmpty })

        let connectionsBefore = scene.service.connections
        #expect(await scene.controller.saveForUpdate(UpdateLoss()) == .ended)
        let openItem = try #require(NexoApp.menu().item(withTitle: "Projeto")?.submenu?.item(withTitle: "Abrir pasta…"))
        #expect(!scene.window.validateMenuItem(openItem))
        let before = try dataSnapshot(scene.base)

        scene.picker.isOpen = false
        await choosing.value
        #expect(await scene.controller.connection.connect() == nil)
        #expect(scene.service.connections == connectionsBefore)
        #expect(scene.controller.list.workspaces.map(\.id) == [Scene.project])
        #expect(try dataSnapshot(scene.base) == before)
    }

    @Test func `retrying the service after data already opened resumes updates when the project settles`() async throws {
        let engine = TestUpdater(), service = RestartingService()
        defer { engine.clean() }
        service.isDown = true
        let scene = Scene(service: service.current, timeout: .milliseconds(200), updates: engine.flow, connect: service.connect)
        defer { scene.controller.shutDown() }
        await scene.controller.start()
        let notice = try await scene.notice(CanvasNotice.noService.text)
        #expect(engine.flow.state == .idle && scene.canvas.dialog == nil)
        service.isDown = false
        scene.click(try #require(notice.button))
        _ = try await scene.dialog("Buscar atualizações automaticamente?")
        #expect(engine.flow.state == .ask)
    }

    @Test func `the automatic update preference stays disabled until data opens`() async throws {
        let engine = TestUpdater(), gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); engine.clean() }
        engine.history.automatic = true
        let menu = try #require(NexoApp.menu(channel: .production, updates: engine.flow).items.first?.submenu)
        let automatic = menu.items[3]
        let validator = try #require(automatic.target as? NSMenuItemValidation)

        let scene = Scene(updates: engine.flow)
        defer { scene.controller.shutDown() }
        let open = scene.controller.environment.openData
        scene.controller.environment.openData = { base, version, willCapture in
            _ = gate.wait(timeout: .now() + .seconds(30))
            return try open(base, version, willCapture)
        }
        let opening = Task { await scene.controller.start() }
        try #require(await waitUntil { scene.canvas.isOpeningData })
        #expect(!validator.validateMenuItem(automatic))
        #expect(automatic.state == .off)
        engine.flow.choose(automatic: false)
        #expect(engine.history.automatic == true)

        gate.signal()
        await opening.value
        #expect(validator.validateMenuItem(automatic))
        #expect(automatic.state == .on)
        menu.performActionForItem(at: 3)
        #expect(engine.history.automatic == false && automatic.state == .off)
    }

    @Test func `a tampered package rejected during verify keeps the service and running terminals alive`() async throws {
        let engine = TestUpdater(), scene = await start(engine)
        defer { scene.controller.shutDown(); engine.clean() }
        _ = try await scene.open()
        scene.service.shells[0].inForeground = .program(name: "vim", agent: nil)
        engine.failure = (.verify, .badPackage)

        try await begin(engine, in: scene)
        let notice = try await scene.notice("Não foi possível preparar o Nexo 1.2.")
        #expect(engine.discarded == engine.packages)
        #expect(engine.installed.isEmpty)
        #expect(scene.quitRequests == 0)
        #expect(!scene.service.shells[0].terminated)

        scene.click(try #require(notice.button))
        let details = try await scene.dialog("O pacote não passou na conferência")
        #expect(details.text.text == "Nada foi instalado. O Nexo continua na versão 1.1.")
        #expect(!scene.service.shells[0].terminated)
    }
}
