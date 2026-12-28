import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

/// Quitting and coming back when there is more than one project, and what a Nexo with only one left on the disk.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct ManyProjectsTests {
    private let place = FileManager.default.temporaryDirectory.appending(path: "nexo-many-\(UUID())", directoryHint: .isDirectory)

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
        #expect(dialog.text.text == "Em execução: claude em app-pedidos e npm em site-pessoal.")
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
