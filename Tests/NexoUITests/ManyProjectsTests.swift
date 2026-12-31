import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

/// Quitting and coming back when there is more than one project, and what a Nexo with only one left on the disk.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ManyProjectsTests {
    private let place = TestFolder.new("many")

    private func project(_ name: String) throws -> Workspace {
        let folder = place.appending(path: name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return Workspace(id: UUID(), folder: folder.path)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: place) }

    /// `app-pedidos` out of view with `claude`, and `site-pessoal` on the screen with `npm`.
    private func twoBusyProjects() async throws -> (scene: Scene, service: RestartingService, a: Workspace, b: Workspace) {
        let a = try project("app-pedidos"), b = try project("site-pessoal"), service = RestartingService()
        let scene = Scene(projects: [a, b], connect: service.connect)
        await scene.controller.start()
        for (index, program) in ["claude", "npm"].enumerated() {
            scene.drawArea(CGRect(x: 100 + CGFloat(index) * 50, y: 100, width: 540, height: 342))
            try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
            let shell = service.current.shells[index]
            shell.emit("work of \(program)")
            try #require(await waitUntil { scene.canvas.frameViews[0].text.contains("work of \(program)") })
            shell.inForeground = .program(name: program, agent: nil)
            if index == 0 { await scene.controller.enter(b.id) }
        }
        return (scene, service, a, b)
    }

    // MARK: Quit

    @Test(arguments: [true, false])
    func `the question lists what runs in every project, and the answer is for all of them`(endsAll: Bool) async throws {
        defer { cleanUp() }
        let (scene, service, a, b) = try await twoBusyProjects()
        let shells = service.current.shells
        // Only the project out of view has something the file does not know yet.
        await scene.controller.enter(a.id)
        scene.scroll(-30, 20)
        let camera = scene.canvas.camera
        await scene.controller.enter(b.id)

        let quitting = scene.startQuitting()
        let dialog = try await scene.dialog("Encerrar o Nexo?")
        #expect(dialog.text.text == "Em execução  ·  2 programas")
        #expect(dialog.programItems.map { ($0.name, $0.folder) }.elementsEqual(
            [("claude", "app-pedidos"), ("npm", "site-pessoal")], by: ==
        ))
        scene.click(dialog.buttons[endsAll ? 2 : 1])
        #expect(await quitting.value)
        #expect(shells.map(\.terminated) == [endsAll, endsAll])
        scene.controller.shutDown()
        if endsAll { service.crash() }

        let again = Scene(base: scene.base, connect: service.connect)
        await again.controller.start()
        #expect(again.controller.document.id == b.id)
        #expect(again.canvas.frameViews.map(\.frame) == [CGRect(x: 150, y: 100, width: 540, height: 342)])
        #expect(await waitUntil { again.canvas.frameViews[0].text.contains("work of npm") })
        await again.controller.enter(a.id)
        #expect(again.canvas.frameViews.map(\.frame) == [CGRect(x: 100, y: 100, width: 540, height: 342)])
        #expect(again.canvas.camera == camera)
        #expect(await waitUntil { again.canvas.frameViews[0].text.contains("work of claude") })
        #expect(again.controller.connection.terminals.map(\.project) == [a.id, b.id])
        #expect(again.canvas.frameViews[0].text.contains("Sessão restaurada") == endsAll)
        #expect(again.canvas.notice == nil)
    }

    @Test func `the layout of a project out of view holds the exit until the person leaves without saving`() async throws {
        defer { cleanUp() }
        let (scene, service, a, _) = try await twoBusyProjects()
        service.current.shells.forEach { $0.inForeground = .shell }
        let file = scene.folder.appending(path: "\(a.id.uuidString.lowercased()).json"), before = try Data(contentsOf: file)
        chmod(scene.folder.path, 0o500)
        defer { chmod(scene.folder.path, 0o700) }
        await scene.controller.enter(a.id)
        scene.scroll(-30, 20)
        await scene.controller.enter(UUID())
        await scene.controller.enter(scene.controller.list.workspaces[1].id)
        #expect(scene.canvas.notice?.notice == .otherLayoutNotSaved(a))

        let quitting = scene.startQuitting()
        var dialog = try await scene.dialog("Não foi possível salvar o layout")
        scene.click(dialog.buttons[2])
        try #require(await waitUntil { scene.canvas.dialog != nil && scene.canvas.dialog !== dialog })
        dialog = try await scene.dialog("Não foi possível salvar o layout")
        #expect(service.current.shells.allSatisfy { !$0.terminated })
        scene.click(dialog.buttons[1])
        #expect(await quitting.value)
        #expect(service.current.shells.allSatisfy { $0.terminated })
        chmod(scene.folder.path, 0o700)
        scene.controller.shutDown()
        #expect(try Data(contentsOf: file) == before)
    }

    @Test func `leaving before the list was read does not touch it`() async throws {
        defer { cleanUp() }
        let a = try project("app-pedidos"), scene = Scene(projects: [a])
        let file = scene.base.appending(path: "workspaces.json"), before = try Data(contentsOf: file)
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        #expect(try Data(contentsOf: file) == before)
    }

    // MARK: The folder moved while the terminals were closed

    @Test func `showing where the folder is brings the shells back in it, below the text they had`() async throws {
        defer { cleanUp() }
        let a = try project("app-pedidos"), service = RestartingService()
        let inside = URL(filePath: a.folder).appending(path: "api").path
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        let scene = Scene(projects: [a], connect: service.connect)
        await scene.controller.start()
        for index in 0..<2 {
            try await scene.openAny(CGRect(x: 100 + CGFloat(index) * 300, y: 100, width: 540, height: 342))
            service.current.shells[index].emit("\r\nwork \(index)")
            try #require(await waitUntil { scene.canvas.frameViews[index].text.contains("work \(index)") })
        }
        service.current.shells[1].folder = inside
        try #require(await waitUntil { scene.controller.connection.terminals.last?.folder == inside })
        let frames = scene.canvas.frameViews.map(\.frame)
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        service.crash()
        let moved = place.appending(path: "pedidos").path
        try FileManager.default.moveItem(atPath: a.folder, toPath: moved)

        let again = Scene(base: scene.base, connect: service.connect)
        await again.controller.start()
        let layout = try Data(contentsOf: again.folder.appending(path: "\(a.id.uuidString.lowercased()).json"))
        let dialog = try await again.dialog("Localizar app-pedidos")
        #expect(again.canvas.welcomeView != nil && again.canvas.frameViews.isEmpty)
        #expect(service.current.shells.isEmpty)
        #expect(try Data(contentsOf: again.folder.appending(path: "\(a.id.uuidString.lowercased()).json")) == layout)
        again.picker.answers = [moved]
        again.click(dialog.confirmButton)

        #expect(await waitUntil { again.canvas.frameViews.map(\.state.situation) == [.live, .live] })
        #expect(again.canvas.frameViews.map(\.frame) == frames)
        // The disk may spell the path without its links.
        let folders = service.current.shells.map(\.folder)
        #expect(folders.count == 2 && folders[0].hasSuffix("/pedidos") && folders[1].hasSuffix("/pedidos/api"))
        #expect(again.canvas.notice?.text.text == "Pasta localizada. Layout restaurado.")
        #expect(await waitUntil {
            again.canvas.frameViews.enumerated().allSatisfy { $1.text.contains("work \($0)") && $1.text.contains("Sessão restaurada") }
        })
    }

    enum WayBack: CaseIterable { case panel, menu, locate }

    @Test(arguments: WayBack.allCases)
    func `a folder that is back in its place opens the project with new shells`(way: WayBack) async throws {
        defer { cleanUp() }
        let a = try project("app-pedidos"), service = RestartingService()
        let inside = URL(filePath: a.folder).appending(path: "api").path
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        let scene = Scene(projects: [a], connect: service.connect)
        await scene.controller.start()
        for index in 0..<2 {
            try await scene.openAny(CGRect(x: 100 + CGFloat(index) * 300, y: 100, width: 540, height: 342))
            service.current.shells[index].emit("\r\nwork \(index)")
            try #require(await waitUntil { scene.canvas.frameViews[index].text.contains("work \(index)") })
        }
        service.current.shells[1].folder = inside
        try #require(await waitUntil { scene.controller.connection.terminals.last?.folder == inside })
        let ids = scene.canvas.frameViews.map(\.id), frames = scene.canvas.frameViews.map(\.frame)
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        service.crash()
        let away = place.appending(path: "away").path
        try FileManager.default.moveItem(atPath: a.folder, toPath: away)

        let again = Scene(base: scene.base, connect: service.connect)
        await again.controller.start()
        _ = try await again.dialog("Localizar app-pedidos")
        again.esc()
        try FileManager.default.moveItem(atPath: away, toPath: a.folder)
        again.picker.answers = [a.folder]
        switch way {
        case .panel: await again.controller.enter(a.id)
        case .menu: await again.controller.chooseFolder()
        case .locate: await again.controller.locate(a.id)
        }
        #expect(await waitUntil { again.canvas.frameViews.map(\.state.situation) == [.live, .live] })
        #expect(again.controller.list.workspaces.map(\.id) == [a.id])
        #expect(again.canvas.frameViews.map(\.id) == ids && again.canvas.frameViews.map(\.frame) == frames)
        // The disk may spell the path without its links.
        let folders = again.canvas.frameViews.map(\.state.folder)
        #expect(service.current.shells.count == 2)
        #expect(folders[0].hasSuffix("/app-pedidos") && folders[1].hasSuffix("/app-pedidos/api"))
        #expect(await waitUntil { again.canvas.frameViews.enumerated().allSatisfy { $1.text.contains("work \($0)") } })
        #expect(again.canvas.welcomeView == nil)
        #expect(again.canvas.notice?.text.text == (way == .locate ? "Pasta localizada. Layout restaurado." : nil))
    }

    @Test func `choosing the project on the screen also brings back the terminal whose folder returned`() async throws {
        defer { cleanUp() }
        let a = try project("app-pedidos"), service = RestartingService()
        let inside = URL(filePath: a.folder).appending(path: "api").path
        let scene = Scene(projects: [a], connect: service.connect)
        await scene.controller.start()
        try await scene.openAny(CGRect(x: 100, y: 100, width: 540, height: 342))
        service.current.shells[0].folder = inside
        try #require(await waitUntil { scene.controller.connection.terminals.last?.folder == inside })
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        service.crash()

        let again = Scene(base: scene.base, connect: service.connect)
        await again.controller.start()
        #expect(again.canvas.frameViews.map(\.state.situation) == [.folderMissing])
        try FileManager.default.createDirectory(atPath: inside, withIntermediateDirectories: true)
        again.picker.answers = [a.folder]
        await again.controller.chooseFolder()
        #expect(await waitUntil { again.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(await waitUntil { again.canvas.notice?.notice == .alreadyOpen("app-pedidos") })
    }

    enum Returned: CaseIterable { case itself, withoutGit, another, nothing }

    @Test(arguments: Returned.allCases)
    func `giving up on showing the folder brings the shells back only if the project is in its place again`(
        returned: Returned
    ) async throws {
        defer { cleanUp() }
        var a = try project("app-pedidos")
        let service = RestartingService(), away = place.appending(path: "away").path
        let git = try #require(GitCommand(home: place.path))
        func makeRepository(_ name: String) async throws -> String {
            for arguments in [["init", "-b", "main"], ["commit", "--allow-empty", "-m", name]] {
                _ = try await runGit(git, home: place.path, in: a.folder, arguments)
            }
            return try await runGit(git, home: place.path, in: a.folder, ["rev-parse", "HEAD"])
        }
        if returned != .withoutGit { a.firstCommit = try await makeRepository("app-pedidos") }
        let scene = Scene(projects: [a], connect: service.connect)
        await scene.controller.start()
        try await scene.openAny(CGRect(x: 100, y: 100, width: 540, height: 342))
        service.isDown = true
        service.crash()
        _ = try await scene.notice("Reconectando…")
        try FileManager.default.moveItem(atPath: a.folder, toPath: away)
        service.isDown = false
        let notice = try await scene.notice("A pasta app-pedidos não foi encontrada.")
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing])
        // What it reads from here on is only because of the folder picker.
        let canvas = try #require(scene.window.controller)
        try #require(await waitUntil { !canvas.isReadingWorktrees })

        switch returned {
        case .itself, .withoutGit:
            scene.picker.whilePicking = { try FileManager.default.moveItem(atPath: away, toPath: a.folder) }
            scene.click(try #require(notice.button))
            // What stays is about the service, which did stop.
            #expect(await waitUntil {
                scene.canvas.frameViews.map(\.state.situation) == [.live]
                    && [nil, .serviceStopped].contains(scene.canvas.notice?.notice)
            })
            #expect(shells(service) == ["app-pedidos"])
        case .another, .nothing:
            if returned == .another {
                try create(a.folder)
                _ = try await makeRepository("outro")
            }
            // Only comes back when there is nothing else to try.
            await scene.controller.locate(a.id)
            #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.current.shells.isEmpty)
            #expect(scene.canvas.notice === notice)
        }
        #expect(scene.picker.questions.count == 1 && scene.canvas.dialog == nil)
        #expect(scene.controller.list.workspaces.map(\.folder) == [a.folder])
    }

    /// The project may be the main worktree of its repository or a linked one.
    @Test(arguments: [true, false], [true, false])
    func `giving up on showing a folder inside the project brings its shell back only if the project is the same`(
        isSame: Bool, isLinked: Bool
    ) async throws {
        defer { cleanUp() }
        var a = try project("app-pedidos")
        let repository = isLinked ? try project("principal").folder : a.folder
        let another = try project("outro").folder, inside = a.folder + "/api", away = place.appending(path: "away").path
        let service = RestartingService(), git = try #require(GitCommand(home: place.path))
        for folder in [repository, another] {
            for arguments in [["init", "-b", "main"], ["commit", "--allow-empty", "-m", folder]] {
                _ = try await runGit(git, home: place.path, in: folder, arguments)
            }
        }
        if isLinked {
            _ = try await runGit(git, home: place.path, in: repository, ["worktree", "add", "-b", "feat/linked", a.folder])
        }
        a.firstCommit = try await runGit(git, home: place.path, in: a.folder, ["rev-parse", "HEAD"])
        let scene = Scene(projects: [a], connect: service.connect)
        await scene.controller.start()
        try await scene.openAny(CGRect(x: 100, y: 100, width: 540, height: 342))
        service.current.shells[0].folder = inside
        try #require(await waitUntil { scene.controller.connection.terminals.last?.folder == inside })
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        service.crash()

        let again = Scene(base: scene.base, connect: service.connect)
        await again.controller.start()
        let notice = try await again.notice("A pasta api não foi encontrada.")
        let canvas = try #require(again.window.controller)
        try #require(await waitUntil { !canvas.isReadingWorktrees })
        // What that reading asked for by itself also ends first.
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        try #require(await waitUntil { !again.controller.connection.isReopening })
        #expect(again.canvas.frameViews.map(\.state.situation) == [.folderMissing])
        again.picker.whilePicking = {
            if !isSame {
                try FileManager.default.moveItem(atPath: a.folder, toPath: away)
                try FileManager.default.moveItem(atPath: another, toPath: a.folder)
            }
            try create(inside)
        }
        // Only comes back when there is nothing else to try.
        await canvas.locate(inside)
        #expect(again.picker.questions == ["Localize a pasta api."])
        if isSame {
            #expect(await waitUntil { again.canvas.frameViews.map(\.state.situation) == [.live] })
            #expect(shells(service) == ["app-pedidos/api"])
        } else {
            #expect(again.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.current.shells.isEmpty)
            #expect(again.canvas.notice === notice)
        }
    }

    /// A reading of the worktrees is of whatever repository is in the folder, and says that it is ready.
    @Test(arguments: [true, false])
    func `no shell opens by itself while another repository is in the place of the project`(isLinked: Bool) async throws {
        defer { cleanUp() }
        var a = try project("app-pedidos")
        // As Git tells it, or no worktree would have the terminal inside.
        let resolved = try #require(realpath(a.folder, nil))
        defer { free(resolved) }
        a.folder = String(cString: resolved)
        let repository = isLinked ? try project("principal").folder : a.folder
        let another = try project("outro").folder, inside = a.folder + "/api", away = place.appending(path: "away").path
        let service = RestartingService(), git = try #require(GitCommand(home: place.path))
        for folder in [repository, another] {
            for arguments in [["init", "-b", "main"], ["commit", "--allow-empty", "-m", folder]] {
                _ = try await runGit(git, home: place.path, in: folder, arguments)
            }
        }
        if isLinked {
            _ = try await runGit(git, home: place.path, in: repository, ["worktree", "add", "-b", "feat/linked", a.folder])
        }
        a.firstCommit = try await runGit(git, home: place.path, in: a.folder, ["rev-parse", "HEAD"])
        let scene = Scene(projects: [a], connect: service.connect)
        await scene.controller.start()
        try await scene.openAny(CGRect(x: 100, y: 100, width: 540, height: 342))
        service.current.shells[0].folder = inside
        try #require(await waitUntil { scene.controller.connection.terminals.last?.folder == inside })
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        service.crash()

        try FileManager.default.moveItem(atPath: a.folder, toPath: away)
        try FileManager.default.moveItem(atPath: another, toPath: a.folder)
        let again = Scene(base: scene.base, connect: service.connect)
        await again.controller.start()
        let notice = try await again.notice("A pasta api não foi encontrada.")
        let canvas = try #require(again.window.controller)
        try #require(await waitUntil { !canvas.isReadingWorktrees })
        try create(inside)
        let before = service.requests.count
        canvas.worktrees.refresh()
        #expect(await !waitUntil(.seconds(1)) { !service.current.shells.isEmpty })
        #expect(again.canvas.frameViews.map(\.state.situation) == [.folderMissing] && again.canvas.notice === notice)
        // It asked what is there, and did not go on asking. What came from the start may still count.
        let looks = service.requests.dropFirst(before).count { if case .inspectFolder = $0 { true } else { false } }
        #expect((1...3).contains(looks))

        try FileManager.default.moveItem(atPath: a.folder, toPath: another)
        try FileManager.default.moveItem(atPath: away, toPath: a.folder)
        try create(inside)
        canvas.worktrees.refresh()
        #expect(await waitUntil { again.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(shells(service) == ["app-pedidos/api"])
        // Nothing else opens a shell that waits.
        #expect(lists(service.requests.dropFirst(before)) == 0)
    }

    // MARK: Another folder in the old place

    /// `app-pedidos` after its folder went to `pedidos`, with the question about it already dismissed. It has a terminal in its
    /// folder, another in `sub` and a third one in `avulsa`, which is gone. `site-pessoal`, also gone, has one more.
    private struct Moved {
        let scene: Scene
        let service: RestartingService
        let app, site: Workspace
        let folder, outside: String
        let ids: [TerminalID]
        let frames: [CGRect]
    }

    private func moveProject(openingDelay: Duration = .seconds(60)) async throws -> Moved {
        let app = try project("app-pedidos"), site = try project("site-pessoal"), service = RestartingService()
        let outside = place.appending(path: "avulsa").path, folder = place.appending(path: "pedidos").path
        let first = Scene(projects: [app, site], connect: service.connect)
        await first.controller.start()
        for index in 0..<3 { try await first.openAny(CGRect(x: 100 + CGFloat(index) * 150, y: 100, width: 540, height: 342)) }
        service.current.shells[1].folder = app.folder + "/sub"
        service.current.shells[2].folder = outside
        try #require(await waitUntil {
            first.controller.connection.terminals.map(\.folder) == [app.folder, app.folder + "/sub", outside]
        })
        let ids = first.canvas.frameViews.map(\.id), frames = first.canvas.frameViews.map(\.frame)
        await first.controller.enter(site.id)
        try await first.openAny(CGRect(x: 100, y: 100, width: 540, height: 342))
        await first.controller.enter(app.id)
        #expect(await first.controller.quit())
        first.controller.shutDown()
        service.crash()
        try FileManager.default.moveItem(atPath: app.folder, toPath: folder)
        try create(folder + "/sub")
        try FileManager.default.removeItem(atPath: site.folder)

        let scene = Scene(base: first.base, openingDelay: openingDelay, connect: service.connect)
        await scene.controller.start()
        _ = try await scene.dialog("Localizar app-pedidos")
        scene.esc()
        return Moved(scene: scene, service: service, app: app, site: site, folder: folder, outside: outside, ids: ids, frames: frames)
    }

    private func create(_ folder: String) throws {
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    /// Where each shell of the service in use started, inside `place`. The disk may spell the rest without its links.
    private func shells(_ service: RestartingService) -> [String] {
        service.current.shells.map { $0.folder.components(separatedBy: place.lastPathComponent + "/").last ?? "" }
    }

    private func lists(_ requests: some Sequence<Request>) -> Int {
        requests.count { if case .list = $0 { true } else { false } }
    }

    private func isReadingFolder(_ requests: some Sequence<Request>) -> Bool {
        requests.contains { if case .inspectFolder = $0 { true } else { false } }
    }

    enum OldPlace: CaseIterable { case another, anotherWithPanel, itself }

    @Test(arguments: OldPlace.allCases)
    func `showing where the folder is opens one shell for each terminal, and none in what came to the old place`(
        old: OldPlace
    ) async throws {
        defer { cleanUp() }
        let moved = try await moveProject(), scene = moved.scene, service = moved.service, app = moved.app
        let before = service.requests.count
        func asked() -> ArraySlice<Request> { service.requests.dropFirst(before) }
        scene.picker.whilePicking = {
            if old == .itself { return try FileManager.default.moveItem(atPath: moved.folder, toPath: app.folder) }
            for folder in [app.folder + "/sub", moved.outside] { try create(folder) }
            if old == .anotherWithPanel { service.stall = .everything }
        }
        scene.picker.answers = [old == .itself ? app.folder : moved.folder]
        let locating = Task { await scene.controller.locate(app.id) }
        if old == .anotherWithPanel {
            try #require(await waitUntil { isReadingFolder(asked()) })
            scene.window.switchProject(nil)
            #expect(scene.canvas.workspacePanel != nil)
            // Whatever it asks for goes out now, behind the reading.
            for _ in 0..<20 { await Task.yield() }
            service.stall = nil
        }
        await locating.value

        #expect(lists(asked()) == 0)
        #expect(shells(service) == (old == .itself ? ["app-pedidos", "app-pedidos/sub"] : ["pedidos", "pedidos/sub", "avulsa"]))
        let reopened = asked().compactMap { if case .reopen(let id, _, _) = $0 { id } else { nil } }
        #expect(reopened == moved.ids)
        #expect(await waitUntil {
            scene.canvas.frameViews.map(\.state.situation) == [.live, .live, old == .itself ? .folderMissing : .live]
        })
        #expect(scene.canvas.frameViews.map(\.id) == moved.ids && scene.canvas.frameViews.map(\.frame) == moved.frames)

        try await scene.openAny(CGRect(x: 100, y: 470, width: 540, height: 242))
        guard let request = asked().first(where: { if case .open = $0 { true } else { false } }),
              case .open(_, let project, let folder, _, _, _, _) = request else {
            Issue.record("no request to open the new terminal")
            return
        }
        let selectedFolder = old == .itself ? app.folder : moved.folder
        let resolved = try #require(realpath(selectedFolder, nil))
        defer { free(resolved) }
        #expect(project == app.id && folder == String(cString: resolved))
        #expect(service.current.shells.last?.folder == folder)

        // From here on the panel asks for the list again.
        scene.window.switchProject(nil)
        #expect(await waitUntil { lists(asked()) == 1 })
    }

    enum Refused: CaseIterable { case gone, closed, otherProject, noFolder, cancelled }

    @Test(arguments: Refused.allCases)
    func `a folder that is not taken leaves the project as it was, and the terminals of the others free to come back`(
        refused: Refused
    ) async throws {
        defer { cleanUp() }
        let moved = try await moveProject(), scene = moved.scene, service = moved.service
        try create(moved.site.folder)
        let closed = place.appending(path: "fechada").path, before = service.requests.count
        try create(closed)
        try #require(chmod(closed, 0) == 0)
        defer { chmod(closed, 0o700) }
        let (chosen, title): (String?, String?) = switch refused {
        case .gone: (place.appending(path: "sumiu").path, "Não foi possível abrir a pasta")
        case .closed: (closed, "Sem acesso à pasta")
        case .otherProject: (moved.site.folder, "Esta pasta é de outro projeto")
        case .noFolder: (nil, nil)
        case .cancelled: (moved.folder, nil)
        }
        scene.picker.answers = [chosen]
        if refused == .cancelled { service.stall = .everything }
        let locating = Task { await scene.controller.locate(moved.app.id) }
        if refused == .cancelled {
            try #require(await waitUntil { isReadingFolder(service.requests.dropFirst(before)) })
            scene.controller.cancelReading()
            service.stall = nil
        }
        await locating.value
        #expect(scene.canvas.dialog?.title.text == title)
        #expect(shells(service).isEmpty)
        #expect(scene.controller.list.workspace(moved.app.id)?.folder == moved.app.folder)

        if title != nil { scene.esc() }
        scene.window.switchProject(nil)
        #expect(await waitUntil { !service.current.shells.isEmpty })
        #expect(shells(service) == ["site-pessoal"])
    }

    @Test func `a terminal whose folder is not in the new place keeps its text and its notice`() async throws {
        defer { cleanUp() }
        let moved = try await moveProject(), scene = moved.scene
        try FileManager.default.removeItem(atPath: moved.folder + "/sub")
        scene.picker.answers = [moved.folder]
        await scene.controller.locate(moved.app.id)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live, .folderMissing, .folderMissing] })
        #expect(shells(moved.service) == ["pedidos"])
        #expect(scene.canvas.notice?.notice == .folderMissing(moved.app.folder + "/sub"))
    }

    @Test func `only a refresh still wanted is sent after a shell reopens`() async throws {
        defer { cleanUp() }
        let moved = try await moveProject(), service = moved.service, connection = moved.scene.controller.connection
        let before = service.requests.count
        service.stall = .everything
        defer { service.stall = nil }
        let reopening = Task.immediate { await connection.reopen([(id: moved.ids[0], folder: moved.folder)]) }
        try #require(await waitUntil { service.requests.count > before })

        var isCurrent = true
        let superseded = Task.immediate { await connection.refreshTerminals { isCurrent } }
        let cancelled = Task.immediate { await connection.refreshTerminals { true } }
        let current = Task.immediate { await connection.refreshTerminals { true } }
        isCurrent = false
        cancelled.cancel()
        service.stall = nil

        await reopening.value
        await superseded.value
        await cancelled.value
        await current.value
        let requests = service.requests.dropFirst(before)
        #expect(lists(requests) == 1)
        guard case .reopen(let id, let folder, _)? = requests.first else {
            Issue.record("the shell did not reopen before the list request")
            return
        }
        #expect(id == moved.ids[0] && folder == moved.folder)
        #expect(shells(service) == ["pedidos"])
    }

    @Test func `the reading also waits for the terminals whose folder is back, and giving up on it changes nothing`() async throws {
        defer { cleanUp() }
        let moved = try await moveProject(openingDelay: .milliseconds(60)), scene = moved.scene
        try create(moved.site.folder)
        moved.service.holdsLists = true
        let entering = Task { await scene.controller.enter(moved.site.id) }
        #expect(await waitUntil { scene.canvas.openingView != nil })
        #expect(scene.canvas.openingView?.model.projectName == "site-pessoal")
        scene.esc()
        #expect(scene.canvas.openingView == nil && scene.canvas.welcomeView != nil)
        moved.service.holdsLists = false
        await entering.value
        #expect(scene.canvas.welcomeView != nil && scene.canvas.dialog == nil && scene.canvas.frameViews.isEmpty)
    }

    // MARK: What the version before left

    /// Written by the version 7 of the protocol, which knew of one project only and kept no list. The data is made up.
    private enum VersionSeven {
        static let ids = ["9B3BE99D-C4CB-485F-BCB6-DB82CF201F73", "7C69F1C5-3BC7-4287-984D-7761374B9434"]
        static let terminals = """
        {
          "terminals" : [
            {
              "folder" : "/private/tmp",
              "grid" : {
                "columns" : 63,
                "rows" : 13
              },
              "id" : "\(ids[0])"
            },
            {
              "folder" : "/private/var",
              "grid" : {
                "columns" : 63,
                "rows" : 13
              },
              "id" : "\(ids[1])"
            }
          ],
          "version" : 1
        }
        """
        static let layout = """
        {
          "camera" : {
            "height" : 780,
            "scale" : 1.56,
            "width" : 1120,
            "x" : 179.4871794871795,
            "y" : 143.5897435897436
          },
          "id" : "6E65786F-0000-4000-8000-000000000001",
          "nodes" : [
            {
              "height" : 342,
              "terminal" : "\(ids[0])",
              "width" : 540,
              "x" : 100,
              "y" : 100
            },
            {
              "height" : 342,
              "terminal" : "\(ids[1])",
              "width" : 540,
              "x" : 400,
              "y" : 300
            }
          ],
          "version" : 1
        }
        """
        static let texts = ["%\nfirst terminal\n$ make", "%\nsecond terminal, açaí\n$ ls"]
    }

    @Test func `what the version before saved comes back in its project, with the same places and text`() async throws {
        defer { cleanUp() }
        let service = place.appending(path: "service"), text = service.appending(path: "text"), projects = place.appending(path: "projects")
        for folder in [text, projects] {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
        }
        try VersionSeven.terminals.write(to: service.appending(path: "terminals.json"), atomically: true, encoding: .utf8)
        try VersionSeven.layout.write(
            to: projects.appending(path: "6e65786f-0000-4000-8000-000000000001.json"), atomically: true, encoding: .utf8
        )
        for (id, content) in zip(VersionSeven.ids, VersionSeven.texts) {
            try content.write(to: text.appending(path: "\(id.lowercased()).txt"), atomically: true, encoding: .utf8)
        }

        let scene = Scene(service: TestService(folder: service), base: place, projects: nil)
        await scene.controller.start()
        #expect(scene.controller.list.workspaces.map(\.id) == [firstProject])
        #expect(scene.controller.list.workspaces.map(\.folder) == [Scene.home])
        #expect(scene.canvas.camera.scale == 1.56 && scene.canvas.camera.origin == CGPoint(x: 179.4871794871795, y: 143.5897435897436))
        let frameViews = scene.canvas.frameViews
        #expect(frameViews.map(\.id.value.uuidString) == VersionSeven.ids)
        #expect(frameViews.map(\.frame) == [
            CGRect(x: 100, y: 100, width: 540, height: 342), CGRect(x: 400, y: 300, width: 540, height: 342),
        ])
        #expect(frameViews.map(\.state.folder) == ["/private/tmp", "/private/var"])
        #expect(frameViews.allSatisfy { $0.state.situation == .live && $0.state.project == firstProject })
        #expect(await waitUntil { frameViews[0].text.contains("first terminal") && frameViews[1].text.contains("second terminal, açaí") })
        // The last command shows, and does not run again.
        #expect(frameViews[0].text.contains("$ make") && scene.service.shells.allSatisfy { $0.typed.isEmpty })
        #expect(scene.canvas.notice == nil && scene.canvas.dialog == nil)

        // From here on the file says it, and the next time nothing has to be guessed.
        let other = try project("site-pessoal")
        scene.picker.answers = [other.folder]
        await scene.controller.chooseFolder()
        try await scene.openAny(CGRect(x: 200, y: 200, width: 540, height: 342))
        let new = try #require(scene.controller.list.workspaces.first?.id)
        #expect(await scene.controller.quit())
        scene.controller.shutDown()
        let entries = TerminalStore(folder: service).load()
        #expect(entries.lost == 0 && entries.entries.map(\.project) == [firstProject, firstProject, new])
    }
}

@MainActor
private extension Scene {
    /// Of a service that the scene does not know.
    func openAny(_ area: CGRect) async throws {
        let count = canvas.frameViews.count
        drawArea(area)
        try #require(await waitUntil { self.canvas.frameViews.count == count + 1 })
    }
}
