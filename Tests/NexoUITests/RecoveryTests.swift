import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Synchronization
import Testing

/// Opens the terminals side by side, each one in the folder given.
@MainActor
private func open(
    _ folders: [String], in service: RestartingService, base: URL? = nil,
    projects: [Workspace] = [Workspace(id: Scene.project, folder: Scene.home)]
) async throws -> Scene {
    let scene = Scene(base: base, projects: projects, connect: service.connect)
    await scene.controller.start()
    for (index, folder) in folders.enumerated() {
        scene.drawArea(CGRect(x: 100 + CGFloat(index) * 200, y: 100, width: 360, height: 250))
        try #require(await waitUntil { scene.canvas.frameViews.count == index + 1 })
        let shell = service.current.shells[index]
        shell.folder = folder
        shell.emit("text \(index)")
        try #require(await waitUntil { scene.canvas.frameViews[index].text.contains("text \(index)") })
    }
    return scene
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ServiceStopTests {
    private let service = RestartingService()

    @Test func `the frames wait in their places, and the terminals come back with a new shell`() async throws {
        let scene = try await open(["/tmp", "/tmp"], in: service)
        // Whatever it read is saved, as when macOS ends it.
        let client = NexoClient(channel: try service.current.connect()) { _ in }
        #expect(try await client.request(.quit(confirmed: []), as: QuitResult.self) == .ended)
        let before = scene.canvas.frameViews, places = scene.controller.document
        service.isDown = true
        service.crash()
        let waiting = try await scene.notice("Reconectando…")
        #expect(waiting.button == nil)
        #expect(scene.canvas.frameViews == before)
        #expect(!before.contains { $0.isFocused })
        scene.key("a")
        scene.click(before[1].surface)
        scene.key("b")

        service.isDown = false
        let notice = try await scene.notice("O serviço parou. Os terminais voltaram com um shell novo.")
        #expect(notice.button?.label.text == "Voltar")
        let after = scene.canvas.frameViews
        #expect(after.map(\.id) == before.map(\.id) && after.map(\.frame) == before.map(\.frame))
        #expect(after.map(\.state.pid) == service.current.shells.map(\.pid))
        #expect(scene.controller.document == places)
        #expect(scene.layoutFile.read() == .current(places))
        #expect(await waitUntil { after[0].text.contains(/text 0\s+── Sessão restaurada  ·  \d\d:\d\d ─/) })
        // Only what is typed from now on goes to the new shell.
        #expect(after[1].isFocused)
        scene.key("c")
        #expect(await waitUntil { service.current.shells[1].typed == "c" })
        scene.click(try #require(notice.button))
        #expect(scene.canvas.notice == nil)
    }

    enum InUse: CaseIterable { case lost, canvas, clickedWhileWaiting, canvasClickedWhileWaiting, lostBehindQuestion }

    /// Two terminals, the second in front and with the keyboard until the person does something else.
    @Test(arguments: InUse.allCases)
    func `the keyboard comes back only to the terminal in use, and never to another`(inUse: InUse) async throws {
        let scene = try await open(["/tmp", "/tmp"], in: service)
        let ids = scene.canvas.frameViews.map(\.id), empty = CGPoint(x: 600, y: 500)
        #expect(scene.canvas.frameViews[1].isFocused)
        if inUse == .canvas { scene.click(at: empty) }
        var quitting: Task<Bool, Never>?
        if inUse == .lostBehindQuestion {
            service.current.shells[0].inForeground = .program(name: "npm", agent: nil)
            quitting = scene.startQuitting()
            _ = try await scene.dialog("Encerrar o Nexo?")
        }

        service.isDown = true
        let client = NexoClient(channel: try service.current.connect()) { _ in }
        #expect(try await client.request(.quit(confirmed: ids), as: QuitResult.self) == .ended)
        service.crash()
        _ = try await scene.notice("Reconectando…")
        let loses = inUse == .lost || inUse == .lostBehindQuestion
        if loses {
            let list = service.folder.appending(path: "terminals.json")
            let contents = try String(contentsOf: list, encoding: .utf8)
            try contents.replacing(ids[1].value.uuidString, with: "damaged").write(to: list, atomically: true, encoding: .utf8)
        }
        if inUse == .clickedWhileWaiting { scene.click(at: CGPoint(x: 140, y: 200)) }
        if inUse == .canvasClickedWhileWaiting { scene.click(at: empty) }
        scene.key("x")
        service.isDown = false
        #expect(await waitUntil {
            let pids = Set(service.current.shells.map(\.pid))
            return pids.count == (loses ? 1 : 2) && Set(scene.canvas.frameViews.map(\.state.pid)) == pids
        })
        if let quitting {
            scene.click(try #require(scene.canvas.dialog).cancelButton)
            #expect(await quitting.value == false)
        }

        let first = try #require(scene.canvas.frameView(ids[0]))
        #expect(scene.canvas.frameViews.filter(\.isFocused) == (inUse == .clickedWhileWaiting ? [first] : []))
        #expect(!first.keepsOutline)
        scene.key("y")
        // What was typed before would have arrived first.
        scene.click(first.surface)
        scene.key("z")
        let shell = try #require(service.current.shells.first { $0.pid == first.state.pid })
        #expect(await waitUntil { shell.typed.hasSuffix("z") })
        #expect(shell.typed == (inUse == .clickedWhileWaiting ? "yz" : "z"))
    }

    enum AfterDrawing: CaseIterable { case otherClicked, terminalInUseClicked, canvasClicked, nothing }

    /// Two terminals, the second in use, and a third one drawn while the service is away.
    @Test(arguments: AfterDrawing.allCases)
    func `a terminal drawn while it reconnects gets the keyboard only if the person chose nothing else`(
        gesture: AfterDrawing
    ) async throws {
        let scene = try await open(["/tmp", "/tmp"], in: service)
        let ids = scene.canvas.frameViews.map(\.id)
        service.isDown = true
        service.crash()
        _ = try await scene.notice("Reconectando…")
        scene.drawArea(CGRect(x: 700, y: 450, width: 300, height: 200))
        switch gesture {
        case .otherClicked: scene.click(at: CGPoint(x: 140, y: 200))
        case .terminalInUseClicked: scene.click(at: CGPoint(x: 600, y: 200))
        case .canvasClicked: scene.click(at: CGPoint(x: 600, y: 500))
        case .nothing: break
        }
        scene.key("x")
        service.isDown = false
        try #require(await waitUntil { scene.canvas.frameViews.count == 3 })

        let new = try #require(scene.canvas.frameViews.last)
        #expect(!ids.contains(new.id))
        let chosen: TerminalID? = switch gesture {
        case .otherClicked: ids[0]
        case .terminalInUseClicked: ids[1]
        case .canvasClicked: nil
        case .nothing: new.id
        }
        #expect(scene.canvas.frameViews.filter(\.isFocused).map(\.id) == [chosen].compactMap(\.self))
        scene.key("y")
        // What was typed before would have arrived first.
        for frameView in scene.canvas.frameViews {
            scene.click(frameView.surface)
            scene.key("z")
            let shell = try #require(service.current.shells.first { $0.pid == frameView.state.pid })
            #expect(await waitUntil { shell.typed.hasSuffix("z") })
            #expect(shell.typed == (frameView.id == chosen ? "yz" : "z"))
        }
    }

    @Test func `a second stop right after waits for a click`() async throws {
        let scene = try await open(["/tmp"], in: service)
        service.crash()
        _ = try await scene.notice("O serviço parou. Os terminais voltaram com um shell novo.")
        service.crash()
        let notice = try await scene.notice("Não foi possível iniciar o serviço do Nexo.")
        #expect(notice.button?.label.text == "Tentar de novo")
        try await Task.sleep(for: .milliseconds(200))
        #expect(service.current.connections == 0)
        #expect(scene.canvas.frameViews.count == 1)

        scene.click(try #require(notice.button))
        _ = try await scene.notice("O serviço parou. Os terminais voltaram com um shell novo.")
        #expect(service.current.connections == 1)
        // The click did not make it try by itself again.
        service.crash()
        _ = try await scene.notice("Não foi possível iniciar o serviço do Nexo.")
        #expect(service.current.connections == 0)
        // There is nothing to end, and nothing to ask.
        #expect(await scene.controller.quit())
        #expect(service.current.connections == 0)
    }

    /// Each time the service is killed, with only what it had saved by then.
    @Test func `after many stops in a row the terminals still have all their text, and nothing runs again`() async throws {
        let service = RestartingService(timing: .init(firstSave: .milliseconds(10), saveInterval: .milliseconds(10)))
        let scene = try await open(["/tmp", "/tmp"], in: service)
        scene.controller.environment.relapse = .seconds(600)
        let ids = scene.canvas.frameViews.map(\.id), places = scene.controller.document
        for round in 1...5 {
            for (index, id) in ids.enumerated() {
                // Folders are looked at together, so the shells may come back in another order.
                let pid = try #require(scene.canvas.frameView(id)).state.pid
                let shell = try #require(service.current.shells.first { $0.pid == pid })
                shell.emit("round \(round) of \(index)\r\n")
                try #require(await waitUntil { service.text(id)?.contains("round \(round) of \(index)") == true })
            }
            service.crash()
            if round > 1 {
                let notice = try await scene.notice("Não foi possível iniciar o serviço do Nexo.")
                #expect(service.current.connections == 0)
                #expect(scene.canvas.frameViews.map(\.id) == ids)
                scene.key("x")
                scene.click(try #require(notice.button))
            }
            _ = try await scene.notice("O serviço parou. Os terminais voltaram com um shell novo.")
            try #require(await waitUntil {
                let pids = Set(service.current.shells.map(\.pid))
                return pids.count == 2 && Set(scene.canvas.frameViews.map(\.state.pid)) == pids
            })
            #expect(service.current.connections == 1)
            #expect(scene.canvas.frameViews.map(\.id) == ids && scene.controller.document == places)
        }
        #expect(service.services.count == 6)
        for (index, id) in ids.enumerated() {
            let text = try #require(service.text(id))
            let found = text.matches(of: /round (\d) of (\d)/).map { "\($0.1) \($0.2)" }
            #expect(found == (1...5).map { "\($0) \(index)" })
        }
        #expect(service.services.flatMap(\.shells).allSatisfy { $0.typed.isEmpty })
    }

    /// As one that fails as soon as it starts.
    @Test func `a service that never gets to answer is given up, and tried again only by the person`() async throws {
        let service = service, dies = Mutex(false), attempts = Mutex(0)
        let scene = Scene(service: service.current) {
            guard dies.withLock({ $0 }) else { return try await service.connect() }
            attempts.withLock { $0 += 1 }
            let (windowSide, serviceSide) = try TestService.pair()
            serviceSide.close()
            return windowSide
        }
        await scene.controller.start()
        let id = try await scene.open().id
        scene.controller.environment.timeout = .milliseconds(300)
        dies.withLock { $0 = true }
        service.crash()
        let notice = try await scene.notice("Não foi possível iniciar o serviço do Nexo.")
        #expect(scene.canvas.frameViews.map(\.id) == [id])
        // The window gives up only after the last one it began is over, so any other is a new one.
        let tried = attempts.withLock { $0 }
        #expect(tried > 0)
        #expect(await !waitUntil(.milliseconds(300)) { attempts.withLock { $0 } != tried })

        dies.withLock { $0 = false }
        scene.controller.environment.timeout = .seconds(60)
        scene.click(try #require(notice.button))
        _ = try await scene.notice("O serviço parou. Os terminais voltaram com um shell novo.")
        #expect(scene.canvas.frameViews.map(\.id) == [id])
    }

    /// The end of the connection comes before the window counts on it. Without a folder, the project is not shown.
    @Test(arguments: [true, false])
    func `a service that stops right behind the list is not taken for one that is there`(hasFolder: Bool) async throws {
        let stopped = ScriptedService(), next = service.current, hasStopped = Mutex(false)
        stopped.script.withLock { $0.closesBehindList = true }
        let scene = Scene(service: next, home: hasFolder ? Scene.home : TestFolder.new().path) {
            let isNext = hasStopped.withLock { hasStopped in
                defer { hasStopped = true }
                return hasStopped
            }
            return try isNext ? next.connect() : stopped.connect()
        }
        await scene.controller.start()
        try #require(await waitUntil { next.connections == 1 })
        if hasFolder {
            #expect(await waitUntil { scene.canvas.notice == nil })
            try await scene.open()
        } else {
            #expect(await waitUntil { scene.canvas.dialog != nil && scene.canvas.welcomeView != nil })
        }
        #expect(next.connections == 1)
    }

    /// The end of a connection comes in two ways: as its last notice, and to who waits for it.
    @Test func `a service that stops is lost once, and one that the window leaves is not lost`() async throws {
        let scene = try await open(["/tmp"], in: service)
        let connection = scene.controller.connection, tell = connection.onLost, losses = Mutex(0)
        connection.onLost = {
            losses.withLock { $0 += 1 }
            tell?()
        }
        let first = try #require(connection.client)
        service.crash()
        await first.waitUntilClosed()
        try #require(await waitUntil { connection.client != nil && connection.client !== first })
        let second = try #require(connection.client)
        #expect(await !waitUntil(.milliseconds(200)) { losses.withLock { $0 } != 1 || connection.client !== second })

        scene.controller.shutDown()
        await second.waitUntilClosed()
        #expect(await !waitUntil(.milliseconds(200)) { losses.withLock { $0 } != 1 || connection.client != nil })
        #expect(service.services.count == 2 && service.current.connections == 1)
    }

    @Test func `a stop long after the last one is recovered again`() async throws {
        let scene = Scene(relapse: .milliseconds(100), connect: service.connect)
        await scene.controller.start()
        for count in 2...3 {
            service.crash()
            #expect(await waitUntil { service.services.count == count && service.current.connections == 1 && scene.canvas.notice == nil })
            try await Task.sleep(for: .milliseconds(150))
        }
    }

    @Test func `a connection that closes with the service alive changes nothing`() async throws {
        let scene = try await open(["/tmp"], in: service)
        let pid = scene.canvas.frameViews[0].state.pid
        service.current.crash()
        #expect(await waitUntil { service.current.connections == 2 && scene.canvas.notice == nil })
        #expect(scene.canvas.frameViews.map(\.state.pid) == [pid])
    }

    @Test func `if it stops with a question open, the one about closing goes away and the one about leaving stays`() async throws {
        let scene = try await open(["/tmp"], in: service)
        service.current.shells[0].inForeground = .program(name: "npm", agent: nil)
        scene.window.closeTerminal(nil)
        _ = try await scene.dialog("Fechar este terminal?")
        service.crash()
        #expect(await waitUntil { scene.canvas.dialog == nil })
        _ = try await scene.notice("O serviço parou. Os terminais voltaram com um shell novo.")

        service.current.shells[0].inForeground = .program(name: "vim", agent: nil)
        let quitting = scene.startQuitting()
        let dialog = try await scene.dialog("Encerrar o Nexo?")
        service.crash()
        _ = try await scene.notice("Não foi possível iniciar o serviço do Nexo.")
        #expect(scene.canvas.dialog === dialog)
        scene.click(dialog.buttons[2])
        #expect(await quitting.value)
    }

    @Test func `quitting while it reconnects ends the next service`() async throws {
        let scene = try await open(["/tmp"], in: service)
        service.isDown = true
        service.crash()
        _ = try await scene.notice("Reconectando…")
        let quitting = scene.startQuitting()
        try await Task.sleep(for: .milliseconds(50))
        service.isDown = false
        #expect(await quitting.value)
        #expect(scene.canvas.dialog == nil)
        #expect(service.current.shells.count == 1 && service.current.shells[0].terminated)
        #expect(service.listed.count == 1)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct LastSessionTests {
    private let service = RestartingService()
    private let folders = TestFolder.new().resolvingSymlinksInPath()

    private func folder(_ name: String) -> String { folders.appending(path: name).path }
    private func create(_ name: String) throws {
        try FileManager.default.createDirectory(atPath: folder(name), withIntermediateDirectories: true)
    }

    @Test func `terminals of a missing folder keep their text until the person says where it is`() async throws {
        defer { try? FileManager.default.removeItem(at: folders) }
        try ["timeout-new", "docs"].forEach(create)
        let first = try await open([folder("timeout"), folder("timeout"), folder("api"), folder("docs")], in: service)
        #expect(await first.controller.quit())
        service.crash()

        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        var frames = scene.canvas.frameViews
        #expect(frames.map(\.frame) == first.canvas.frameViews.map(\.frame))
        #expect(frames.map(\.state.situation) == [.folderMissing, .folderMissing, .folderMissing, .live])
        #expect(service.current.shells.map(\.folder) == [folder("docs")])
        #expect(await waitUntil { frames[0].text.contains("text 0") && frames[3].text.contains("Sessão restaurada") })
        #expect(!frames[0].text.contains("Sessão restaurada"))
        var notice = try await scene.notice("A pasta timeout não foi encontrada.")
        #expect(notice.button?.label.text == "Localizar")

        // Giving up keeps the notice.
        scene.picker.answers = [nil, folder("timeout-new")]
        scene.click(try #require(notice.button))
        #expect(await waitUntil { scene.picker.answers.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(scene.canvas.notice === notice)
        #expect(service.current.shells.count == 1)

        scene.click(try #require(notice.button))
        notice = try await scene.notice("A pasta api não foi encontrada.")
        #expect(service.current.shells.map(\.folder) == ["docs", "timeout-new", "timeout-new"].map(folder))
        frames = scene.canvas.frameViews
        #expect(frames.map(\.state.situation) == [.live, .live, .folderMissing, .live])
        #expect(await waitUntil { frames[0].text.contains(/text 0\s+── Sessão restaurada/) && frames[1].text.contains(/text 1\s+── Sessão restaurada/) })
        #expect(frames[0].folder.text.hasSuffix("timeout-new"))

        // Closing the last one takes the notice away, and it does not come back. The next one covers its X.
        scene.click(at: CGPoint(x: frames[2].frame.minX + 60, y: 117))
        scene.click(frames[2].closeButton)
        #expect(await waitUntil { scene.canvas.frameViews.count == 3 && scene.canvas.notice == nil })
        #expect(await scene.controller.quit())
        #expect(service.listed == ["timeout-new", "timeout-new", "docs"].map(folder))
    }

    @Test func `a folder that comes back gets its shell the next time Nexo opens`() async throws {
        defer { try? FileManager.default.removeItem(at: folders) }
        let first = try await open([folder("api")], in: service)
        #expect(await first.controller.quit())
        for exists in [false, true] {
            service.crash()
            if exists { try create("api") }
            let scene = Scene(base: first.base, connect: service.connect)
            await scene.controller.start()
            #expect(scene.canvas.frameViews.map(\.state.situation) == [exists ? .live : .folderMissing])
            #expect((scene.canvas.notice == nil) == exists)
            #expect(await scene.controller.quit())
        }
    }

    @Test func `a shell that does not open leaves the text, and trying again opens it`() async throws {
        let first = try await open(["/tmp", "/tmp"], in: service)
        #expect(await first.controller.quit())
        service.crash(refusingToOpen: true)
        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        let notice = try await scene.notice("O Mac não conseguiu abrir o shell configurado.")
        #expect(notice.button?.label.text == "Tentar de novo")
        let frames = scene.canvas.frameViews
        #expect(await waitUntil { frames.count == 2 && frames[0].text.contains("text 0") })
        scene.click(try #require(notice.button))
        try await Task.sleep(for: .milliseconds(100))
        #expect(scene.canvas.notice === notice)

        service.current.refusesToOpen = false
        scene.click(try #require(notice.button))
        #expect(await waitUntil { scene.canvas.notice == nil })
        #expect(service.current.shells.count == 2)
        #expect(await waitUntil { frames[1].text.contains(/text 1\s+── Sessão restaurada/) })
    }

    @Test func `when macOS closes the folder of a terminal, the folder is told and not the shell`() async throws {
        try ["docs", "api", "novo"].forEach(create)
        defer {
            chmod(folder("docs"), 0o700)
            try? FileManager.default.removeItem(at: folders)
        }
        let first = try await open([folder("docs"), folder("api")], in: service)
        #expect(await first.controller.quit())
        try #require(chmod(folder("docs"), 0) == 0)
        service.crash(in: [folder("docs")])

        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        #expect(scene.canvas.notice == nil)
        let dialog = try await scene.dialog("Sem acesso à pasta")
        #expect(dialog.lines.first?.text == "O macOS não permitiu ler a pasta docs.")
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.shellFailed, .live])
        scene.picker.answers = [folder("novo")]
        scene.click(dialog.confirmButton)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live, .live] })
        #expect(service.current.shells.map(\.folder) == ["api", "novo"].map(folder))
        #expect(scene.canvas.notice == nil && scene.canvas.dialog == nil)
        #expect(await scene.controller.quit())
    }

    @Test func `the shells of a project come back by themselves when macOS lets Nexo into its folder again`() async throws {
        try ["app", "docs"].forEach(create)
        defer {
            chmod(folder("app"), 0o700)
            try? FileManager.default.removeItem(at: folders)
        }
        let app = Workspace(id: UUID(), folder: folder("app"))
        let first = try await open([folder("app"), folder("docs")], in: service, projects: [app])
        #expect(await first.controller.quit())
        try #require(chmod(folder("app"), 0) == 0)
        service.crash(in: [folder("app")])

        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        _ = try await scene.dialog("Sem acesso à pasta")
        #expect(scene.canvas.notice == nil && scene.controller.document.id == app.id)
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.shellFailed, .live])
        scene.esc()

        // The panel looks at the folder of the project on the screen.
        try #require(chmod(folder("app"), 0o700) == 0)
        service.current.refusedFolders = []
        scene.window.switchProject(nil)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live, .live] })
        #expect(scene.canvas.notice == nil)
        #expect(await scene.controller.quit())
    }

    @Test func `a project whose only shell failed for lack of access gets it back on coming to the screen`() async throws {
        try ["app", "docs"].forEach(create)
        defer {
            chmod(folder("app"), 0o700)
            try? FileManager.default.removeItem(at: folders)
        }
        let app = Workspace(id: UUID(), folder: folder("app")), docs = Workspace(id: UUID(), folder: folder("docs"))
        let first = try await open([folder("app")], in: service, projects: [app, docs])
        let place = first.canvas.frameViews[0].frame, id = first.canvas.frameViews[0].id
        await first.controller.enter(docs.id)
        try #require(first.controller.document.id == docs.id)
        #expect(await first.controller.quit())
        try #require(chmod(folder("app"), 0) == 0)
        service.crash(in: [folder("app")])

        // The project never comes to the screen while its folder is closed.
        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        await scene.controller.enter(app.id)
        _ = try await scene.dialog("Sem acesso à pasta")
        #expect(scene.controller.document.id == docs.id && service.current.shells.isEmpty)
        scene.esc()

        try #require(chmod(folder("app"), 0o700) == 0)
        service.current.refusedFolders = []
        await scene.controller.enter(app.id)
        try #require(scene.controller.document.id == app.id)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] })
        let frameView = try #require(scene.canvas.frameViews.first)
        #expect(frameView.id == id && frameView.frame == place)
        #expect(await waitUntil { frameView.text.contains(/text 0\s+── Sessão restaurada/) })
        #expect(service.current.shells.map(\.folder) == [folder("app")] && service.current.shells[0].typed.isEmpty)
        #expect(scene.canvas.notice == nil && scene.canvas.dialog == nil)
        #expect(await scene.controller.quit())
        #expect(service.listed == [folder("app")])
    }

    @Test func `a shell that exits by itself leaves the text and the place, and trying again opens it`() async throws {
        let first = try await open(["/tmp", "/tmp"], in: service)
        let places = first.controller.document
        #expect(await first.controller.quit())
        service.crash()
        service.current.exitsAtOnce = true
        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        let frames = scene.canvas.frameViews
        try #require(frames.count == 2)
        #expect(await waitUntil { frames.map(\.state.situation) == [.shellFailed, .shellFailed] })
        var notice = try await scene.notice("O Mac não conseguiu abrir o shell configurado.")
        #expect(notice.button?.label.text == "Tentar de novo")
        #expect(await waitUntil { frames[0].text.contains("text 0") && frames[1].text.contains("text 1") })

        // It exits again, and that is told again.
        scene.click(try #require(notice.button))
        #expect(await waitUntil { service.current.shells.count == 4 })
        // The frames still show the first failure. What comes after the second exit arrives after the window heard of it, and
        // only then do all of them count as failed for the next click.
        service.current.shells.suffix(2).forEach { $0.emit("\r\ntold again") }
        #expect(await waitUntil { frames.allSatisfy { $0.text.contains("told again") } })
        #expect(await waitUntil { frames.map(\.state.situation) == [.shellFailed, .shellFailed] })
        notice = try await scene.notice("O Mac não conseguiu abrir o shell configurado.")
        #expect(scene.canvas.frameViews == frames)
        #expect(scene.layoutFile.read() == .current(places))

        service.current.exitsAtOnce = false
        scene.click(try #require(notice.button))
        #expect(await waitUntil { frames.map(\.state.situation) == [.live, .live] && scene.canvas.notice == nil })
        #expect(await scene.controller.quit())
        #expect(service.listed.count == 2)
    }

    @Test(arguments: [
        ("garbage", "Não foi possível recuperar os terminais anteriores."),
        ("record", "Não foi possível recuperar 1 terminal anterior."),
    ])
    func `what did not come back from the disk is told`(damage: String, text: String) async throws {
        let first = try await open(["/tmp", "/tmp"], in: service)
        #expect(await first.controller.quit())
        service.crash()
        let list = service.folder.appending(path: "terminals.json")
        let copy = URL(fileURLWithPath: list.path + ".previous")
        let contents = try String(contentsOf: list, encoding: .utf8)
        let id = first.canvas.frameViews[1].id.value.uuidString
        if damage == "garbage" {
            try? FileManager.default.removeItem(at: copy)
        } else {
            // The copy still has the terminal, and does not bring it back in place of the damaged record.
            try contents.write(to: copy, atomically: true, encoding: .utf8)
        }
        try (damage == "garbage" ? "{" : contents.replacing(id, with: "damaged")).write(to: list, atomically: true, encoding: .utf8)
        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        let notice = try await scene.notice(text)
        #expect(notice.button?.label.text == "Voltar")
        #expect(scene.canvas.frameViews.count == (damage == "garbage" ? 0 : 1))
        scene.click(try #require(notice.button))
        #expect(scene.canvas.notice == nil)
        scene.drawArea()
        #expect(await waitUntil { scene.canvas.frameViews.count == (damage == "garbage" ? 1 : 2) })
    }

    /// The disk refuses to give the list for the whole life of a window, and what the person opens in it is not lost either.
    @Test func `a session that cannot be read for a while is told, and comes back later with its text and its places`() async throws {
        let first = try await open(["/tmp", "/tmp"], in: service)
        let places = first.controller.document.nodes, ids = first.canvas.frameViews.map(\.id)
        #expect(await first.controller.quit())
        first.controller.shutDown()
        let list = service.folder.appending(path: "terminals.json").path
        try #require(chmod(list, 0) == 0)

        service.crash()
        let scene = Scene(base: first.base, connect: service.connect)
        await scene.controller.start()
        let notice = try await scene.notice("Não foi possível recuperar os terminais anteriores.")
        #expect(notice.button?.label.text == "Voltar")
        #expect(scene.canvas.frameViews.isEmpty)
        scene.drawArea(CGRect(x: 300, y: 450, width: 400, height: 250))
        _ = try await scene.notice("Não foi possível salvar o texto dos terminais neste Mac.")
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let new = scene.canvas.frameViews[0].id
        let quitting = scene.startQuitting()
        let dialog = try await scene.dialog("Não foi possível salvar o texto dos terminais")
        chmod(list, 0o600)
        scene.click(dialog.buttons[2])
        #expect(await quitting.value)
        scene.controller.shutDown()

        service.crash()
        let last = Scene(base: first.base, connect: service.connect)
        await last.controller.start()
        #expect(last.canvas.notice == nil)
        #expect(Set(last.canvas.frameViews.map(\.id)) == Set(ids + [new]))
        for place in places { #expect(last.canvas.frameView(TerminalID(place.id))?.frame == place.frame) }
        for (index, id) in ids.enumerated() {
            #expect(await waitUntil { last.canvas.frameView(id)?.text.contains("text \(index)") == true })
        }
        #expect(service.current.shells.allSatisfy { $0.typed.isEmpty })
    }

    /// While the last session cannot be read, a terminal that is not there keeps its place. One that ended does not.
    @Test(arguments: [true, false])
    func `a terminal that ends with another project on the screen leaves no place behind`(isUnread: Bool) async throws {
        if isUnread {
            try FileManager.default.createDirectory(at: service.folder, withIntermediateDirectories: true)
            let list = service.folder.appending(path: "terminals.json")
            try Data(#"{"version":1,"terminals":[]}"#.utf8).write(to: list)
            try #require(chmod(list.path, 0) == 0)
        }
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = Workspace(id: UUID(), folder: folder.path)
        let scene = Scene(projects: [Workspace(id: Scene.project, folder: Scene.home), other], connect: service.connect)
        await scene.controller.start()
        #expect(scene.controller.connection.keepsPlaces == isUnread)
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let id = scene.canvas.frameViews[0].id
        func places() -> [UUID]? {
            if case .current(let document) = scene.layoutFile.read() { document.nodes.map(\.id) } else { nil }
        }
        try #require(await waitUntil { places() == [id.value] })

        await scene.controller.enter(other.id)
        try #require(scene.controller.document.id == other.id)
        #expect(places() == [id.value])
        service.current.shells[0].exit()
        #expect(await waitUntil { places() == [] })

        await scene.controller.enter(Scene.project)
        try #require(scene.controller.document.id == Scene.project)
        #expect(scene.controller.document.nodes.isEmpty && scene.canvas.frameViews.isEmpty)
        // The ones of the last session may still come back, so the list does not call the project empty.
        scene.controller.openSidebar()
        let model = try #require(scene.canvas.sidebar).model, project = Workspace(id: Scene.project, folder: Scene.home)
        #expect(model.subtitleParts(of: project).count == (isUnread ? nil : "Vazio"))
        scene.controller.shutDown()
        #expect(places() == [])
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct DamagedLayoutTests {
    private static let places = [CGRect(x: 200, y: 150, width: 500, height: 300), CGRect(x: 600, y: 300, width: 500, height: 300)]

    /// Two live terminals, with a good previous copy and a damaged file.
    private func damaged(_ contents: String = "{ cut in the mid", copy: Bool = true) async throws -> (Scene, Scene) {
        let scene = Scene()
        await scene.controller.start()
        for (index, place) in Self.places.enumerated() {
            scene.drawArea(place)
            try #require(await waitUntil { scene.canvas.frameViews.count == index + 1 })
        }
        try scene.layoutFile.write(scene.controller.document)
        if !copy { try FileManager.default.removeItem(atPath: scene.json.path + ".previous") }
        try Data(contents.utf8).write(to: scene.json)
        scene.controller.shutDown()
        return (scene, Scene(service: scene.service, base: scene.base))
    }

    private func files(_ scene: Scene) throws -> [String: Data] {
        let names = try FileManager.default.contentsOfDirectory(atPath: scene.folder.path)
        return try Dictionary(uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: scene.folder.appending(path: $0))) })
    }

    @Test func `the previous copy is used only when the person agrees`() async throws {
        let (old, scene) = try await damaged()
        let before = try files(old), connections = old.service.connections
        let start = Task { await scene.controller.start() }
        let dialog = try await scene.dialog("Layout indisponível")
        #expect(dialog.text.text == "A última gravação do layout está incompleta.")
        #expect(dialog.secondary.text == "A cópia anterior abre sem executar comandos.")
        #expect(dialog.titles == ["Voltar", "Usar cópia anterior"])
        #expect(scene.canvas.frameViews.isEmpty && old.service.connections == connections)
        #expect(try files(old) == before)
        scene.click(dialog.buttons[1])
        await start.value
        #expect(scene.canvas.frameViews.map(\.frame) == Self.places)
        #expect(scene.canvas.frameViews.map(\.state.pid) == old.service.shells.map(\.pid))
        #expect(scene.canvas.notice == nil)
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
        #expect(try String(contentsOfFile: scene.json.path + ".corrupted", encoding: .utf8) == "{ cut in the mid")
    }

    @Test func `going back opens the terminals and leaves the files alone, and the next time asks again`() async throws {
        let (old, scene) = try await damaged()
        let before = try files(old)
        let start = Task { await scene.controller.start() }
        scene.click(try await scene.dialog("Layout indisponível").buttons[0])
        await start.value
        let frames = scene.canvas.frameViews
        #expect(frames.count == 2)
        #expect(frames.allSatisfy { scene.canvas.bounds.contains($0.frame) && $0.frame.minY >= 62 })
        // A change of order, and a new terminal.
        scene.click(frames[0].surface)
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 3 })
        old.service.shells[0].inForeground = .program(name: "npm", agent: nil)
        let quitting = scene.startQuitting()
        scene.click(try await scene.dialog("Encerrar o Nexo?").buttons[1])
        #expect(await quitting.value)
        scene.controller.shutDown()
        #expect(try files(old) == before)

        let again = Scene(service: old.service, base: old.base)
        let restart = Task { await again.controller.start() }
        _ = try await again.dialog("Layout indisponível")
        // Leaving with the question open touches neither the files nor the service, also with another size.
        again.window.setContentSize(CGSize(width: 900, height: 700))
        let connections = old.service.connections
        #expect(await again.controller.quit())
        again.controller.shutDown()
        await restart.value
        #expect(old.service.connections == connections)
        #expect(old.service.shells.allSatisfy { !$0.terminated })
        #expect(try files(old) == before)
    }

    @Test func `without a copy the terminals get new places, and that is told`() async throws {
        let (old, scene) = try await damaged(copy: false)
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil)
        let notice = try await scene.notice("Não foi possível recuperar o layout. Os terminais ganharam lugares novos.")
        #expect(notice.button?.label.text == "Voltar")
        #expect(scene.canvas.frameViews.map(\.state.pid) == old.service.shells.map(\.pid))
        #expect(scene.canvas.frameViews.allSatisfy { scene.canvas.bounds.contains($0.frame) && $0.frame.minY >= 62 })
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
        #expect(try String(contentsOfFile: scene.json.path + ".corrupted", encoding: .utf8) == "{ cut in the mid")
    }

    @Test func `a layout that cannot be read for a while is told and stays as it is`() async throws {
        let (old, scene) = try await damaged()
        try old.layoutFile.write(old.controller.document)
        let before = try files(old)
        try #require(chmod(old.json.path, 0) == 0)
        await scene.controller.start()
        // The question about the copy would say that the file is damaged.
        #expect(scene.canvas.dialog == nil)
        _ = try await scene.notice("Não foi possível recuperar o layout. Os terminais ganharam lugares novos.")
        #expect(scene.canvas.frameViews.count == 2)
        chmod(old.json.path, 0o600)
        // Now it could be written.
        scene.click(scene.canvas.frameViews[0].surface)
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 3 })
        scene.controller.shutDown()
        #expect(try files(old) == before)

        let again = Scene(service: old.service, base: old.base)
        await again.controller.start()
        #expect(again.canvas.dialog == nil && again.canvas.notice == nil)
        #expect(again.canvas.frameViews.prefix(2).map(\.frame) == Self.places)
    }

    @Test func `a damaged place takes only itself away, and how many is told`() async throws {
        let (old, _) = try await damaged()
        let broken = CanvasDocument(id: Scene.project, nodes: zip(old.service.shells.indices, Self.places).map { index, place in
            CanvasNode(terminal: old.controller.document.nodes[index].id, frame: place)
        })
        let text = try #require(String(data: JSONEncoder().encode(broken), encoding: .utf8))
        let damaged = text.replacing("\"x\":600", with: "\"x\":1e999")
        try #require(damaged != text)
        try Data(damaged.utf8).write(to: old.json)
        let scene = Scene(service: old.service, base: old.base)
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil)
        _ = try await scene.notice("Não foi possível recuperar o lugar de 1 terminal.")
        #expect(scene.canvas.frameViews.count == 2)
        #expect(scene.canvas.frameView(TerminalID(broken.nodes[0].id))?.frame == Self.places[0])
        let moved = try #require(scene.canvas.frameView(TerminalID(broken.nodes[1].id))).frame
        #expect(!moved.intersects(Self.places[0]))
        // With little room, the footer may stay out.
        #expect(scene.canvas.bounds.insetBy(dx: 0, dy: -CanvasMetrics.footer).contains(moved))
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
        #expect(try String(contentsOfFile: scene.json.path + ".corrupted", encoding: .utf8) == damaged)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct OtherVersionTests {
    /// A service of another version. Once ended, it still takes connections for a while, as the versions before 7 do.
    private actor Other {
        private(set) var requests: [Request] = []
        let version: Int
        var terminals: [HelloResponse.Summary]
        /// Of `terminals`, in the same order.
        let ids = (0..<8).map { _ in TerminalID() }
        var failsToSave = false
        /// It takes `clock` and `quit` only after a hello of its own version.
        private var isMismatched = true
        private(set) var isGone = false
        private var channels: [Channel] = []
        nonisolated let next: TestService

        init(version: Int = 8, _ terminals: [HelloResponse.Summary], next: TestService) {
            self.version = version
            self.terminals = terminals
            self.next = next
        }

        func change(_ updated: [HelloResponse.Summary]) { terminals = updated }
        func setFailsToSave(_ fails: Bool) { failsToSave = fails }
        func setGone(_ gone: Bool) { isGone = gone }

        func connect() throws -> Channel {
            if isGone { return try next.connect() }
            let (windowSide, serviceSide) = try TestService.pair()
            channels.append(serviceSide)
            Task {
                while let frame = try? await serviceSide.next(), let call = try? Message.readCall(frame.body) {
                    if let request = call.request { requests.append(request) }
                    if let answer = answer(call) { serviceSide.send(answer) }
                }
            }
            return windowSide
        }

        private func answer(_ call: Message.Call) -> Frame? {
            switch call.request {
            case .hello(let asked):
                isMismatched = asked != version
                let hello = HelloResponse(version: version, terminals: terminals)
                return try? Message.encode(Result<HelloResponse, NexoError>.success(hello), n: call.n)
            case .clock where !isMismatched:
                return try? Message.encode(Result<Int, NexoError>.success(0), n: call.n)
            case .quit(let confirmed, _, _, _) where !isMismatched:
                let running = running
                guard running.allSatisfy({ confirmed.contains($0.id) }) else {
                    return try? Message.encode(Result<QuitResult, NexoError>.success(.busy(running)), n: call.n)
                }
                return try? Message.encode(end().map { QuitResult.ended }, n: call.n)
            case .shutdownService:
                return try? Message.encode(end().map { Done() }, n: call.n)
            default:
                return try? Message.encode(Result<Done, NexoError>.failure(.versionMismatch), n: call.n)
            }
        }

        /// The ones with a program, with the names as they are.
        var running: [RunningProgram] {
            zip(ids, terminals).compactMap { id, terminal in
                terminal.program.map { RunningProgram(id: id, program: $0, folder: terminal.folder) }
            }
        }

        private func end() -> Result<Void, NexoError> {
            if failsToSave { return .failure(.storageFailed) }
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                isGone = true
                channels.forEach { $0.close() }
            }
            return .success(())
        }
    }

    private static let title = "Os terminais abertos são de outra versão do Nexo"
    private static let hello = Request.hello(version: protocolVersion)
    private let busy: [HelloResponse.Summary] = [
        .init(program: "cla\u{1B}ude", folder: "/tmp/fil\u{7}tros"), .init(program: nil, folder: "/tmp"),
        .init(program: "npm", folder: "/tmp/api"),
    ]

    @Test(arguments: [7, 8])
    func `the list of what will stop is confirmed before ending anything`(version: Int) async throws {
        let other = Other(version: version, busy, next: TestService())
        let scene = Scene { try await other.connect() }
        let start = Task { await scene.controller.start() }
        var dialog = try await scene.dialog(Self.title)
        #expect(dialog.text.text == "Encerrar vai parar:")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual([("claude", "filtros"), ("npm", "api")], by: ==))
        #expect(dialog.secondary.text == "Eles voltam no mesmo lugar, com o texto anterior e um shell novo.")
        #expect(dialog.titles == ["Sair", "Encerrar e continuar"])
        #expect(await other.requests == [Self.hello])

        await other.change([.init(program: nil, folder: "/tmp")])
        scene.click(dialog.buttons[1])
        try #require(await waitUntil { scene.canvas.dialog != nil })
        dialog = try await scene.dialog(Self.title)
        #expect(dialog.text.text == "Nenhum programa está rodando.")
        #expect(await waitUntil { await other.requests == [Self.hello, .hello(version: version), Self.hello] })

        scene.click(dialog.buttons[1])
        await start.value
        // It waited for the old one to be gone.
        #expect(await other.requests.withoutDeadlines
            == [Self.hello, .hello(version: version), Self.hello] + requestsToEnd(version, running: []))
        #expect(other.next.connections == 1)
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        scene.drawArea()
        #expect(await waitUntil { scene.canvas.frameViews.count == 1 && other.next.shells.count == 1 })
    }

    /// The only request they have for it ends whatever is open by the time they read it. A version this window does not know
    /// counts as one of them.
    @Test(arguments: [
        (1, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (4, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (6, "Essa versão não guardava o texto, e os terminais abertos não voltam."),
        (protocolVersion + 1, "Este Nexo é mais antigo, e os terminais podem não voltar."),
    ])
    func `a service that cannot check what it ends only gets the request with nothing open`(
        version: Int, ending: String
    ) async throws {
        let other = Other(version: version, busy, next: TestService())
        let scene = Scene { try await other.connect() }
        var expected: [Request] = []
        for (terminals, text, names) in [
            (busy, "Encerrar vai parar:", ["claude", "npm"]),
            ([.init(program: nil, folder: "/tmp")], "Nenhum programa está rodando.", []),
        ] as [([HelloResponse.Summary], String, [String])] {
            await other.change(terminals)
            if let button = scene.canvas.notice?.button {
                scene.click(button)
            } else {
                Task { await scene.controller.start() }
            }
            let dialog = try await scene.dialog(Self.title)
            #expect(dialog.text.text == text && dialog.programItems.map(\.name) == names && dialog.secondary.text == ending)
            scene.click(dialog.buttons[1])
            try #require(await waitUntil { scene.canvas.notice != nil })
            #expect(scene.canvas.dialog == nil)
            #expect(scene.canvas.notice?.text.text == "Os terminais abertos são de outra versão do Nexo.")
            #expect(scene.canvas.notice?.button?.label.text == "Tentar de novo")
            expected += [Self.hello, Self.hello]
            #expect(await other.requests == expected)
        }

        // The person closed them, and there is nothing to ask.
        await other.change([])
        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { other.next.connections == 1 && scene.canvas.notice == nil })
        #expect(scene.canvas.dialog == nil)
        #expect(await other.requests == expected + [Self.hello, Self.hello, .shutdownService])
    }

    enum Leaving: CaseIterable { case button, esc, quit, systemExit }

    @Test(arguments: Leaving.allCases)
    func `leaving keeps the other service and the layout as they are`(way: Leaving) async throws {
        let other = Other(busy, next: TestService())
        let scene = Scene { try await other.connect() }
        try scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: [
            CanvasNode(terminal: UUID(), frame: CGRect(x: 200, y: 150, width: 540, height: 342)),
        ]))
        let before = try Data(contentsOf: scene.json)
        let start = Task { await scene.controller.start() }
        let dialog = try await scene.dialog(Self.title)
        switch way {
        case .button: scene.click(dialog.buttons[0])
        case .esc: scene.esc()
        case .quit, .systemExit: break
        }
        if way == .button || way == .esc { #expect(await waitUntil { scene.quitRequests == 1 }) }
        #expect(await scene.controller.quit(systemExit: way == .systemExit))
        scene.controller.shutDown()
        await start.value
        #expect(scene.canvas.dialog == nil)
        #expect(await other.requests == [Self.hello])
        #expect(try Data(contentsOf: scene.json) == before)
    }

    @Test func `without terminals the change happens without asking`() async throws {
        let other = Other([], next: TestService())
        let scene = Scene { try await other.connect() }
        await scene.controller.start()
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        #expect(await other.requests.withoutDeadlines == [Self.hello] + requestsToEnd(8, running: []))
        #expect(other.next.connections == 1)
    }

    /// The service stops, and the next one to answer is of another version. The loading screen covers what comes after it.
    @Test(arguments: [true, false])
    func `after the change the keyboard comes back only to the terminal that had it`(hadIt: Bool) async throws {
        let service = RestartingService()
        let other = Other(busy, next: service.current)
        await other.setGone(true)
        let scene = Scene(service: service.current, loadingDelay: .zero) {
            if await other.isGone { return try await service.connect() }
            return try await other.connect()
        }
        await scene.controller.start()
        try await scene.open(at: 100, 100)
        let front = try await scene.open(at: 300, 100).id
        if !hadIt { scene.click(at: CGPoint(x: 600, y: 600)) }

        await other.setGone(false)
        service.current.crash()
        let dialog = try await scene.dialog(Self.title)
        service.isDown = true
        scene.click(dialog.buttons[1])
        #expect(await waitUntil { scene.canvas.loading != nil })
        service.isDown = false
        #expect(await waitUntil { scene.canvas.loading == nil && scene.canvas.frameViews.count == 2 })
        #expect(scene.canvas.frameViews.filter(\.isFocused).map(\.id) == (hadIt ? [front] : []))
    }

    @Test func `if the other service cannot save, nothing ends until the person tries again`() async throws {
        let other = Other(busy, next: TestService())
        await other.setFailsToSave(true)
        let scene = Scene { try await other.connect() }
        let start = Task { await scene.controller.start() }
        scene.click(try await scene.dialog(Self.title).buttons[1])
        var dialog = try await scene.dialog("Não foi possível salvar o texto dos terminais")
        scene.click(dialog.buttons[0])
        scene.click(try await scene.dialog(Self.title).buttons[1])
        dialog = try await scene.dialog("Não foi possível salvar o texto dos terminais")
        await other.setFailsToSave(false)
        scene.click(dialog.buttons[1])
        await start.value
        #expect(other.next.connections == 1)
    }

    /// Both in the same turn, before the answer is heard. In a window that is gone, nobody would answer the next question.
    @Test(arguments: [0, 1])
    func `leaving right behind the answer about a full disk asks nothing else`(button: Int) async throws {
        let other = Other(busy, next: TestService())
        await other.setFailsToSave(true)
        let scene = Scene { try await other.connect() }
        let isOver = Mutex(false)
        Task {
            await scene.controller.start()
            isOver.withLock { $0 = true }
        }
        scene.click(try await scene.dialog(Self.title).buttons[1])
        let dialog = try await scene.dialog("Não foi possível salvar o texto dos terminais")
        // It has already told the service that it only waits.
        try #require(await waitUntil { await other.requests.last == Self.hello })
        let requests = await other.requests.count
        scene.click(dialog.buttons[button])
        scene.controller.shutDown()
        #expect(await waitUntil { isOver.withLock { $0 } || scene.canvas.dialog != nil })
        #expect(isOver.withLock { $0 } && scene.canvas.dialog == nil)
        #expect(await other.requests.count == requests)
        #expect(other.next.connections == 0)
    }

    @Test func `without terminals, going back after it cannot save asks before trying again`() async throws {
        let other = Other([], next: TestService())
        await other.setFailsToSave(true)
        let scene = Scene { try await other.connect() }
        let start = Task { await scene.controller.start() }
        scene.click(try await scene.dialog("Não foi possível salvar o texto dos terminais").buttons[0])
        let question = try await scene.dialog(Self.title)
        #expect(question.text.text == "Nenhum programa está rodando.")
        let failed = [Self.hello] + requestsToEnd(8, running: []) + [Self.hello]
        #expect(await waitUntil { await other.requests.withoutDeadlines == failed })

        await other.setFailsToSave(false)
        scene.click(question.buttons[1])
        await start.value
        #expect(await other.requests.withoutDeadlines == failed + requestsToEnd(8, running: []))
        #expect(other.next.connections == 1)
    }

    @Test func `trying again after a full disk asks first about what started meanwhile`() async throws {
        let other = Other(busy, next: TestService())
        await other.setFailsToSave(true)
        let scene = Scene { try await other.connect() }
        let start = Task { await scene.controller.start() }
        scene.click(try await scene.dialog(Self.title).buttons[1])
        let full = try await scene.dialog("Não foi possível salvar o texto dos terminais")
        // While the person makes room, another program starts.
        await other.change(busy + [.init(program: "vim", folder: "/tmp/docs")])
        await other.setFailsToSave(false)
        let ends = await other.requests.endings
        scene.click(full.buttons[1])
        let again = try await scene.dialog(Self.title)
        #expect(again.text.text == "Encerrar vai parar:")
        #expect(again.programItems.map { ($0.name, $0.folder) }.elementsEqual(
            [("claude", "filtros"), ("npm", "api"), ("vim", "docs")], by: ==
        ))
        #expect(await other.requests.endings == ends)
        #expect(other.next.connections == 0)
        scene.click(again.buttons[1])
        await start.value
        #expect(other.next.connections == 1)
    }

    @Test func `quitting while it is found leaves without the question`() async throws {
        let other = Other(busy, next: TestService())
        let scene = Scene { try await other.connect() }
        let start = Task { await scene.controller.start() }
        #expect(await scene.startQuitting().value)
        await start.value
        #expect(scene.canvas.dialog == nil)
        #expect(await other.requests.endings == 0)
    }
}
