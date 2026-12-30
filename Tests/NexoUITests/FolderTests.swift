import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

/// Real folders and repositories, and what the service says of them. Git does not know the settings of whoever runs this.
private final class Disk: @unchecked Sendable {
    /// Without links, as in the list.
    let base: String
    private let git: GitCommand
    private let inspector: FolderInspector
    private let lock = NSLock()
    private var _answers: [String: FolderReport] = [:]
    private var _held: Set<String> = []
    private var _asked: [String] = []

    init(gitTimeout: Duration = .seconds(30)) throws {
        let folder = TestFolder.new("disk")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let resolved = try #require(realpath(folder.path, nil))
        defer { free(resolved) }
        base = String(cString: resolved)
        git = try #require(GitCommand(home: base))
        inspector = FolderInspector(git: git, presenceTimeout: .seconds(60), gitTimeout: gitTimeout, gitPatience: gitTimeout)
    }

    /// Instead of what the disk says.
    func answer(_ folder: String, _ report: FolderReport) { lock.withLock { _answers[folder] = report } }
    /// While held, the reading of this folder does not end.
    func hold(_ folder: String) { lock.withLock { _ = _held.insert(folder) } }
    func release(_ folder: String) { lock.withLock { _ = _held.remove(folder) } }
    func wasAsked(_ folder: String) -> Bool { lock.withLock { _asked.contains(folder) } }

    @Sendable func inspect(_ folder: String, _ check: FolderCheck) async -> FolderReport {
        lock.withLock { _asked.append(folder) }
        while lock.withLock({ _held.contains(folder) }) { try? await Task.sleep(for: .milliseconds(10)) }
        if let answer = lock.withLock({ _answers[folder] }) { return answer }
        return await inspector.inspect(folder, check)
    }

    func folder(_ name: String) throws -> String {
        let path = base + "/" + name
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func move(_ folder: String, to name: String) throws -> String {
        let path = base + "/" + name
        try FileManager.default.moveItem(atPath: folder, toPath: path)
        return path
    }

    func close(_ folder: String) throws { try #require(chmod(folder, 0) == 0) }

    @discardableResult
    func run(_ folder: String, _ arguments: String...) async throws -> String {
        try await runGit(git, home: base, in: folder, arguments)
    }

    /// With one commit, unlike that of any other.
    func repository(_ name: String, branch: String = "main") async throws -> (folder: String, commit: String) {
        let path = try folder(name)
        try await run(path, "init", "-b", branch)
        try await run(path, "commit", "--allow-empty", "-m", name)
        return (path, try await run(path, "rev-parse", "HEAD"))
    }

    func cleanUp() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? [] { chmod(base + "/" + name, 0o700) }
        try? FileManager.default.removeItem(atPath: base)
    }
}

private func project(_ folder: String, commit: String? = nil) -> Workspace {
    var workspace = Workspace(id: UUID(), folder: folder)
    workspace.firstCommit = commit
    return workspace
}

@MainActor
private extension Scene {
    func layoutURL(_ project: Workspace) -> URL { folder.appending(path: "\(project.id.uuidString.lowercased()).json") }

    func bytes(_ project: Workspace) throws -> Data { try Data(contentsOf: layoutURL(project)) }

    /// As left by a visit in which this terminal was open.
    func writeLayout(_ project: Workspace, scale: CGFloat = 0.8) throws {
        try LayoutFile(base: base, id: project.id).write(CanvasDocument(
            id: project.id, nodes: [CanvasNode(terminal: UUID(), frame: CGRect(x: 300, y: 200, width: 540, height: 342))],
            camera: SavedCamera(camera: Camera(origin: CGPoint(x: 30, y: 40), scale: scale), viewport: Metrics.minWindow)
        ))
    }

    var folders: [String] { controller.list.workspaces.map(\.folder) }

    /// The dialog, as the person reads it: the title, the lines and the button that goes on.
    var said: [String]? {
        canvas.dialog.map { [$0.title.text] + $0.lines.map(\.text) + [$0.confirmButton.label.text] }
    }

    func choose(_ folder: String?) async {
        picker.answers = [folder]
        await controller.chooseFolder()
    }

    func locate(_ project: Workspace, _ folder: String?) async {
        picker.answers = [folder]
        await controller.locate(project.id)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct OpenFolderTests {
    private let disk: Disk

    init() throws { disk = try Disk() }

    private func start(_ projects: [Workspace]) async -> Scene {
        let scene = Scene(service: TestService(inspectFolder: disk.inspect), projects: projects)
        await scene.controller.start()
        return scene
    }

    @Test func `a folder makes one project, however it is chosen, and giving up changes nothing`() async throws {
        defer { disk.cleanUp() }
        let first = project(try disk.folder("first")), scene = await start([first])
        await scene.choose(nil)
        #expect(scene.folders == [first.folder] && scene.controller.document.id == first.id)

        let folder = try disk.folder("app-pedidos"), link = disk.base + "/shortcut"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: folder)
        await scene.choose(folder)
        let id = scene.controller.document.id
        #expect(scene.folders == [folder, first.folder] && id != first.id && scene.canvas.frameViews.isEmpty)
        #expect(scene.listFile.read() == .current(scene.controller.list))

        let shouted = disk.base + "/APP-PEDIDOS"
        let spellings = [folder, folder + "/", link] + (FileManager.default.fileExists(atPath: shouted) ? [shouted] : [])
        for spelling in spellings {
            await scene.choose(spelling)
            #expect(scene.folders == [folder, first.folder] && scene.controller.document.id == id, "\(spelling)")
            await scene.controller.enter(first.id)
            await scene.choose(spelling)
            #expect(scene.folders == [folder, first.folder] && scene.controller.document.id == id, "\(spelling)")
        }
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
    }

    @Test func `a folder whose name only changed case, or that the list has through a link, is still the same project`() async throws {
        defer { disk.cleanUp() }
        let real = try disk.folder("real"), folder = try disk.folder("real/App")
        try FileManager.default.createSymbolicLink(atPath: disk.base + "/link", withDestinationPath: real)
        let other = project(try disk.folder("other")), linked = project(disk.base + "/link/App")
        // Another folder with the same name is another project.
        let namesake = try disk.folder("elsewhere/app")
        let scene = await start([other, linked])
        await scene.choose(folder)
        #expect(scene.controller.document.id == linked.id && scene.controller.list.workspaces.count == 2)
        await scene.choose(namesake)
        #expect(scene.folders == [namesake, linked.folder, other.folder])

        guard FileManager.default.fileExists(atPath: disk.base + "/OTHER") else { return }
        await scene.choose(try disk.move(other.folder, to: "Other"))
        #expect(scene.controller.document.id == other.id && scene.controller.list.workspaces.count == 3)
    }

    @Test(arguments: ["-loja nova", "açaí \"2\"; x", "two\nlines"])
    func `a terminal starts in the folder of its project, whatever the name`(name: String) async throws {
        defer { disk.cleanUp() }
        let scene = await start([project(try disk.folder("first"))]), folder = try disk.folder(name)
        await scene.choose(folder)
        scene.pickTool()
        scene.mouse(.leftMouseDown, 200, 200)
        scene.mouse(.leftMouseDragged, 700, 600)
        let shown = try #require(scene.canvas.preview?.folder.text)
        #expect(shown.hasSuffix(name.replacing("\n", with: "")) && !shown.contains("\n"))
        scene.mouse(.leftMouseUp, 700, 600)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        #expect(scene.service.shells.map(\.folder) == [folder])
    }

    @Test(.enabled(if: hasPTY, "the system refused to open a PTY"), arguments: ["-loja nova", "açaí \"2\"; x", "two\nlines"])
    func `a real shell starts there too`(name: String) async throws {
        defer { disk.cleanUp() }
        let scene = Scene(service: TestService(realShell: ()), projects: [project(try disk.folder("first"))])
        await scene.controller.start()
        let folder = try disk.folder(name)
        await scene.choose(folder)
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        // What macOS says of the process.
        let states = try await scene.controller.connection.client?.request(.list, as: Session.self)
        #expect(states?.terminals.map(\.folder) == [folder])
        let id = scene.canvas.frameViews[0].id
        _ = try await scene.controller.connection.client?.request(.close(id, evenIfRunning: true), as: CloseResult.self)
    }

    // MARK: Git

    @Test func `the list keeps what Git says, and a folder without it opens the same`() async throws {
        defer { disk.cleanUp() }
        let scene = await start([project(try disk.folder("first"))])
        let plain = try disk.folder("plain"), empty = try disk.folder("empty")
        try await disk.run(empty, "init", "-b", "main")
        let (work, commit) = try await disk.repository("work", branch: "feature/filtros")
        let (detached, other) = try await disk.repository("detached")
        try await disk.run(detached, "checkout", "--detach")
        let broken = try await disk.repository("broken").folder
        try "garbage".write(toFile: broken + "/.git/HEAD", atomically: true, encoding: .utf8)

        let expected: [(folder: String, usesGit: Bool?, branch: String?, commit: String?)] = [
            (plain, false, nil, nil), (empty, true, "main", nil), (work, true, "feature/filtros", commit),
            (detached, true, nil, other), (broken, nil, nil, nil),
        ]
        for (index, wanted) in expected.enumerated() {
            await scene.choose(wanted.folder)
            let saved = try #require(scene.controller.list.workspaces.first)
            #expect(saved.folder == wanted.folder && saved.usesGit == wanted.usesGit, "\(index)")
            #expect(saved.branch == wanted.branch && saved.firstCommit == wanted.commit, "\(index)")
            #expect(scene.listFile.read() == .current(scene.controller.list))
            scene.drawArea()
            #expect(await waitUntil { scene.canvas.frameViews.count == 1 && scene.service.shells.count == index + 1 })
            #expect(scene.service.shells.last?.folder == wanted.folder && scene.canvas.dialog == nil)
        }
    }

    @Test func `entering a project reads the branch again, and never changes the commit it is known by`() async throws {
        defer { disk.cleanUp() }
        let (folder, commit) = try await disk.repository("work"), old = String(repeating: "0a", count: 20)
        let first = project(try disk.folder("first")), known = project(folder, commit: old), scene = await start([first, known])
        await scene.controller.enter(known.id)
        #expect(await waitUntil { scene.controller.list.workspace(known.id)?.branch == "main" })
        #expect(scene.controller.list.workspace(known.id)?.firstCommit == old && commit != old)
        await scene.controller.enter(first.id)
        try await disk.run(folder, "checkout", "-b", "fix")
        await scene.controller.enter(known.id)
        #expect(await waitUntil { scene.controller.list.workspace(known.id)?.branch == "fix" })
    }

    // MARK: While reading

    @Test func `giving up on a slow folder leaves everything as it was, even after the answer`() async throws {
        defer { disk.cleanUp() }
        let first = project(try disk.folder("first")), slow = try disk.folder("slow"), scene = await start([first])
        let frameView = try await scene.open()
        disk.hold(slow)
        let choosing = Task { await scene.choose(slow) }
        try #require(await waitUntil { disk.wasAsked(slow) })
        // The terminals go on meanwhile.
        scene.type("echo ok")
        #expect(await waitUntil { scene.service.shells[0].typed == "echo ok\r" })
        scene.controller.cancelReading()
        disk.release(slow)
        await choosing.value
        #expect(scene.folders == [first.folder] && scene.controller.document.id == first.id && scene.canvas.dialog == nil)
        #expect(scene.canvas.frameViews.map(\.id) == [frameView.id] && frameView.isFocused)
    }

    @Test func `a project chosen while a folder is read wins`() async throws {
        defer { disk.cleanUp() }
        let a = project(try disk.folder("a")), b = project(try disk.folder("b")), slow = try disk.folder("slow")
        let scene = await start([a, b])
        disk.hold(slow)
        let choosing = Task { await scene.choose(slow) }
        try #require(await waitUntil { disk.wasAsked(slow) })
        await scene.controller.enter(b.id)
        disk.release(slow)
        await choosing.value
        #expect(scene.controller.document.id == b.id && scene.controller.list.workspaces.map(\.id) == [b.id, a.id])
    }

    // MARK: Refused

    @Test func `a folder that does not open says why, and makes no project`() async throws {
        defer { disk.cleanUp() }
        let first = project(try disk.folder("first")), scene = await start([first])
        let closed = try disk.folder("Projetos"), good = try disk.folder("good"), slow = try disk.folder("slow")
        try disk.close(closed)
        disk.answer(slow, .notResponding)
        await scene.choose(closed)
        #expect(scene.said == [
            "Sem acesso à pasta", "O macOS não permitiu ler a pasta Projetos.", "Selecione uma pasta a que você tenha acesso.",
            "Escolher pasta…",
        ])
        scene.esc()
        for folder in [disk.base + "/gone", disk.base + String(repeating: "/abcdefghi", count: 110), slow] {
            await scene.choose(folder)
            #expect(scene.said == [
                "Não foi possível abrir a pasta", "A pasta mudou de lugar ou está indisponível.", "Escolher pasta…",
            ])
            #expect(scene.folders == [first.folder] && scene.controller.document.id == first.id)
            scene.esc()
        }
        await scene.choose(closed)
        // The button asks for another one.
        scene.picker.answers = [good]
        scene.click(try #require(scene.canvas.dialog?.confirmButton))
        #expect(await waitUntil { scene.folders == [good, first.folder] })
        #expect(scene.canvas.dialog == nil)
    }

    @Test func `the menu opens a folder, but not behind a question`() async throws {
        defer { disk.cleanUp() }
        let scene = await start([project(try disk.folder("first"))])
        let item = try #require(NexoApp.menu().item(withTitle: "Projeto")?.submenu?.item(withTitle: "Abrir pasta…"))
        #expect(item.keyEquivalent == "o" && item.keyEquivalentModifierMask == .command)
        var opened = 0
        scene.window.onOpenFolder = { opened += 1 }
        #expect(scene.window.validateMenuItem(item))
        #expect(scene.window.tryToPerform(try #require(item.action), with: item) && opened == 1)
        await scene.choose(disk.base + "/gone")
        try #require(scene.canvas.dialog != nil)
        #expect(!scene.window.validateMenuItem(item))
        let asked = scene.picker.questions.count
        await scene.controller.chooseFolder()
        #expect(scene.picker.questions.count == asked)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct FolderProblemTests {
    private let disk: Disk

    init() throws { disk = try Disk() }

    private func scene(_ projects: [Workspace]) -> Scene {
        Scene(service: TestService(inspectFolder: disk.inspect), projects: projects)
    }

    /// With the terminal of another window in it.
    private func openTerminal(_ project: Workspace, in service: TestService) async throws {
        let client = NexoClient(channel: try service.connect()) { _ in }
        defer { client.close() }
        _ = try await client.request(
            .open(id: TerminalID(), project: project.id, folder: project.folder, expectedBranch: nil, grid: Grid(columns: 63, rows: 13)),
            as: TerminalState.self
        )
    }

    private static let moved = ["A pasta mudou de lugar ou está indisponível.", "O layout salvo ficará intacto.", "Localizar pasta…"]

    @Test func `a project whose folder has a problem does not come to the screen, and nothing changes`() async throws {
        defer { disk.cleanUp() }
        let current = project(try disk.folder("app-pedidos"))
        let site = project(disk.base + "/site-pessoal"), slow = project(try disk.folder("lento"))
        let library = project("/Volumes/nexo-teste-ausente/biblioteca"), closed = project(try disk.folder("Fechada/fechado"))
        disk.answer(slow.folder, .notResponding)
        try disk.close(disk.base + "/Fechada")
        let scene = scene([current, site, slow, library, closed])
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        scene.window.setContentSize(Metrics.minWindow)
        scene.pinch(to: 0.8, at: CGPoint(x: 200, y: 200))
        let camera = scene.canvas.camera, others = [site, slow, library, closed]
        for project in others { try scene.writeLayout(project) }
        let before = try others.map(scene.bytes), list = scene.controller.list.workspaces.map(\.folder)

        let expected = [
            ["Localizar site-pessoal", site.folder] + Self.moved, ["Localizar lento", slow.folder] + Self.moved,
            [
                "Disco desconectado", "O projeto biblioteca está em um volume externo.",
                "Conecte o disco ou localize a pasta em outro lugar.", "Localizar pasta…",
            ],
            [
                "Sem acesso à pasta", "O macOS não permitiu ler a pasta fechado.", "Selecione uma pasta a que você tenha acesso.",
                "Escolher pasta…",
            ],
        ]
        for (project, words) in zip(others, expected) {
            for answer in 0..<3 {
                await scene.controller.enter(project.id)
                // Too long a path is cut in the middle.
                let said = try #require(scene.said)
                #expect(said.count == words.count && zip(said, words).allSatisfy { $0 == $1 || ($0.contains("…") && $1.hasPrefix("/")) })
                let dialog = try #require(scene.canvas.dialog)
                scene.window.layoutIfNeeded()
                #expect(scene.canvas.bounds.contains(dialog.card.frame))
                #expect(dialog.cancelButton.label.text == "Voltar" && scene.window.firstResponder === dialog.cancelButton)
                #expect(scene.controller.document.id == current.id && scene.canvas.camera == camera)
                #expect(scene.canvas.frameViews.map(\.id) == [frameView.id])
                switch answer {
                case 0: scene.click(dialog.cancelButton)
                case 1: scene.click(dialog.closeButton)
                default: scene.esc()
                }
                #expect(scene.canvas.dialog == nil && frameView.isFocused)
            }
        }
        // Not even on the way out.
        scene.controller.shutDown()
        #expect(try others.map(scene.bytes) == before)
        #expect(scene.controller.list.workspaces.map(\.folder) == list)
    }

    @Test func `with a live terminal the project opens without its folder`() async throws {
        defer { disk.cleanUp() }
        let current = project(try disk.folder("a")), alive = project(try disk.folder("vivo")), scene = scene([current, alive])
        try await openTerminal(alive, in: scene.service)
        try FileManager.default.removeItem(atPath: alive.folder)
        await scene.controller.start()
        await scene.controller.enter(alive.id)
        #expect(scene.controller.document.id == alive.id && scene.canvas.dialog == nil)
        let frameView = try #require(scene.canvas.frameViews.first)
        scene.service.shells[0].emit("alive")
        #expect(await waitUntil { frameView.text.contains("alive") })

        // The same when the app starts in it.
        let reopened = Scene(service: scene.service, base: scene.base)
        await reopened.controller.start()
        #expect(reopened.controller.document.id == alive.id && reopened.canvas.dialog == nil)
        #expect(reopened.canvas.frameViews.count == 1)
    }

    @Test func `a folder macOS closes leaves the project of before behind the question`() async throws {
        defer { disk.cleanUp() }
        let current = project(try disk.folder("a")), denied = project(try await disk.repository("negado").folder)
        try disk.close(denied.folder)
        let first = scene([current, denied])
        await first.controller.start()
        let frameView = try await first.open()
        for _ in 0..<2 {
            await first.controller.enter(denied.id)
            #expect(first.said?.first == "Sem acesso à pasta")
            #expect(first.controller.document.id == current.id && first.canvas.frameViews.map(\.id) == [frameView.id])
            #expect(first.controller.list.workspaces.map(\.id) == [current.id, denied.id])
            first.esc()
        }
        let known = try #require(first.controller.list.workspace(denied.id))
        #expect(known.branch == nil && known.usesGit == nil)

        // The app has no project of before when it starts, and shows the list.
        let starting = scene([denied, current])
        await starting.controller.start()
        #expect(starting.said?.first == "Sem acesso à pasta")
        #expect(starting.canvas.welcomeView?.model.mode == .recentOnly(starting.controller.list.workspaces))
    }

    @Test func `a folder macOS closes with its project on the screen is told once`() async throws {
        defer { disk.cleanUp() }
        let app = project(try await disk.repository("app-pedidos").folder), answers = FolderAnswers()
        let service = TestService(inspectFolder: disk.inspect)
        let scene = Scene(service: service, projects: [app], connect: { try await answers.connect(to: service.connect()) })
        await scene.controller.start()
        #expect(scene.controller.list.workspace(app.id)?.branch == "main")
        try disk.close(app.folder)
        // The tool looks at the folder.
        scene.pickTool()
        #expect(await waitUntil { scene.said?.first == "Sem acesso à pasta" })
        #expect(scene.controller.document.id == app.id && scene.controller.list.workspace(app.id)?.usesGit == nil)
        scene.esc()
        if scene.canvas.isToolActive { scene.pickTool() }
        let asked = await answers.asked
        scene.pickTool()
        try #require(scene.canvas.isToolActive)
        try #require(await waitUntil { await answers.asked > asked })
        try await scene.wait(for: answers)
        #expect(scene.canvas.dialog == nil && scene.controller.document.id == app.id)
    }

    @Test func `a Git that takes too long does not keep the project from opening, and its branch comes later`() async throws {
        defer { disk.cleanUp() }
        let current = project(try disk.folder("a")), slow = project(try await disk.repository("lento").folder)
        let asked = Record<Bool>(), released = Record<Bool>(), disk = self.disk
        let service = TestService(inspectFolder: { folder, check in
            if case .git = check, folder == slow.folder {
                asked.add(true)
                // The service opened the folder, and Git goes on.
                if asked.all.count == 1 { return .ready(path: folder, git: .notChecked) }
                while released.all.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
            }
            return await disk.inspect(folder, check)
        })
        let scene = Scene(service: service, projects: [current, slow])
        await scene.controller.start()
        await scene.controller.enter(slow.id)
        #expect(scene.controller.document.id == slow.id && scene.canvas.dialog == nil)
        #expect(scene.controller.list.workspace(slow.id)?.branch == nil)
        released.add(true)
        #expect(await waitUntil { scene.controller.list.workspace(slow.id)?.branch == "main" })
    }

    @Test func `an answer that comes late does not take the place of a newer one`() async throws {
        defer { disk.cleanUp() }
        let app = project(try disk.folder("app-pedidos")), readings = Record<String>()
        let released = Record<Bool>(), answers = FolderAnswers()
        let service = TestService(inspectFolder: { folder, check in
            func ready(_ branch: String) -> FolderReport {
                .ready(path: folder, git: .repository(branch: branch, hasCommits: false, firstCommit: nil))
            }
            guard case .git = check else { return .ready(path: folder, git: .notChecked) }
            readings.add(folder)
            switch readings.all.count {
            case 1: return ready("main")
            case 2:
                while released.all.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
                // The folder had a problem then, and that is over too.
                return .denied
            default: return ready("fix")
            }
        })
        let scene = Scene(service: service, projects: [app], connect: { try await answers.connect(to: service.connect()) })
        await scene.controller.start()
        #expect(scene.controller.list.workspace(app.id)?.branch == "main")
        // Each time, the tool asks again.
        scene.pickTool()
        try #require(await waitUntil { readings.all.count == 2 })
        scene.pickTool()
        scene.pickTool()
        try #require(await waitUntil { scene.controller.list.workspace(app.id)?.branch == "fix" })
        released.add(true)
        try await scene.wait(for: answers)
        #expect(scene.controller.list.workspace(app.id)?.branch == "fix" && scene.canvas.dialog == nil)
    }

    /// The denial comes from choosing the same folder or, with `isQuick`, from the quick look on the way into the project.
    @Test(arguments: [true, false])
    func `a reading from before a denial does not give the access back`(isQuick: Bool) async throws {
        defer { disk.cleanUp() }
        let app = project(try disk.folder("app-pedidos")), other = project(try disk.folder("other"))
        let readings = Record<Bool>(), released = Record<Bool>(), closed = Record<Bool>(), answers = FolderAnswers()
        let service = TestService(inspectFolder: { folder, check in
            let ready = FolderReport.ready(path: folder, git: .none)
            guard folder == app.folder else { return ready }
            guard case .git = check else { return isQuick && !closed.all.isEmpty ? .denied : ready }
            readings.add(true)
            switch readings.all.count {
            case 1: return ready
            case 2:
                // The folder opened, and Git goes on.
                while released.all.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
                return ready
            default: return .denied
            }
        })
        let scene = Scene(service: service, projects: [app, other]) { try await answers.connect(to: service.connect()) }
        await scene.controller.start()
        scene.pickTool()
        try #require(await waitUntil { readings.all.count == 2 })
        await scene.controller.enter(other.id)
        try #require(scene.controller.document.id == other.id)

        closed.add(true)
        if isQuick { await scene.controller.enter(app.id) } else { await scene.choose(app.folder) }
        #expect(scene.said?.first == "Sem acesso à pasta")
        scene.esc()
        released.add(true)
        try await scene.wait(for: answers)
        scene.window.switchProject(nil)
        #expect(try #require(scene.canvas.workspacePanel).model.folderBadges == [app.id: .denied])
        #expect(scene.controller.document.id == other.id)
    }

    /// The person chooses the folder of a project or, with `isLocating`, shows that it is still in the same place.
    @Test(arguments: [false, true])
    func `a denial that arrives while the person waits for a folder keeps its project off the screen`(isLocating: Bool) async throws {
        defer { disk.cleanUp() }
        let current = project(try disk.folder("current")), app = project(try disk.folder("app-pedidos"))
        let asked = Record<Bool>(), released = Record<Bool>()
        let service = TestService(inspectFolder: { folder, check in
            let ready = FolderReport.ready(path: folder, git: .none)
            guard folder == app.folder else { return ready }
            // The quick look of the panel comes later, and answers first.
            guard case .git = check else { return .denied }
            asked.add(true)
            while released.all.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
            return ready
        })
        // The card of the folder being read would close the panel.
        let scene = Scene(service: service, openingDelay: .seconds(60), projects: [current, app])
        await scene.controller.start()
        let choosing = Task {
            if isLocating { await scene.locate(app, app.folder) } else { await scene.choose(app.folder) }
        }
        try #require(await waitUntil { !asked.all.isEmpty })
        scene.window.switchProject(nil)
        let model = try #require(scene.canvas.workspacePanel).model
        try #require(await waitUntil { model.folderBadges[app.id] == .denied })

        released.add(true)
        await choosing.value
        #expect(scene.said?.first == "Sem acesso à pasta")
        #expect(scene.controller.document.id == current.id && scene.folders == [current.folder, app.folder])
    }

    // MARK: Locating

    @Test func `a folder that is not of the project is refused, and nothing changes`() async throws {
        defer { disk.cleanUp() }
        let (folder, commit) = try await disk.repository("app-pedidos"), site = project(try await disk.repository("site-pessoal").folder)
        let moved = project(folder, commit: commit), scene = scene([site, moved])
        _ = try disk.move(folder, to: "renamed")
        await scene.controller.start()
        try scene.writeLayout(moved)
        let before = try scene.bytes(moved), stranger = try await disk.repository("stranger").folder
        let broken = try await disk.repository("broken").folder, plain = try disk.folder("plain"), closed = try disk.folder("closed")
        try "garbage".write(toFile: broken + "/.git/HEAD", atomically: true, encoding: .utf8)
        try disk.close(closed)

        let kept = "O vínculo original e o layout continuam intactos.", title = "Esta pasta é de outro projeto"
        let other = [title, "A pasta escolhida não corresponde a app-pedidos.", kept, "Escolher outra pasta"]
        let unconfirmed = [title, "Não foi possível confirmar que esta pasta é de app-pedidos.", kept, "Escolher outra pasta"]
        for (chosen, words) in [(site.folder, other), (stranger, other), (plain, other), (broken, unconfirmed), (nil, nil)] {
            await scene.locate(moved, chosen)
            #expect(scene.said == words)
            scene.esc()
        }
        await scene.locate(moved, closed)
        #expect(scene.said?.first == "Sem acesso à pasta" && scene.said?.last == "Escolher pasta…")
        scene.esc()
        await scene.locate(moved, disk.base + "/gone")
        #expect(scene.said?.first == "Não foi possível abrir a pasta")

        // From here the person may choose again, still for the same project.
        scene.picker.answers = [stranger]
        scene.click(try #require(scene.canvas.dialog?.confirmButton))
        #expect(await waitUntil { scene.said == other })
        #expect(scene.picker.questions.last == "Localize a pasta de app-pedidos.")
        scene.esc()
        scene.controller.shutDown()
        #expect(try scene.bytes(moved) == before)
        #expect(scene.controller.document.id == site.id)
        #expect(scene.folders == [site.folder, folder])
        #expect(scene.controller.list.workspace(moved.id)?.firstCommit == commit)
    }

    @Test func `locating waits for a Git that takes long, whatever else is asked of the same folder`() async throws {
        defer { disk.cleanUp() }
        let commit = String(repeating: "1a", count: 20), folder = try disk.folder("novo"), script = disk.base + "/git"
        let current = project(try disk.folder("a")), moved = project(disk.base + "/antigo", commit: commit)
        let started = disk.base + "/started", release = disk.base + "/release"
        // Each reading begins by asking for the branch, and stays there until the test lets that one go.
        try """
            #!/bin/sh
            \(skipGitSettings)
            case "$1" in
            symbolic-ref)
                echo >> '\(started)'
                n=$(/usr/bin/wc -l < '\(started)')
                while [ ! -e '\(release)'-$((n)) ]; do /bin/sleep 0.05; done
                echo refs/heads/main ;;
            *) echo \(commit) ;;
            esac
            """.write(toFile: script, atomically: true, encoding: .utf8)
        try #require(chmod(script, 0o700) == 0)
        try FileManager.default.createDirectory(atPath: folder + "/.git", withIntermediateDirectories: true)
        func readings() -> Int { FileManager.default.contents(atPath: started)?.count ?? 0 }
        func finish(_ reading: Int) throws { try Data().write(to: URL(filePath: "\(release)-\(reading)")) }

        let inspector = FolderInspector(
            git: GitCommand(executable: script, home: disk.base), presenceTimeout: .seconds(60), gitTimeout: .seconds(60),
            gitPatience: .milliseconds(100)
        )
        let service = TestService(inspectFolder: { await inspector.inspect($0, $1) })
        let scene = Scene(service: service, openingDelay: .milliseconds(20), projects: [current, moved])
        await scene.controller.start()
        let client = try #require(scene.controller.connection.client)
        func glance() async throws -> FolderReport {
            try await client.request(.inspectFolder(folder, .git(knownCommit: commit)), as: FolderReport.self)
        }
        let opened = FolderReport.ready(path: folder, git: .notChecked)
        #expect(try await glance() == opened)
        try #require(await waitUntil { readings() == 1 })

        let locating = Task { await scene.locate(moved, folder) }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(try await glance() == opened)
        try finish(1)
        // This one started after the person chose the folder, and is as slow.
        try #require(await waitUntil { readings() == 2 })
        #expect(try await glance() == opened)
        #expect(scene.canvas.openingView != nil && scene.said == nil && scene.folders == [current.folder, moved.folder])
        try finish(2)
        await locating.value
        #expect(scene.said == nil && scene.controller.document.id == moved.id)
        #expect(scene.folders == [folder, current.folder])
        #expect(scene.controller.list.workspace(moved.id)?.branch == "main")
    }

    @Test func `the right folder keeps the project, its camera and its terminals`() async throws {
        defer { disk.cleanUp() }
        let (folder, commit) = try await disk.repository("app-pedidos"), (siteFolder, siteCommit) = try await disk.repository("site-pessoal")
        let app = project(folder, commit: commit), site = project(siteFolder, commit: siteCommit), draft = project(try disk.folder("rascunho"))
        let scene = scene([app, site, draft])
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        scene.pinch(to: 0.42, at: CGPoint(x: 300, y: 200))
        scene.scroll(-60, 35)
        let camera = scene.canvas.camera, id = frameView.id, pid = frameView.state.pid
        try scene.writeLayout(site, scale: 1.56)
        let moved = try [(folder, "app novo"), (siteFolder, "site novo"), (draft.folder, "rascunho novo")].map { try disk.move($0, to: $1) }

        // The person finds out when trying to open a terminal.
        scene.drawArea(CGRect(x: 600, y: 400, width: 200, height: 130))
        #expect(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.said?.first == "A pasta não existe mais")
        scene.picker.answers = [moved[0]]
        scene.click(try #require(scene.canvas.dialog?.confirmButton))
        #expect(await waitUntil { scene.controller.list.workspace(app.id)?.folder == moved[0] })
        #expect(scene.canvas.camera == camera && scene.canvas.frameViews.map(\.id) == [id])
        #expect(scene.canvas.frameViews[0].state.pid == pid && scene.canvas.frameViews[0].frame.origin == CGPoint(x: 100, y: 100))
        #expect(!scene.service.shells[0].terminated)

        for (index, project) in [app, site, draft].enumerated() {
            if index > 0 {
                await scene.controller.enter(project.id)
                #expect(scene.said?.first == "Localizar \(project.name)")
                scene.picker.answers = [moved[index]]
                scene.click(try #require(scene.canvas.dialog?.confirmButton))
            }
            #expect(await waitUntil { scene.controller.document.id == project.id && scene.canvas.dialog == nil })
            let count = scene.service.shells.count
            scene.drawArea(CGRect(x: 600, y: 400, width: 400, height: 260))
            #expect(await waitUntil { scene.service.shells.count == count + 1 })
            #expect(scene.service.shells.last?.folder == moved[index])
            if index == 1 { #expect(scene.canvas.camera.scale == 1.56) }
        }
        #expect(scene.controller.list.workspaces.map(\.id) == [draft.id, site.id, app.id])
        #expect(scene.folders == moved.reversed())
        #expect(scene.listFile.read() == .current(scene.controller.list))
        #expect(scene.controller.list.workspace(app.id)?.firstCommit == commit)
    }

    @Test func `a layout still to be written follows the project to its new name`() async throws {
        defer { disk.cleanUp() }
        let a = project(try disk.folder("a")), b = project(try disk.folder("b")), scene = scene([a, b])
        await scene.controller.start()
        try await scene.open(at: 100, 100)
        try #require(chmod(scene.folder.path, 0o500) == 0)
        try await scene.open(at: 300, 200)
        await scene.controller.enter(b.id)
        #expect(scene.canvas.notice?.text.text == "Não foi possível salvar o layout de a neste Mac.")
        let moved = try disk.move(a.folder, to: "novo")
        await scene.locate(a, moved)
        #expect(scene.canvas.notice?.notice == .folderLocated(path: moved, restored: true))
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(scene.revealedFolders == [moved])
        #expect(scene.canvas.notice?.notice == .layoutNotSaved)
        await scene.controller.enter(b.id)
        #expect(scene.canvas.notice?.text.text == "Não foi possível salvar o layout de novo neste Mac.")
        try #require(chmod(scene.folder.path, 0o700) == 0)
        scene.window.layoutIfNeeded()
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(scene.canvas.notice == nil)
    }

    // MARK: Starting

    @Test func `starting in a project without its folder leaves its layout alone until the folder is found`() async throws {
        defer { disk.cleanUp() }
        let site = project(disk.base + "/site-pessoal"), other = project(try disk.folder("other")), scene = scene([site, other])
        try scene.writeLayout(site)
        let before = try scene.bytes(site)
        await scene.controller.start()
        #expect(scene.said?.first == "Localizar site-pessoal")
        scene.esc()
        scene.scroll(-50, 0)
        await scene.controller.enter(other.id)
        #expect(scene.controller.document.id == other.id)
        await scene.controller.enter(site.id)
        #expect(scene.controller.document.id == other.id && scene.said?.first == "Localizar site-pessoal")
        scene.controller.shutDown()
        #expect(try scene.bytes(site) == before)

        try LayoutFile(base: scene.base, id: site.id).write(CanvasDocument(id: site.id))
        let reopened = Scene(service: scene.service, base: scene.base)
        try reopened.listFile.write(WorkspaceList([site, other]))
        await reopened.controller.start()
        await reopened.locate(site, nil)
        #expect(reopened.canvas.dialog != nil && reopened.picker.questions.isEmpty)
        reopened.picker.answers = [try disk.folder("found")]
        reopened.click(try #require(reopened.canvas.dialog?.confirmButton))
        #expect(await waitUntil { reopened.folders == [disk.base + "/found", other.folder] })
        #expect(reopened.controller.document.id == site.id)
    }

    // MARK: A terminal that cannot be

    @Test func `a terminal that does not open leaves no frame, and the reason depends on the folder`() async throws {
        defer { disk.cleanUp() }
        let app = project(try disk.folder("app-pedidos")), scene = scene([app])
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), before = try scene.bytes(app)
        func nothingNew() throws {
            #expect(scene.canvas.frameViews.map(\.id) == [frameView.id] && frameView.frame.origin == CGPoint(x: 100, y: 100))
            #expect(try scene.bytes(app) == before && scene.service.shells.count == 1)
        }
        scene.service.refusesToOpen = true
        scene.drawArea(CGRect(x: 650, y: 400, width: 400, height: 260))
        #expect(await waitUntil { scene.canvas.notice?.notice == .shellFailedToOpen })
        #expect(scene.canvas.dialog == nil)
        try nothingNew()

        // One that is there and does not let anyone in.
        try disk.close(app.folder)
        scene.drawArea(CGRect(x: 650, y: 400, width: 400, height: 260))
        #expect(await waitUntil { scene.said?.first == "Sem acesso à pasta" })
        scene.esc()
        try #require(chmod(app.folder, 0o700) == 0)
        scene.service.refusesToOpen = false
        try FileManager.default.removeItem(atPath: app.folder)
        scene.drawArea(CGRect(x: 650, y: 400, width: 400, height: 260))
        #expect(await waitUntil { scene.said?.first == "A pasta não existe mais" })
        let said = try #require(scene.said)
        #expect(said[1] == "As posições continuam salvas." && said[2].hasSuffix("/app-pedidos") && said[3] == "Localizar pasta…")
        scene.click(try #require(scene.canvas.dialog?.cancelButton))
        try nothingNew()
        #expect(frameView.isFocused)
        scene.type("echo ok")
        #expect(await waitUntil { scene.service.shells[0].typed == "echo ok\r" })
    }
}

@MainActor
@Suite(.serialized)
struct FolderDialogTests {
    private nonisolated static let problems: [FolderProblem] = [
        .moved, .gone, .volumeMissing, .denied, .otherProject, .unconfirmed, .cannotOpen,
    ]

    @Test(arguments: problems, ["app-pedidos", String(repeating: "Wm", count: 60), "a\nb\u{1B}[31m"])
    func `the words fit above the buttons, in a small window too`(problem: FolderProblem, name: String) {
        Fonts.register()
        let content = problem.dialog(project: name, folder: "/tmp/x/" + String(repeating: "W/", count: 300) + name, home: "/tmp/x")
        let dialog = DialogView(content, theme: .light) { _ in }
        dialog.frame = CGRect(origin: .zero, size: Metrics.minWindow)
        dialog.layout()
        #expect(dialog.bounds.contains(dialog.card.frame))
        #expect(zip(dialog.lines, dialog.lines.dropFirst()).allSatisfy { $0.frame.maxY <= $1.frame.minY })
        #expect(dialog.lines.last!.frame.maxY <= dialog.confirmButton.frame.minY)
        for button in [dialog.cancelButton, dialog.confirmButton] { #expect(button.label.naturalWidth < button.frame.width) }
        for text in [content.title, content.text, content.secondary, content.note ?? ""] + content.buttons.map(\.title) {
            #expect(!text.lowercased().contains("nota") && CleanName.withoutControls(text) == text)
        }
    }

    @Test(arguments: Theme.allCases)
    func `the blue button shows when it has the keyboard`(theme: Theme) async throws {
        let scene = Scene()
        await scene.controller.start()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let content = FolderProblem.volumeMissing.dialog(project: "biblioteca", folder: "/Volumes/a/biblioteca", home: "/")
        var confirmed = 0
        let dialog = DialogView(content, theme: scene.canvas.theme) { if $0 == 1 { confirmed += 1 } }
        scene.canvas.show(dialog: dialog)
        let tokens = Tokens.of(theme)
        func ring() throws -> ColorValue {
            let image = try scene.screenshot(), frame = scene.canvas.convert(dialog.confirmButton.bounds, from: dialog.confirmButton)
            #expect(Surface.of(.primary, theme, options: .current).paints(image.color(Int(frame.minX) + 10, Int(frame.midY))))
            return image.color(Int(frame.midX), Int(frame.minY) - 3)
        }
        let glow = Surface.of(.primary, theme, options: .current).glow
        let before = try ring()
        #expect(Surface.of(.menu, theme).paints(before, with: glow, at: 2.5) && !before.isClose(tokens.accent))
        scene.key("\t", code: 48)
        #expect(scene.window.firstResponder === dialog.confirmButton)
        #expect(try ring().isClose(tokens.accent))
        scene.key("\r", code: 36)
        #expect(confirmed == 0)
        scene.key(" ", code: 49)
        #expect(confirmed == 1)
    }
}

/// The whole way, with a real repository: what the person fills in, and what is on the disk at the end.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MadeWorktreeTests {
    @Test func `a new branch and one that exists get their folders, and a taken folder stays as it is`() async throws {
        let disk = try Disk()
        defer { disk.cleanUp() }
        let (repository, commit) = try await disk.repository("app")
        try await disk.run(repository, "branch", "feat/pronta")
        let taken = try disk.folder("worktrees/app/nova")
        try Data("mine".utf8).write(to: URL(filePath: taken + "/file"))
        let scene = Scene(service: TestService(), home: disk.base, projects: [project(repository)])
        await scene.controller.start()
        let canvas = try #require(scene.window.controller)
        try #require(await waitUntil { canvas.canCreateWorktree })

        canvas.creator.open()
        let form = try #require(canvas.creator.form)
        let editor = try #require(form.branch.field.currentEditor() as? NSTextView)
        editor.insertText("feat/nova", replacementRange: editor.selectedRange())
        #expect(await waitUntil { form.folder.text == "~/worktrees/app/feat-nova" })
        scene.click(form.confirmButton)
        let made = disk.base + "/worktrees/app/feat-nova"
        try #require(await waitUntil { scene.controller.document.areas.map(\.folder) == [made] })
        #expect(try await disk.run(made, "symbolic-ref", "HEAD") == "refs/heads/feat/nova")
        #expect(try await disk.run(made, "rev-parse", "HEAD") == commit)
        #expect(try String(contentsOfFile: taken + "/file", encoding: .utf8) == "mine")

        canvas.creator.open()
        scene.click(try #require(canvas.creator.form).existingButton)
        let list = try #require(canvas.creator.list)
        try #require(await waitUntil { list.state.selected == "feat/pronta" && list.state.isReady })
        scene.click(list.confirmButton)
        let second = disk.base + "/worktrees/app/pronta"
        #expect(await waitUntil { scene.controller.document.areas.map(\.folder) == [made, second] })
        #expect(try await disk.run(second, "rev-parse", "HEAD") == commit)
        // Both are in the list as soon as they are ready, and whole.
        try #require(await waitUntil { !canvas.worktrees.isReading })
        guard case .repository(let listed, .complete)? = canvas.worktrees.report else {
            Issue.record("the list was not read")
            return
        }
        #expect(Set(listed.map(\.path)) == [repository, made, second] && listed.allSatisfy { $0.creation == .done })
    }
}
