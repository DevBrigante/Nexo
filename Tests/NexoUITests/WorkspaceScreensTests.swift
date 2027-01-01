import AppKit
import NexoCanvas
@testable import NexoProcess
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

private final class ScreenDisk: @unchecked Sendable {
    let base: String
    private let git: GitCommand
    private let inspector: FolderInspector
    private let lock = NSLock()
    private var _answers: [String: FolderReport] = [:]
    private var _held: [String: Bool] = [:]
    private var _asked: [(folder: String, check: FolderCheck)] = []

    init() throws {
        let folder = TestFolder.new("screens")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let resolved = try #require(realpath(folder.path, nil))
        defer { free(resolved) }
        base = String(cString: resolved)
        git = try #require(GitCommand(home: base))
        inspector = FolderInspector(git: git, presenceTimeout: .seconds(60), gitTimeout: .seconds(30), gitPatience: .seconds(30))
    }

    func answer(_ folder: String, _ report: FolderReport) { lock.withLock { _answers[folder] = report } }
    /// While held, the readings of this folder do not end. The quick ones may still do.
    func hold(_ folder: String, onlyComplete: Bool = false) { lock.withLock { _held[folder] = onlyComplete } }
    func release(_ folder: String) { lock.withLock { _held[folder] = nil } }
    private func isHeld(_ folder: String, _ check: FolderCheck) -> Bool {
        guard let onlyComplete = lock.withLock({ _held[folder] }) else { return false }
        return !onlyComplete || check != .presence
    }
    func wasAsked(_ folder: String) -> Bool { !checks(of: folder).isEmpty }
    func checks(of folder: String) -> [FolderCheck] { lock.withLock { _asked.filter { $0.folder == folder }.map(\.check) } }

    @Sendable func inspect(_ folder: String, _ check: FolderCheck) async -> FolderReport {
        lock.withLock { _asked.append((folder, check)) }
        while isHeld(folder, check) { try? await Task.sleep(for: .milliseconds(10)) }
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

private func makeProject(_ folder: String, commit: String? = nil) -> Workspace {
    var workspace = Workspace(id: UUID(), folder: folder)
    workspace.firstCommit = commit
    return workspace
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct WorkspaceScreensTests {
    private let disk: ScreenDisk

    init() throws { disk = try ScreenDisk() }

    private func makeScene(
        projects: [Workspace]? = nil,
        openingDelay: Duration = .milliseconds(300),
        noticeDuration: Duration = .seconds(5),
        answers: FolderAnswers? = nil
    ) -> Scene {
        let service = TestService(inspectFolder: disk.inspect)
        return Scene(
            service: service,
            openingDelay: openingDelay,
            noticeDuration: noticeDuration,
            projects: projects,
            connect: connect(to: service, answers)
        )
    }

    private func connect(to service: TestService, _ answers: FolderAnswers?) -> (@Sendable () async throws -> Channel)? {
        guard let answers else { return nil }
        return { try await answers.connect(to: service.connect()) }
    }

    // MARK: S1 · firstLaunch, empty canvas, alreadyOpen

    @Test func `empty list shows firstLaunch, opening shows empty canvas, and reopening active notifies alreadyOpen`() async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: nil, noticeDuration: .milliseconds(250))
        await scene.controller.start()

        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        #expect(!scene.canvas.workspaceStrip.isHidden && !scene.canvas.toolbar.isHidden && !scene.canvas.createButton.isHidden)
        #expect(scene.canvas.worktreeBar.isHidden)
        #expect(scene.canvas.emptyCanvasView.isHidden)
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(try #require(scene.canvas.welcomeView?.frame)))

        // Cancelling the folder picker keeps firstLaunch and an empty list.
        scene.picker.answers = [nil]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        #expect(scene.controller.list.workspaces.isEmpty)

        // Opening a folder leaves firstLaunch and displays the empty canvas.
        let appFolder = try disk.folder("app-pedidos")
        scene.picker.answers = [appFolder]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.welcomeView == nil)
        // A narrow window has no rail.
        #expect(!scene.canvas.workspaceStrip.isHidden && scene.canvas.toolbar.isHidden && !scene.canvas.createButton.isHidden)
        #expect(scene.canvas.workspaceStrip.openTab?.name.text == "app-pedidos")
        #expect(!scene.canvas.emptyCanvasView.isHidden)
        #expect(scene.canvas.emptyCanvasView.title.text == "app-pedidos")
        #expect(scene.canvas.emptyCanvasView.path.text.hasSuffix("app-pedidos"))
        #expect(scene.canvas.emptyCanvasView.hint.text == "Aperte + e desenhe onde o terminal vai ficar.")

        // Choosing the active folder again shows alreadyOpen with "Ver projetos", which opens the panel.
        scene.picker.answers = [appFolder]
        await scene.controller.chooseFolder()
        let notice = try #require(scene.canvas.notice)
        #expect(notice.text.text == "app-pedidos já está aberto.")
        #expect(notice.button?.label.text == "Ver projetos")
        scene.window.layoutIfNeeded()
        scene.click(try #require(notice.button))
        #expect(scene.canvas.notice == nil && scene.canvas.workspacePanel != nil)
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil)

        // The temporary notice also disappears automatically.
        scene.picker.answers = [appFolder]
        await scene.controller.chooseFolder()
        #expect(scene.canvas.notice?.notice == .alreadyOpen("app-pedidos"))
        #expect(await waitUntil { scene.canvas.notice == nil })

        // Activating the tool hides the empty canvas hint; cancelling brings it back.
        scene.window.setContentSize(Metrics.window)
        scene.window.layoutIfNeeded()
        scene.pickTool()
        #expect(scene.canvas.emptyCanvasView.isHidden)
        scene.esc()
        #expect(!scene.canvas.emptyCanvasView.isHidden)

        // Opening a terminal hides the empty canvas hint; closing it brings it back.
        let frameView = try await scene.open()
        #expect(scene.canvas.emptyCanvasView.isHidden)
        scene.click(frameView.closeButton)
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(!scene.canvas.emptyCanvasView.isHidden)
    }

    // MARK: S2 · Git hints on empty canvas and branch in preview

    @Test func `empty canvas hints and terminal preview reflect Git state and reread on tool activation`() async throws {
        defer { disk.cleanUp() }
        let plain = try disk.folder("plain")
        let empty = try disk.folder("empty")
        try await disk.run(empty, "init", "-b", "main")
        let (detached, _) = try await disk.repository("detached")
        try await disk.run(detached, "checkout", "--detach")
        let (feature, _) = try await disk.repository("feature", branch: "feature/filtros")
        let broken = try await disk.repository("broken").folder
        try "garbage".write(toFile: broken + "/.git/HEAD", atomically: true, encoding: .utf8)

        let scene = makeScene(projects: nil)
        await scene.controller.start()

        let cases: [(folder: String, branch: String?, footnote: String?)] = [
            (plain, "Sem Git", "Abra uma pasta com Git para usar worktrees."),
            (empty, "main", "Faça o primeiro commit para criar uma worktree."),
            (detached, "HEAD destacado", nil),
            (feature, "feature/filtros", nil),
            (broken, nil, nil),
        ]

        for entry in cases {
            scene.picker.answers = [entry.folder]
            await scene.controller.chooseFolder()
            let emptyView = scene.canvas.emptyCanvasView
            if let footnote = entry.footnote {
                #expect(!emptyView.footnote.isHidden && emptyView.footnote.text == footnote)
            } else {
                #expect(emptyView.footnote.isHidden)
            }
            scene.pickTool()
            scene.mouse(.leftMouseDown, 100, 100)
            // The name of a branch comes with the look of the stroke itself.
            #expect(await waitUntil { scene.canvas.previewBranch == entry.branch })
            scene.mouse(.leftMouseDragged, 640, 442)
            let preview = try #require(scene.canvas.preview)
            preview.layoutSubtreeIfNeeded()
            if let branch = entry.branch {
                #expect(!preview.branch.isHidden && preview.branch.text == branch)
            } else {
                #expect(preview.branch.isHidden)
            }
            scene.esc()
        }

        // Switching branch in the active repository is picked up when activating the tool.
        scene.picker.answers = [feature]
        await scene.controller.chooseFolder()
        try await disk.run(feature, "checkout", "-b", "fix/busca")
        scene.pickTool()
        #expect(await waitUntil { scene.canvas.previewBranch == "fix/busca" })
        // A long branch gets shorter next to the folder. Where not even that fits, only the folder stays.
        let longBranch = String(repeating: "very-long-branch-", count: 4)
        try await disk.run(feature, "checkout", "-b", longBranch)
        scene.esc()
        scene.pickTool()
        #expect(await waitUntil { scene.canvas.previewBranch == longBranch })
        scene.mouse(.leftMouseDown, 100, 100)
        #expect(await waitUntil { scene.canvas.previewBranch == longBranch })
        scene.mouse(.leftMouseDragged, 439, 299)
        let narrowPreview = try #require(scene.canvas.preview)
        narrowPreview.layoutSubtreeIfNeeded()
        #expect(!narrowPreview.branch.isHidden && narrowPreview.branch.text.contains("…"))
        scene.mouse(.leftMouseDragged, 200, 299)
        narrowPreview.layoutSubtreeIfNeeded()
        #expect(narrowPreview.branch.isHidden && !narrowPreview.folder.text.isEmpty)
        scene.esc()
    }

    /// The service also reads the branch from the files of Git, which works without `git`. That is only for the terminals.
    @Test(arguments: ["missing", "stuck"])
    func `the preview says nothing of a branch that Git did not confirm`(git: String) async throws {
        defer { disk.cleanUp() }
        let (folder, _) = try await disk.repository("app-pedidos")
        var command: GitCommand?
        if git == "stuck" {
            let script = disk.base + "/git"
            try "#!/bin/sh\nexec /bin/sleep 600\n".write(toFile: script, atomically: true, encoding: .utf8)
            try #require(chmod(script, 0o700) == 0)
            command = GitCommand(executable: script, home: disk.base)
        }
        let inspector = FolderInspector(git: command, presenceTimeout: .seconds(60), gitTimeout: .seconds(5))
        let scene = Scene(service: TestService(inspectFolder: { await inspector.inspect($0, $1) }), projects: nil)
        await scene.controller.start()
        scene.picker.answers = [folder]
        await scene.controller.chooseFolder()
        try #require(scene.canvas.workspaceStrip.openTab?.name.text == "app-pedidos")

        scene.pickTool()
        scene.mouse(.leftMouseDown, 100, 100)
        scene.mouse(.leftMouseDragged, 640, 442)
        // Time for the branch of the files to arrive.
        #expect(await !waitUntil(.seconds(1)) { scene.canvas.previewBranch != nil })
        let preview = try #require(scene.canvas.preview)
        preview.layoutSubtreeIfNeeded()
        #expect(preview.branch.isHidden && !preview.folder.text.isEmpty)

        // The files do say `main`, and the terminal shows it.
        scene.mouse(.leftMouseUp, 640, 442)
        #expect(await waitUntil { scene.canvas.frameViews.first?.branch.text == "main" })
    }

    /// Only the name of a branch still says something when shortened.
    @Test(arguments: ["Sem Git", "HEAD destacado"])
    func `the preview shows what is not a branch whole, or only the folder`(label: String) {
        defer { disk.cleanUp() }
        let preview = TerminalPreviewView(theme: .light, folder: "~/Projetos/biblioteca", branch: label)
        var shown: Set<Bool> = []
        for width in 60...400 {
            preview.frame = CGRect(x: 0, y: 0, width: width, height: 110)
            preview.layout()
            shown.insert(!preview.branch.isHidden)
            #expect(preview.branch.isHidden || preview.branch.text == label, "\(width): \(preview.branch.text)")
        }
        #expect(shown == [true, false])
        #expect(!preview.branch.isHidden && preview.folder.text == "~/Projetos/biblioteca")
    }

    // MARK: S2(f) & S8 · Opening card after 300 ms and cancellation

    @Test func `a slow folder shows Lendo o projeto after the delay and Esc or Cancelar aborts it`() async throws {
        defer { disk.cleanUp() }
        let first = makeProject(try disk.folder("first"))
        let slow = try disk.folder("projeto-lento")
        let scene = makeScene(projects: [first], openingDelay: .milliseconds(60))
        await scene.controller.start()
        let frameView = try await scene.open()

        disk.hold(slow)
        scene.picker.answers = [slow]
        let task = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { disk.wasAsked(slow) })
        // Not yet shown before the delay finishes, then appears.
        #expect(await waitUntil { scene.canvas.openingView != nil })
        let opening = try #require(scene.canvas.openingView)
        #expect(opening.model.projectName == "projeto-lento")
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(opening.frame))

        // The service still takes input and output for the live terminals while the slow folder is being inspected.
        let client = try #require(scene.controller.connection.client)
        client.sendInput(frameView.id, Data("echo ok\r".utf8))
        #expect(await waitUntil { scene.service.shells[0].typed == "echo ok\r" })
        scene.service.shells[0].emit("ok")
        #expect(await waitUntil { frameView.text.contains("ok") })

        // Esc cancels the slow reading and returns to the previous canvas without adding a project.
        scene.esc()
        #expect(scene.canvas.openingView == nil)
        disk.release(slow)
        await task.value
        #expect(scene.controller.list.workspaces.map(\.id) == [first.id])
        #expect(scene.canvas.frameViews.map(\.id) == [frameView.id])
    }

    // MARK: The same card on every wait for a folder

    @Test(arguments: [true, false])
    func `a slow folder also shows the reading on a switch, and giving up stays where it was`(byEsc: Bool) async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("app-pedidos")), b = makeProject(try disk.folder("site-pessoal"))
        let scene = makeScene(projects: [a, b], openingDelay: .milliseconds(60))
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        disk.hold(b.folder)
        let entering = Task { await scene.controller.enter(b.id) }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(scene.canvas.openingView?.model.projectName == "site-pessoal" && !frameView.isFocused)
        if byEsc { scene.esc() } else { scene.canvas.openingView?.model.onCancel() }
        #expect(scene.canvas.openingView == nil && frameView.isFocused)
        disk.release(b.folder)
        await entering.value
        #expect(scene.controller.document.id == a.id && scene.controller.list.workspaces.map(\.id) == [a.id, b.id])
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        scene.key("x")
        #expect(await waitUntil { scene.service.shells[0].typed == "x" })
    }

    @Test func `the reading goes on while a project of the same name is checked, and giving up makes no project`() async throws {
        defer { disk.cleanUp() }
        let first = makeProject(try disk.folder("first")), known = makeProject(try disk.folder("clientes/loja"))
        let scene = makeScene(projects: [first, known], openingDelay: .milliseconds(60))
        await scene.controller.start()
        disk.hold(known.folder)
        scene.picker.answers = [try disk.folder("testes/loja")]
        let choosing = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(disk.wasAsked(known.folder) && scene.canvas.openingView?.model.projectName == "loja")
        scene.esc()
        disk.release(known.folder)
        await choosing.value
        #expect(scene.canvas.openingView == nil && scene.canvas.dialog == nil)
        #expect(scene.controller.document.id == first.id && scene.controller.list.workspaces.map(\.id) == [first.id, known.id])
    }

    @Test func `the reading leaves before the question about the folder, and does not come for a quick answer`() async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("a")), b = makeProject(try disk.folder("b")), gone = makeProject(disk.base + "/sumiu")
        let scene = makeScene(projects: [a, b, gone], openingDelay: .milliseconds(60))
        await scene.controller.start()
        disk.hold(gone.folder)
        let entering = Task { await scene.controller.enter(gone.id) }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(scene.canvas.dialog == nil)
        disk.release(gone.folder)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.openingView == nil)
        await entering.value
        scene.esc()

        // The time that was counting stops with the answer.
        scene.controller.environment.openingDelay = .seconds(1)
        await scene.controller.enter(b.id)
        #expect(scene.controller.document.id == b.id)
        #expect(await !waitUntil(.milliseconds(1500)) { scene.canvas.openingView != nil })
    }

    @Test func `of two slow projects in a row the reading is of the last one, and the first changes nothing`() async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("a")), b = makeProject(try disk.folder("b")), c = makeProject(try disk.folder("c"))
        let scene = makeScene(projects: [a, b, c], openingDelay: .milliseconds(60))
        await scene.controller.start()
        for project in [b, c] { disk.hold(project.folder) }
        let choices = [b, c].map { project in Task.immediate { await scene.controller.enter(project.id) } }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(scene.canvas.openingView?.model.projectName == "c")
        disk.release(b.folder)
        await choices[0].value
        #expect(scene.canvas.openingView?.model.projectName == "c" && scene.controller.document.id == a.id)
        disk.release(c.folder)
        await choices[1].value
        #expect(scene.canvas.openingView == nil && scene.controller.document.id == c.id)
    }

    enum SwitchResult: CaseIterable { case superseded, cancelled, missing }

    @Test(arguments: SwitchResult.allCases)
    func `a pending switch accepts no terminal stroke and the next shell uses the resolved workspace`(
        result: SwitchResult
    ) async throws {
        let a = makeProject(try disk.folder("a")), b = makeProject(disk.base + "/b"), c = makeProject(try disk.folder("c"))
        defer {
            disk.release(b.folder)
            disk.release(c.folder)
            disk.cleanUp()
        }
        if result != .missing { _ = try disk.folder("b") }
        let scene = makeScene(projects: [a, b, c], openingDelay: .seconds(60))
        await scene.controller.start()
        scene.pickTool()
        try #require(scene.canvas.createButton.isOpen)
        scene.mouse(.leftMouseDown, 290, 283)
        scene.mouse(.leftMouseDragged, 830, 625)

        disk.hold(b.folder)
        let first = Task { await scene.controller.enter(b.id) }
        try #require(await waitUntil { disk.wasAsked(b.folder) })
        #expect(scene.canvas.openingView == nil && scene.controller.document.id == a.id)
        scene.mouse(.leftMouseUp, 830, 625)
        scene.pickTool()
        #expect(!scene.canvas.createButton.isOpen)

        switch result {
        case .superseded:
            disk.hold(c.folder)
            let last = Task { await scene.controller.enter(c.id) }
            try #require(await waitUntil { disk.wasAsked(c.folder) })
            disk.release(b.folder)
            await first.value
            scene.pickTool()
            #expect(!scene.canvas.createButton.isOpen)
            disk.release(c.folder)
            await last.value
        case .cancelled:
            scene.controller.cancelReading()
        case .missing:
            disk.release(b.folder)
            await first.value
            try #require(scene.canvas.dialog != nil)
            scene.esc()
        }

        let expected = result == .superseded ? c : a
        #expect(scene.controller.document.id == expected.id)
        let terminal = try await scene.open()
        #expect(terminal.state.project == expected.id)
        #expect(scene.service.shells.map(\.folder) == [expected.folder])
        disk.release(b.folder)
        await first.value
        #expect(scene.controller.document.id == expected.id)
    }

    @Test func `the reading leaves when the service stops, and a project with a live terminal does not wait for its folder`() async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("a")), b = makeProject(try disk.folder("b"))
        let scene = makeScene(projects: [a, b], openingDelay: .milliseconds(60))
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        disk.hold(b.folder)
        let entering = Task { await scene.controller.enter(b.id) }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        scene.service.crash()
        #expect(await waitUntil { scene.canvas.openingView == nil })
        await entering.value
        #expect(scene.controller.document.id == a.id && scene.canvas.dialog == nil)
        try #require(await waitUntil { scene.canvas.frameViews.map(\.id) == [frameView.id] && scene.controller.connection.client != nil })
        disk.release(b.folder)

        await scene.controller.enter(b.id)
        disk.hold(a.folder)
        await scene.controller.enter(a.id)
        #expect(scene.controller.document.id == a.id && scene.canvas.openingView == nil)
        disk.release(a.folder)
    }

    // MARK: A service that stopped answering

    enum Waiting: CaseIterable { case switching, choosing, locating }

    @Test(arguments: Waiting.allCases)
    func `a service that answers nothing does not hold the reading, and what it says later changes nothing`(
        waiting: Waiting
    ) async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), site = makeProject(try disk.folder("site-pessoal"))
        let service = RestartingService(), answers = FolderAnswers()
        defer { service.stall = nil }
        let scene = Scene(openingDelay: .milliseconds(20), projects: [app, site]) {
            try await answers.connect(to: service.connect())
        }
        let clock = ManualClock()
        await scene.controller.start()
        scene.controller.environment.silenceClock = clock
        scene.controller.environment.silenceLimit = .seconds(5)
        let folders = scene.controller.list.workspaces.map(\.folder)
        scene.picker.answers = [try disk.folder("outra")]
        service.stall = .everything
        let reading = Task {
            switch waiting {
            case .switching: await scene.controller.enter(site.id)
            case .choosing: await scene.controller.chooseFolder()
            case .locating: await scene.controller.locate(site.id)
            }
        }
        try #require(await waitUntil { clock.waits == [.seconds(1)] })
        #expect(scene.canvas.openingView != nil && scene.canvas.dialog == nil)
        clock.advance(by: .seconds(1))
        try #require(await waitUntil { clock.waits == [.seconds(5)] })
        clock.advance(by: .seconds(5))
        let title = waiting == .switching ? "Localizar site-pessoal" : "Não foi possível abrir a pasta"
        try #require(await waitUntil { scene.canvas.dialog?.title.text == title })
        #expect(scene.canvas.openingView == nil && scene.controller.document.id == app.id)
        // Nobody waits any more, and the service still says nothing.
        await reading.value

        service.stall = nil
        try await scene.wait(for: answers)
        #expect(scene.canvas.dialog?.title.text == title && scene.canvas.openingView == nil)
        #expect(scene.controller.document.id == app.id && scene.controller.list.workspaces.map(\.folder) == folders)
        scene.esc()
        // From here on it answers.
        await scene.controller.enter(site.id)
        #expect(scene.controller.document.id == site.id)
    }

    @Test func `a slow folder is not a service that stopped answering`() async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), slow = makeProject(try disk.folder("lento"))
        let scene = makeScene(projects: [app, slow], openingDelay: .milliseconds(20)), clock = ManualClock()
        await scene.controller.start()
        scene.controller.environment.silenceClock = clock
        scene.controller.environment.silenceLimit = .seconds(5)
        // As while macOS asks the person about it.
        disk.hold(slow.folder, onlyComplete: true)
        let entering = Task { await scene.controller.enter(slow.id) }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        for _ in 0..<20 {
            // The service answered the last time, and the window waits to ask again.
            try #require(await waitUntil { clock.waits == [.seconds(1)] })
            clock.advance(by: .seconds(1))
        }
        #expect(scene.canvas.openingView != nil && scene.canvas.dialog == nil && scene.controller.document.id == app.id)
        disk.release(slow.folder)
        await entering.value
        #expect(scene.controller.document.id == slow.id && scene.canvas.dialog == nil)
    }

    // MARK: Before the folder opens

    @Test(arguments: [true, false])
    func `a project comes to the screen, and is the last one used, only after its folder opens`(isAllowed: Bool) async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), site = makeProject(try disk.folder("site"))
        let scene = makeScene(projects: [app, site], openingDelay: .milliseconds(20))
        await scene.controller.start()
        let saved = scene.listFile.read()
        // macOS asks the person, who takes a while. The quick look already said that the folder is there.
        disk.hold(site.folder, onlyComplete: true)
        let entering = Task { await scene.controller.enter(site.id) }
        try #require(await waitUntil {
            scene.canvas.openingView != nil && disk.checks(of: site.folder) == [.presence, .git(knownCommit: nil)]
        })
        #expect(scene.controller.document.id == app.id && scene.canvas.dialog == nil)
        #expect(scene.controller.list.workspaces.map(\.id) == [app.id, site.id] && scene.listFile.read() == saved)
        // The window used to give up on the answer after 10 seconds, and showed the project without it.
        if !isAllowed {
            #expect(await !waitUntil(.seconds(11)) {
                scene.controller.document.id != app.id || scene.canvas.openingView == nil
            })
        }

        if !isAllowed { disk.answer(site.folder, .denied) }
        disk.release(site.folder)
        await entering.value
        #expect(scene.canvas.dialog?.title.text == (isAllowed ? nil : "Sem acesso à pasta"))
        #expect(scene.controller.document.id == (isAllowed ? site : app).id)
        #expect(scene.controller.list.workspaces.first?.id == (isAllowed ? site : app).id)
        #expect((scene.listFile.read() == saved) == !isAllowed)
    }

    /// The first project of the app is on the screen before its folder answers.
    @Test(arguments: [true, false])
    func `an area drawn while the first folder is still opening makes a terminal only if it may, and loses nothing`(
        isAllowed: Bool
    ) async throws {
        defer { disk.cleanUp() }
        let site = makeProject(try disk.folder("site")), answers = FolderAnswers()
        let scene = makeScene(projects: [site], answers: answers)
        let layout = LayoutFile(base: scene.base, id: site.id), complete = FolderCheck.git(knownCommit: nil)
        let place = CGRect(x: 300, y: 200, width: 540, height: 342)
        try layout.write(CanvasDocument(id: site.id, nodes: [CanvasNode(terminal: UUID(), frame: place)]))
        let before = layout.read()
        if !isAllowed {
            try disk.close(site.folder)
            scene.service.refusedFolders = [site.folder]
        }
        disk.hold(site.folder, onlyComplete: true)
        let starting = Task { await scene.controller.start() }
        try #require(await waitUntil { disk.checks(of: site.folder).contains(complete) })
        scene.drawArea()
        if isAllowed {
            try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        } else {
            // The shell did not open, and the window asks why.
            try #require(await waitUntil { disk.checks(of: site.folder).count { $0 == complete } == 2 })
            #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
        }

        disk.release(site.folder)
        await starting.value
        try await scene.wait(for: answers)
        #expect(scene.canvas.dialog?.title.text == (isAllowed ? nil : "Sem acesso à pasta"))
        #expect(scene.service.shells.map(\.folder) == (isAllowed ? [site.folder] : []))
        #expect(scene.canvas.frameViews.count == (isAllowed ? 1 : 0))
        #expect((scene.canvas.welcomeView == nil) == isAllowed && (layout.read() == before) == !isAllowed)
        #expect(scene.controller.list.workspaces.map(\.id) == [site.id])
    }

    @Test(arguments: [true, false])
    func `a project the person gave up on is not read all the way`(byEsc: Bool) async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("a")), b = makeProject(try disk.folder("b")), c = makeProject(try disk.folder("c"))
        let answers = FolderAnswers()
        let scene = makeScene(projects: [a, b, c], openingDelay: .milliseconds(20), answers: answers)
        await scene.controller.start()
        disk.hold(b.folder)
        let entering = Task { await scene.controller.enter(b.id) }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        if byEsc { scene.esc() } else { await scene.controller.enter(c.id) }
        // It does not wait for the disk either.
        await entering.value
        disk.release(b.folder)
        try await scene.wait(for: answers)
        #expect(disk.checks(of: b.folder) == [.presence])
        #expect(scene.controller.document.id == (byEsc ? a : c).id && scene.canvas.dialog == nil)
    }

    @Test func `giving up on a project does not wait for the shells of another, which open all the same`() async throws {
        let store = TestFolder.new()
        defer {
            disk.cleanUp()
            try? FileManager.default.removeItem(at: store)
        }
        let a = makeProject(try disk.folder("a")), b = makeProject(try disk.folder("b"))
        try await leaveTerminals(in: [a, b], store)
        for project in [a, b] { try FileManager.default.removeItem(atPath: project.folder) }
        let found = try disk.folder("found"), asked = Record<Bool>(), released = Record<Bool>()
        let disk = self.disk
        let service = TestService(folder: store, firstPID: 2000, inspectFolder: { folder, check in
            // The quick look is of the service, before it opens the shell there.
            if folder == found, check == .presence {
                asked.add(true)
                while released.all.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
            }
            return await disk.inspect(folder, check)
        })
        let answers = FolderAnswers()
        let scene = Scene(
            service: service, openingDelay: .milliseconds(20), projects: [a, b], connect: connect(to: service, answers)
        )
        await scene.controller.start()
        #expect(scene.canvas.dialog?.title.text == "Localizar a")
        scene.esc()
        scene.picker.answers = [found]
        let locating = Task { await scene.controller.locate(a.id) }
        try #require(await waitUntil { !asked.all.isEmpty })
        #expect(scene.controller.document.id == a.id && service.shells.isEmpty)

        // The folder of the other is back, and its terminal waits for the first one.
        _ = try disk.folder("b")
        for _ in 0..<2 {
            let looks = disk.checks(of: b.folder).count
            let entering = Task { await scene.controller.enter(b.id) }
            try #require(await waitUntil {
                scene.canvas.openingView != nil && disk.checks(of: b.folder).count == looks + 2
            })
            try await scene.wait(for: answers)
            #expect(scene.canvas.openingView != nil)
            scene.esc()
            await entering.value
            #expect(scene.controller.document.id == a.id && scene.canvas.openingView == nil && service.shells.isEmpty)
        }

        released.add(true)
        await locating.value
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(service.shells.map(\.folder) == [found])
        await scene.controller.enter(b.id)
        #expect(scene.controller.document.id == b.id)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(service.shells.map(\.folder) == [found, b.folder])
    }

    // MARK: Sem acesso

    @Test(arguments: [true, false])
    func `Sem acesso stays in the panel until a complete reading proves that the folder is back`(isLocated: Bool) async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), site = makeProject(try disk.folder("site"))
        let api = makeProject(try disk.folder("api"))
        try disk.close(site.folder)
        let answers = FolderAnswers(), scene = makeScene(projects: [app, site, api], answers: answers)
        await scene.controller.start()
        await scene.controller.enter(site.id)
        try #require(await waitUntil { scene.canvas.dialog?.title.text == "Sem acesso à pasta" })
        scene.esc()

        func openPanel() throws -> WorkspacePanelModel {
            scene.window.switchProject(nil)
            return try #require(scene.canvas.workspacePanel).model
        }
        for _ in 0..<2 {
            let asked = (disk.checks(of: api.folder).count, disk.checks(of: site.folder).count), model = try openPanel()
            #expect(model.folderBadges == [site.id: .denied])
            try #require(await waitUntil {
                disk.checks(of: api.folder).count > asked.0 && disk.checks(of: site.folder).count > asked.1
            })
            try await scene.wait(for: answers)
            #expect(await waitUntil { model.subtitle(of: site) == "Sem acesso  ·  Vazio" })
            #expect(scene.canvas.dialog == nil)
            scene.esc()
        }
        #expect(disk.checks(of: api.folder).allSatisfy { $0 == .presence })

        if isLocated {
            scene.picker.answers = [try disk.folder("site-novo")]
            await scene.controller.locate(site.id)
            try #require(scene.controller.document.id == site.id)
            #expect(try openPanel().folderBadges[site.id] == nil)
        } else {
            try #require(chmod(site.folder, 0o700) == 0)
            let model = try openPanel()
            #expect(model.folderBadges[site.id] == .denied)
            #expect(await waitUntil { model.folderBadges[site.id] == nil })
        }
    }

    @Test func `right after opening, a project whose shell did not open for lack of access does not say Sem Git`() async throws {
        let store = TestFolder.new()
        defer {
            disk.cleanUp()
            try? FileManager.default.removeItem(at: store)
        }
        let app = makeProject(try disk.folder("app-pedidos"))
        var site = makeProject(try disk.folder("site")), api = makeProject(try disk.folder("api"))
        site.usesGit = false
        api.usesGit = false
        // A terminal in each of the others, from the last time.
        let last = TestService(folder: store, inspectFolder: disk.inspect)
        let client = NexoClient(channel: try last.connect()) { _ in }
        for project in [site, api] {
            _ = try await client.request(
                .open(
                    id: TerminalID(), project: project.id, folder: project.folder, expectedBranch: nil,
                    grid: Scene.grid
                ), as: TerminalState.self
            )
        }
        client.close()
        last.crash()
        try disk.close(site.folder)

        let service = TestService(folder: store, firstPID: 2000, inspectFolder: disk.inspect)
        service.refusedFolders = [site.folder]
        let scene = Scene(service: service, projects: [app, site, api])
        await scene.controller.start()
        let asked = disk.checks(of: api.folder).count
        scene.window.switchProject(nil)
        let model = try #require(scene.canvas.workspacePanel).model
        #expect(model.subtitle(of: site) == "1 terminal" && model.subtitle(of: api) == "Sem Git  ·  1 terminal")
        #expect(await waitUntil { model.subtitle(of: site) == "Sem acesso  ·  1 terminal" })
        #expect(await waitUntil { disk.checks(of: api.folder).count > asked })
        // Only the one with the problem is read all the way.
        #expect(disk.checks(of: api.folder).allSatisfy { $0 == .presence })
        #expect(model.subtitle(of: api) == "Sem Git  ·  1 terminal" && scene.canvas.dialog == nil)
    }

    /// The last session left a terminal in each of these. Nobody has typed in their new shells, and one that exits counts as
    /// a shell that failed.
    private func leaveTerminals(in projects: [Workspace], _ store: URL) async throws {
        let last = TestService(folder: store, inspectFolder: disk.inspect)
        let client = NexoClient(channel: try last.connect()) { _ in }
        for project in projects {
            _ = try await client.request(
                .open(
                    id: TerminalID(), project: project.id, folder: project.folder, expectedBranch: nil,
                    grid: Scene.grid
                ), as: TerminalState.self
            )
        }
        client.close()
        last.crash()
    }

    @Test func `a folder that opens without a word from Git does not bring Sem Git back`() async throws {
        let store = TestFolder.new()
        defer {
            disk.cleanUp()
            try? FileManager.default.removeItem(at: store)
        }
        let app = makeProject(try disk.folder("app-pedidos"))
        var site = makeProject(try disk.folder("site"))
        site.usesGit = false
        try await leaveTerminals(in: [site], store)
        let service = TestService(folder: store, firstPID: 2000, inspectFolder: disk.inspect), answers = FolderAnswers()
        let scene = Scene(service: service, projects: [app, site], connect: connect(to: service, answers))
        await scene.controller.start()
        try #require(service.shells.count == 1)

        func openPanel() async throws -> WorkspacePanelModel {
            let asked = disk.checks(of: site.folder).count
            scene.window.switchProject(nil)
            try #require(await waitUntil { disk.checks(of: site.folder).count > asked })
            try await scene.wait(for: answers)
            return try #require(scene.canvas.workspacePanel).model
        }
        var model = try await openPanel()
        #expect(model.subtitle(of: site) == "Sem Git  ·  1 terminal")
        disk.answer(site.folder, .ready(path: site.folder, git: .notChecked))
        let asked = disk.checks(of: site.folder).count
        service.shells[0].exit()
        try #require(await waitUntil { disk.checks(of: site.folder).count > asked })
        try await scene.wait(for: answers)
        #expect(model.subtitle(of: site) == "1 terminal")
        scene.esc()
        // Nor for a panel that opens later.
        model = try await openPanel()
        #expect(model.subtitle(of: site) == "1 terminal")
        scene.esc()

        disk.answer(site.folder, .ready(path: site.folder, git: .none))
        model = try await openPanel()
        #expect(model.subtitle(of: site) == "Sem Git  ·  1 terminal")
    }

    @Test func `what any reading finds out about Git goes to the list, whoever asked for it`() async throws {
        let store = TestFolder.new()
        defer {
            disk.cleanUp()
            try? FileManager.default.removeItem(at: store)
        }
        var app = makeProject(try disk.folder("app-pedidos")), site = makeProject(try disk.folder("site"))
        app.usesGit = false
        site.usesGit = true
        site.branch = "main"
        try await leaveTerminals(in: [app], store)
        let service = TestService(folder: store, firstPID: 2000, inspectFolder: disk.inspect), answers = FolderAnswers()
        let scene = Scene(service: service, projects: [app, site], connect: connect(to: service, answers))
        await scene.controller.start()
        try await scene.wait(for: answers)
        try #require(service.shells.count == 1 && scene.controller.list.workspace(app.id)?.usesGit == false)

        // The one that looks for the reason of a shell that failed. No other asks about this folder.
        let asked = disk.checks(of: app.folder).count
        disk.answer(app.folder, .ready(
            path: app.folder, git: .repository(branch: "fix", hasCommits: false, firstCommit: nil)
        ))
        service.shells[0].exit()
        #expect(await waitUntil { scene.controller.list.workspace(app.id)?.branch == "fix" })
        #expect(scene.controller.list.workspace(app.id)?.usesGit == true)
        #expect(disk.checks(of: app.folder).dropFirst(asked).allSatisfy { $0 == .git(knownCommit: nil) })

        // The quick look of the panel.
        disk.answer(site.folder, .denied)
        scene.window.switchProject(nil)
        let model = try #require(scene.canvas.workspacePanel).model
        #expect(await waitUntil { model.folderBadges[site.id] == .denied })
        let known = try #require(scene.controller.list.workspace(site.id))
        #expect(known.usesGit == nil && known.branch == nil)
        #expect(disk.checks(of: site.folder) == [.presence])
    }

    @Test func `a shell that fails in a project says nothing about another whose folder has it inside`() async throws {
        let store = TestFolder.new()
        defer {
            disk.cleanUp()
            try? FileManager.default.removeItem(at: store)
        }
        let app = makeProject(try disk.folder("app-pedidos"))
        var outer = makeProject(try disk.folder("loja")), inner = makeProject(try disk.folder("loja/site"))
        outer.usesGit = false
        inner.usesGit = false
        try await leaveTerminals(in: [inner], store)
        let service = TestService(folder: store, firstPID: 2000, inspectFolder: disk.inspect), answers = FolderAnswers()
        let scene = Scene(service: service, projects: [app, outer, inner], connect: connect(to: service, answers))
        await scene.controller.start()
        try #require(service.shells.count == 1)

        func openPanel() async throws -> WorkspacePanelModel {
            let asked = disk.checks(of: outer.folder).count
            scene.window.switchProject(nil)
            try #require(await waitUntil { disk.checks(of: outer.folder).count > asked })
            try await scene.wait(for: answers)
            return try #require(scene.canvas.workspacePanel).model
        }
        var model = try await openPanel()
        #expect(await waitUntil {
            model.subtitle(of: outer) == "Sem Git  ·  Vazio" && model.subtitle(of: inner) == "Sem Git  ·  1 terminal"
        })

        // While held, a row that waits for a complete reading stays without its label.
        for project in [outer, inner] { disk.hold(project.folder, onlyComplete: true) }
        service.shells[0].exit()
        try #require(await waitUntil { model.subtitle(of: inner) == "1 terminal" })
        #expect(model.subtitle(of: outer) == "Sem Git  ·  Vazio")
        for project in [outer, inner] { disk.release(project.folder) }
        #expect(await waitUntil { model.subtitle(of: inner) == "Sem Git  ·  1 terminal" })
        scene.esc()
        // The same for a panel that opens with the shell already gone.
        model = try await openPanel()
        #expect(model.subtitle(of: outer) == "Sem Git  ·  Vazio")
        #expect(disk.checks(of: outer.folder).allSatisfy { $0 == .presence })
        #expect(disk.checks(of: inner.folder).contains(.git(knownCommit: nil, waitsForGit: true)))
    }

    /// The person closes it or, with `byQuestion`, a question takes its place.
    @Test(arguments: [false, true])
    func `what the panel was finding out about a shell that failed ends with the panel`(byQuestion: Bool) async throws {
        let store = TestFolder.new()
        defer {
            disk.cleanUp()
            try? FileManager.default.removeItem(at: store)
        }
        let app = makeProject(try disk.folder("app-pedidos"))
        var site = makeProject(try disk.folder("site"))
        site.usesGit = false
        try await leaveTerminals(in: [site], store)
        let service = TestService(folder: store, firstPID: 2000, inspectFolder: disk.inspect), answers = FolderAnswers()
        let gone = makeProject(disk.base + "/gone")
        let scene = Scene(service: service, projects: [app, site, gone], connect: connect(to: service, answers))
        await scene.controller.start()
        try #require(service.shells.count == 1)
        let asked = disk.checks(of: site.folder).count
        scene.window.switchProject(nil)
        try #require(await waitUntil { disk.checks(of: site.folder).count > asked })
        try await scene.wait(for: answers)

        // The panel already had its first answers, and this question comes from the failure alone.
        disk.hold(site.folder, onlyComplete: true)
        service.shells[0].exit()
        try #require(await waitUntil { disk.checks(of: site.folder).contains(.git(knownCommit: nil, waitsForGit: true)) })
        if byQuestion {
            await scene.controller.enter(gone.id)
            try #require(scene.canvas.dialog?.title.text == "Localizar gone")
        } else {
            scene.esc()
        }
        try #require(scene.canvas.workspacePanel == nil)
        disk.answer(site.folder, .denied)
        disk.release(site.folder)
        try await scene.wait(for: answers)
        #expect(scene.controller.list.workspace(site.id)?.usesGit == false && (scene.canvas.dialog != nil) == byQuestion)
        if byQuestion { scene.esc() }

        // Another panel finds out by itself.
        scene.window.switchProject(nil)
        let model = try #require(scene.canvas.workspacePanel).model
        #expect(model.folderBadges.isEmpty && model.subtitle(of: site) == "1 terminal")
        #expect(await waitUntil { model.folderBadges[site.id] == .denied })
    }

    /// With `isVisited`, a complete reading from before the failure said that the folder was good.
    @Test(arguments: [true, false])
    func `a shell that fails with the panel open makes its row wait for a single complete reading`(isVisited: Bool) async throws {
        let store = TestFolder.new()
        defer {
            disk.cleanUp()
            try? FileManager.default.removeItem(at: store)
        }
        let app = makeProject(try disk.folder("app-pedidos"))
        var site = makeProject(try disk.folder("site"))
        site.usesGit = false
        try await leaveTerminals(in: [site], store)

        let service = TestService(folder: store, firstPID: 2000, inspectFolder: disk.inspect), answers = FolderAnswers()
        let scene = Scene(service: service, projects: [app, site], connect: connect(to: service, answers))
        await scene.controller.start()
        try #require(service.shells.count == 1)
        if isVisited {
            await scene.controller.enter(site.id)
            try #require(await waitUntil { disk.checks(of: site.folder).contains(.git(knownCommit: nil, waitsForGit: true)) })
            try await scene.wait(for: answers)
            await scene.controller.enter(app.id)
        }
        let before = disk.checks(of: site.folder).count
        scene.window.switchProject(nil)
        let model = try #require(scene.canvas.workspacePanel).model
        // The panel chose the quick look, and got its answer.
        try #require(await waitUntil { disk.checks(of: site.folder).count > before })
        try await scene.wait(for: answers)
        #expect(model.subtitle(of: site) == "Sem Git  ·  1 terminal")

        try disk.close(site.folder)
        disk.hold(site.folder, onlyComplete: true)
        let asked = disk.checks(of: site.folder).count
        service.shells[0].exit()
        #expect(await waitUntil { model.subtitle(of: site) == "1 terminal" })
        disk.release(site.folder)
        #expect(await waitUntil { model.subtitle(of: site) == "Sem acesso  ·  1 terminal" })
        #expect(Array(disk.checks(of: site.folder).dropFirst(asked)) == [.git(knownCommit: nil, waitsForGit: true)])
        #expect(scene.canvas.dialog == nil && scene.controller.document.id == app.id)
    }

    // MARK: Return, and what VoiceOver hears

    @Test(arguments: [("\r", 36), ("\u{03}", 76)] as [(String, UInt16)])
    func `Return opens nothing without a selected row, and no other row takes the place of one that left`(
        key: String, code: UInt16
    ) {
        defer { disk.cleanUp() }
        let scene = Scene(), projects = ["app-pedidos", "loja", "site", "api"].map { makeProject("/tmp/" + $0) }
        scene.window.setContentSize(Metrics.minWindow)
        var opened: [UUID] = []
        let model = showPanel(projects, in: scene) { opened.append($0) }.model
        model.terminalCounts = [projects[1].id: 1, projects[2].id: 1]
        model.query = "zzz"
        scene.key(key, code: code)
        #expect(opened.isEmpty && model.selectedID == nil && model.backgroundProjects.count == 2)

        press(NSDownArrowFunctionKey, scene)
        #expect(model.selectedID == projects[1].id)
        // Its terminal ended, and the row left with it.
        model.terminalCounts = [projects[2].id: 1]
        #expect(model.visibleProjects == [projects[2]] && model.selectedID == nil)
        scene.key(key, code: code)
        #expect(opened.isEmpty)
        press(NSDownArrowFunctionKey, scene)
        scene.key(key, code: code)
        #expect(opened == [projects[2].id])

        // A new filter selects again, and without one the project on the screen is selected.
        model.query = "api"
        #expect(model.selectedID == projects[3].id)
        model.query = ""
        #expect(model.selectedID == projects[0].id)
    }

    @Test func `Return only brings back a selected row that is out of view, and another press opens it`() async throws {
        defer { disk.cleanUp() }
        let scene = Scene(), projects = (0..<20).map { makeProject("/tmp/projeto-\($0)") }
        scene.window.setContentSize(Metrics.minWindow)
        var opened: [UUID] = []
        let panel = showPanel(projects, in: scene) { opened.append($0) }, model = panel.model
        // The list goes to its end, and the selection stays behind.
        model.moveSelection(delta: 19)
        scene.window.layoutIfNeeded()
        model.selectedID = projects[1].id
        try #require(await waitUntil {
            scene.window.layoutIfNeeded()
            return model.rowsOutOfView.contains(.project(projects[1].id))
        })

        scene.key("\r", code: 36)
        for _ in 0..<5 { scene.key("\r", code: 36, isRepeat: true) }
        #expect(opened.isEmpty && model.selectedID == projects[1].id)
        #expect(try await waitUntilShown(in: panel, scene))
        scene.key("\r", code: 36, isRepeat: true)
        #expect(opened.isEmpty)
        scene.key("\r", code: 36)
        #expect(opened == [projects[1].id])
    }

    /// Check the painted row. Merely requesting a scroll already clears the model's out-of-view flag.
    private func waitUntilShown(in panel: WorkspacePanelHostView, _ scene: Scene) async throws -> Bool {
        let color = Tokens.of(panel.model.theme).selectedRowBackground
        for _ in 0..<100 {
            scene.window.layoutIfNeeded()
            let row = selection(color, in: panel.frame, try scene.screenshot())
            if let row, abs(row.height - panel.model.look.row.height) <= 1 { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    @Test func `each arrow says the project it got to, and nothing else does`() async throws {
        defer { disk.cleanUp() }
        let folders = try ["app-pedidos", "clientes/loja", "testes/loja", "es\u{202E}to\u{07}que"].map { try disk.folder($0) }
        let scene = makeScene(projects: folders.map { makeProject($0) })
        await scene.controller.start()
        scene.window.switchProject(nil)
        let model = try #require(scene.canvas.workspacePanel).model
        try #require(scene.announcements.isEmpty)
        /// As in the row of each one.
        func shown(_ folder: String) -> String {
            folder.hasPrefix(Scene.home + "/") ? "~" + folder.dropFirst(Scene.home.count) : folder
        }
        let expected = ["loja, " + shown(folders[1]), "loja, " + shown(folders[2]), "estoque"]
        for _ in 0..<3 { press(NSDownArrowFunctionKey, scene) }
        #expect(scene.announcements == expected)
        // Next arrow reaches the fixed "Sem projeto" row at the end; a further arrow stays there and says nothing more.
        let noProjectSpoken = model.spokenNoProject
        press(NSDownArrowFunctionKey, scene)
        #expect(scene.announcements == expected + [noProjectSpoken])
        press(NSDownArrowFunctionKey, scene)
        model.query = "loja"
        model.query = "zzz"
        scene.key("\r", code: 36)
        #expect(scene.announcements == expected + [noProjectSpoken] && scene.canvas.workspacePanel != nil)
        // Under an empty filter, an arrow reaches the fixed "Sem projeto" row.
        press(NSUpArrowFunctionKey, scene)
        #expect(scene.announcements == expected + [noProjectSpoken, noProjectSpoken] && scene.canvas.workspacePanel != nil)
    }

    // MARK: S6 · Workspace panel, filter, keyboard, running dot, scroll, narrow window

    @Test func `panel filters, navigates with keyboard, shows running dots, blocks canvas scroll, and fits in 640x480`() async throws {
        defer { disk.cleanUp() }
        let (appFolder, _) = try await disk.repository("app-pedidos", branch: "main")
        let saoFolder = try disk.folder("São João")
        let apiXFolder = try disk.folder("x/api")
        let apiYFolder = try disk.folder("y/api")

        let app = makeProject(appFolder)
        let sao = makeProject(saoFolder)
        let apiX = makeProject(apiXFolder)
        let apiY = makeProject(apiYFolder)

        let scene = makeScene(projects: [app, sao, apiX, apiY])
        scene.window.setContentSize(Metrics.minWindow)
        await scene.controller.start()

        // 1 terminal in app-pedidos, 2 in São João (one running sleep 60).
        let client = try #require(scene.controller.connection.client)
        _ = try await client.request(
            .open(id: TerminalID(), project: app.id, folder: app.folder, expectedBranch: nil, grid: Scene.grid),
            as: TerminalState.self
        )
        _ = try await client.request(
            .open(id: TerminalID(), project: sao.id, folder: sao.folder, expectedBranch: nil, grid: Scene.grid),
            as: TerminalState.self
        )
        _ = try await client.request(
            .open(id: TerminalID(), project: sao.id, folder: sao.folder, expectedBranch: nil, grid: Scene.grid),
            as: TerminalState.self
        )
        try #require(await waitUntil { scene.service.shells.count == 3 })
        scene.service.shells[1].inForeground = .program(name: "sleep", agent: nil)
        scene.service.shells[1].emit("tick")

        // In 640×480 the workspace bar does not overlap the branch, and what is free of the header still moves the window.
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.workspaceStrip.frame.maxX < scene.canvas.worktreeBar.frame.minX)
        #expect(scene.canvas.isTitleBar(CGPoint(x: scene.canvas.bounds.midX, y: 4)))

        // Blue dot on workspace bar with required accessibility label. That the service tells it within 3 seconds is in
        // `ServiceCoreTests`.
        #expect(await waitUntil { scene.canvas.workspaceBar.hasOtherRunning })
        #expect(!scene.canvas.workspaceBar.runningDot.isHidden)
        #expect(!scene.canvas.workspaceBar.runningDot.isAccessibilityElement())
        #expect(scene.canvas.workspaceBar.accessibilityLabel()?.contains("programas rodando em outro projeto") == true)

        // Open panel with ⇧⌘O (menu action).
        let menu = NexoApp.menu().item(withTitle: "Projeto")?.submenu
        let switchItem = try #require(menu?.item(withTitle: "Trocar de projeto…"))
        #expect(switchItem.keyEquivalent == "o" && switchItem.keyEquivalentModifierMask == [.command, .shift])
        #expect(scene.window.validateMenuItem(switchItem))
        scene.window.switchProject(nil)

        let panel = try #require(scene.canvas.workspacePanel)
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(panel.frame))
        #expect(panel.frame.width == 380)
        #expect(panel.model.selectedID == app.id)
        #expect(panel.model.hasRunning(sao.id))
        #expect(!panel.model.hasRunning(app.id))

        // Wait for Git read of app-pedidos and São João to populate branch / Sem Git.
        #expect(await waitUntil { scene.controller.list.workspace(app.id)?.branch == "main" })
        // Populate usesGit on São João as if previously visited.
        await scene.controller.enter(sao.id)
        #expect(await waitUntil { scene.controller.list.workspace(sao.id)?.usesGit == false })
        await scene.controller.enter(app.id)
        scene.window.switchProject(nil)
        let reopenedPanel = try #require(scene.canvas.workspacePanel)
        scene.window.layoutIfNeeded()

        #expect(reopenedPanel.model.results.map(\.id) == [app.id, sao.id, apiX.id, apiY.id])
        // The terminals were opened behind the back of the window, and the panel only counts all of them once the service
        // answers with the list it asks for on opening.
        #expect(await waitUntil {
            reopenedPanel.model.terminalCount(of: app.id) == 1 && reopenedPanel.model.terminalCount(of: sao.id) == 2
        })
        #expect(reopenedPanel.model.subtitle(of: scene.controller.list.workspace(app.id)!) == "main  ·  1 terminal")
        #expect(reopenedPanel.model.subtitle(of: scene.controller.list.workspace(sao.id)!) == "Sem Git  ·  2 terminais")
        #expect(await waitUntil {
            reopenedPanel.model.subtitleParts(of: apiX).count == "Vazio" && reopenedPanel.model.subtitleParts(of: apiY).count == "Vazio"
        })
        let apiXSub = reopenedPanel.model.subtitle(of: scene.controller.list.workspace(apiX.id)!)
        let apiYSub = reopenedPanel.model.subtitle(of: scene.controller.list.workspace(apiY.id)!)
        #expect(apiXSub.contains("x/api") && apiXSub.hasSuffix("Vazio"))
        #expect(apiYSub.contains("y/api") && apiYSub.hasSuffix("Vazio"))

        // Filter field has focus and accessibility label.
        #expect(await waitUntil { reopenedPanel.filterField != nil })
        let field = try #require(reopenedPanel.filterField)
        #expect(field.accessibilityLabel() == "Filtrar projetos")
        reopenedPanel.focusFilter()
        let responder = scene.window.firstResponder
        #expect(responder === field || responder === field.currentEditor())

        // Filter: "sao", "api", "zzz", then clear.
        reopenedPanel.model.query = "sao"
        #expect(reopenedPanel.model.results.map(\.id) == [sao.id])
        #expect(reopenedPanel.model.backgroundProjects.map(\.id) == [app.id])

        reopenedPanel.model.query = "api"
        #expect(reopenedPanel.model.results.map(\.id) == [apiX.id, apiY.id])
        #expect(reopenedPanel.model.backgroundProjects.map(\.id) == [app.id, sao.id])

        reopenedPanel.model.query = "zzz"
        #expect(reopenedPanel.model.results.isEmpty)
        reopenedPanel.model.clearFilter()
        #expect(reopenedPanel.model.results.map(\.id) == [app.id, sao.id, apiX.id, apiY.id])
        #expect(reopenedPanel.model.selectedID == app.id)

        // Scrolling over the panel does not move the canvas camera.
        let cameraBefore = scene.canvas.camera
        let overPanel = scene.center(reopenedPanel)
        scene.scroll(0, -120, at: overPanel)
        #expect(scene.canvas.camera == cameraBefore)
        #expect(scene.canvas.card(at: overPanel) === reopenedPanel)

        // Down arrow + Return (real key events through CanvasWindow) opens São João and puts it first; the blue dot disappears.
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125)
        #expect(reopenedPanel.model.selectedID == sao.id)
        scene.key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126)
        #expect(reopenedPanel.model.selectedID == app.id)
        scene.key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125)
        #expect(reopenedPanel.model.selectedID == sao.id)
        scene.key("\r", code: 36)
        #expect(scene.canvas.workspacePanel == nil)
        #expect(await waitUntil { scene.controller.document.id == sao.id })
        #expect(scene.controller.list.workspaces.first?.id == sao.id)
        #expect(!scene.canvas.workspaceBar.hasOtherRunning)
        #expect(scene.canvas.workspaceBar.runningDot.isHidden)

        // Clicking the workspace bar opens the panel; Esc, X, and clicking outside close it without switching.
        scene.click(scene.canvas.workspaceBar)
        #expect(scene.canvas.workspacePanel != nil)
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == sao.id)

        scene.click(scene.canvas.workspaceBar)
        scene.canvas.workspacePanel?.model.onClose()
        #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == sao.id)

        scene.click(scene.canvas.workspaceBar)
        let outside = CGPoint(x: scene.canvas.bounds.maxX - 20, y: scene.canvas.bounds.midY)
        scene.click(at: outside)
        #expect(scene.canvas.workspacePanel == nil && scene.controller.document.id == sao.id)
    }

    // MARK: The keyboard, and the words of a row

    @Test func `however the panel ends without a switch, the terminal in use gets the keyboard back`() async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), moved = makeProject(disk.base + "/site-pessoal")
        let slow = try disk.folder("lento")
        let scene = makeScene(projects: [app, moved], openingDelay: .milliseconds(20))
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)

        func openPanel() throws -> WorkspacePanelModel {
            scene.window.switchProject(nil)
            let panel = try #require(scene.canvas.workspacePanel)
            panel.focusFilter()
            #expect(!frameView.isFocused)
            return panel.model
        }

        // Return on the project that is already on the screen. Holding it down does not reach the program.
        _ = try openPanel()
        scene.key("\r", code: 36)
        #expect(scene.canvas.workspacePanel == nil && frameView.isFocused)
        scene.key("\r", code: 36, isRepeat: true)
        scene.type("echo ok")
        #expect(await waitUntil { scene.service.shells[0].typed.hasSuffix("echo ok\r") })
        #expect(scene.service.shells[0].typed == "echo ok\r")

        // A project whose folder is gone.
        try openPanel().onSelect(moved.id)
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(frameView.isOutlined)
        scene.esc()
        #expect(scene.canvas.dialog == nil && frameView.isFocused)

        // Another folder: given up, the one already open, and one that is not there.
        try openPanel().onOpenFolder()
        #expect(await waitUntil { scene.picker.questions.count == 1 })
        #expect(frameView.isFocused)
        scene.picker.answers = [app.folder]
        try openPanel().onOpenFolder()
        #expect(await waitUntil { scene.canvas.notice?.notice == .alreadyOpen("app-pedidos") })
        #expect(frameView.isFocused)
        scene.picker.answers = [disk.base + "/gone"]
        try openPanel().onOpenFolder()
        try #require(await waitUntil { scene.canvas.dialog != nil })
        scene.esc()
        #expect(frameView.isFocused)

        // With the panel still open, a question or a slow reading takes its place.
        _ = try openPanel()
        scene.picker.answers = [disk.base + "/gone"]
        await scene.controller.chooseFolder()
        try #require(scene.canvas.dialog != nil && scene.canvas.workspacePanel == nil)
        #expect(frameView.isOutlined)
        scene.esc()
        #expect(frameView.isFocused)

        _ = try openPanel()
        disk.hold(slow)
        scene.picker.answers = [slow]
        let choosing = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(scene.canvas.workspacePanel == nil)
        scene.esc()
        disk.release(slow)
        await choosing.value
        #expect(frameView.isFocused)

        // Click the empty desk, clear of the "Ver projetos" action on the notice.
        scene.click(at: Scene.empty)
        #expect(!frameView.isFocused && scene.canvas.workspacePanel == nil)
        _ = try openPanel()
        scene.key("\r", code: 36)
        #expect(!frameView.isFocused && scene.window.firstResponder === scene.canvas)
    }

    /// The columns of the second line of a row that have something written, in a picture of the panel.
    private struct Subtitle {
        let image: NSBitmapImageRep
        /// In pixels, as the columns.
        let area: CGRect
        let scale: Int

        private func column(_ x: Int) -> [ColorValue] { (Int(area.minY)..<Int(area.maxY)).map { image.color(x, $0) } }

        private var written: [Int] {
            let background = image.color(Int(area.minX), Int(area.maxY) - 1)
            return (Int(area.minX)..<Int(area.maxX)).filter { x in !column(x).allSatisfy { $0.isClose(background) } }
        }

        @MainActor private func columns(of text: String) -> Int {
            (Int((text as NSString).size(withAttributes: [.font: Fonts.caption]).width) - 2) * scale
        }

        @MainActor func start(_ text: String) throws -> [ColorValue] {
            let first = try #require(written.first)
            return (first..<first + columns(of: text)).flatMap(column)
        }

        @MainActor func end(_ text: String) throws -> [ColorValue] {
            let last = try #require(written.last)
            return (last - columns(of: text) + 1...last).flatMap(column)
        }
    }

    /// The rows of a panel with 12 terminals in each project, but none in the last one.
    /// On a screen of 2 pixels per point a text may start at half a point, and only a picture with the same pixels has it sharp.
    private func subtitles(
        _ projects: [Workspace], width: CGFloat, scale: Int, query: String = "", badge: FolderBadge? = nil
    ) throws -> [Subtitle] {
        let model = WorkspacePanelModel(
            theme: .light, list: WorkspaceList(projects), activeID: projects[0].id, home: "/tmp",
            onSelect: { _ in }, onOpenFolder: {}, onClose: {}
        )
        for project in projects.dropLast() { model.terminalCounts[project.id] = 12 }
        for project in projects.suffix(2) { model.folderBadges[project.id] = badge }
        if !query.isEmpty { model.query = query }
        try #require(model.results == projects)
        let scene = Scene()
        // Compare the same glyphs on the same backdrop. The menu gradient changes even their antialiased edges by row.
        let options = DisplayOptions.override
        defer { DisplayOptions.override = options }
        DisplayOptions.override = DisplayOptions(reducesTransparency: true)
        let host = WorkspacePanelHostView(model: model)
        scene.window.scale = CGFloat(scale)
        scene.canvas.addSubview(host)
        host.place(in: scene.canvas.bounds)
        host.setFrameSize(CGSize(width: width, height: host.frame.height))
        host.layoutSubtreeIfNeeded()
        let image = try scene.screenshot(host, pixelsPerPoint: scale)
        let look = model.look, row = look.row, top = look.padding + Metrics.Field.height + look.fieldGap
        try #require(host.bounds.height == look.aroundList(hasProjects: true) + row.height * CGFloat(projects.count))
        let left = look.padding + row.padding + row.icon + row.iconGap, right = width - look.padding - row.padding
        return projects.indices.map { index in
            let area = CGRect(
                x: left, y: top + CGFloat(index) * row.height + row.height / 2 + 3, width: right - left, height: 18
            )
            return Subtitle(image: image, area: area.applying(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))), scale: scale)
        }
    }

    @Test(arguments: [380, 420] as [CGFloat], [1, 2])
    func `whatever comes before it, the number of terminals shows whole in its row`(width: CGFloat, scale: Int) throws {
        defer { disk.cleanUp() }
        func same(_ a: [ColorValue], _ b: [ColorValue]) -> Bool { a.count == b.count && zip(a, b).allSatisfy { $0.isClose($1) } }
        func project(_ folder: String, _ branch: String) -> Workspace {
            var workspace = makeProject(folder)
            workspace.usesGit = true
            workspace.branch = branch
            return workspace
        }
        let long = String(repeating: "nome-comprido/", count: 6)

        // The first one is selected, and has other colors.
        let rows = try subtitles([
            project("/a/first", "main"), project("/a/short", "x"), project("/a/common", "feature/PROJ-123-nova-tela-de-pedidos"),
            project("/a/long", long), project("/a/lost", "main"), project("/a/empty", "main"),
        ], width: width, scale: scale, badge: .volumeMissing)
        let count = try rows[1].end("12 terminais")
        for index in 2...4 { #expect(same(try rows[index].end("12 terminais"), count), "\(index)") }
        // What takes the place of the branch is said whole too.
        #expect(same(try rows[4].start("Disco desconectado"), try rows[5].start("Disco desconectado")))

        // Filtering shows the path.
        let filtered = try subtitles([
            project("/a/first", "main"), project("/a/b", "main"), project("/a/" + long + "app", "main"), project("/a/last", "main"),
        ], width: width, scale: scale, query: "a")
        #expect(same(try filtered[2].end("12 terminais"), try filtered[1].end("12 terminais")))
    }

    @Test(arguments: [Metrics.minWindow, Metrics.window], ["projeto-", "W", "um nome "])
    func `a long name does not hide what a notice or a dialog says after it`(window: CGSize, part: String) throws {
        defer { disk.cleanUp() }
        let name = String(String(repeating: part, count: 80).prefix(80)), scene = Scene()
        scene.window.setContentSize(window)
        for (notice, ending) in [
            (CanvasNotice.alreadyOpen(name), " já está aberto."), (.otherLayoutNotSaved(makeProject("/a/" + name)), " neste Mac."),
        ] {
            scene.canvas.show(notice: notice)
            scene.window.layoutIfNeeded()
            let view = try #require(scene.canvas.notice)
            #expect(view.text.naturalWidth <= view.text.frame.width && view.text.text.hasSuffix(ending))
        }
        let content = FolderProblem.volumeMissing.dialog(project: name, folder: "/Volumes/a/" + name, home: "/")
        let dialog = DialogView(content, theme: .light) { _ in }
        dialog.frame = CGRect(origin: .zero, size: window)
        dialog.layout()
        let whole = (dialog.text.text as NSString).boundingRect(
            with: CGSize(width: dialog.text.frame.width, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin,
            attributes: [.font: dialog.text.font]
        )
        #expect(whole.height.rounded(.up) <= dialog.text.frame.height)
    }

    // MARK: S7 · Folder problem badges in panel and menu disabled during dialog

    @Test func `panel distinguishes moved, unavailable, disconnected volume, and denied folders, and menu disables during dialog`() async throws {
        defer { disk.cleanUp() }
        let active = makeProject(try disk.folder("app-pedidos"))
        let moved = makeProject(disk.base + "/site-pessoal")
        let slow = makeProject(try disk.folder("lento"))
        let volume = makeProject("/Volumes/nexo-teste-ausente/biblioteca")
        let closed = makeProject(try disk.folder("Fechada/fechado"))
        disk.answer(slow.folder, .notResponding)
        try disk.close(disk.base + "/Fechada")

        let scene = makeScene(projects: [active, moved, slow, volume, closed])
        await scene.controller.start()
        scene.window.switchProject(nil)

        let panel = try #require(scene.canvas.workspacePanel)
        #expect(await waitUntil {
            panel.model.folderBadges[moved.id] == .moved
                && panel.model.folderBadges[slow.id] == .notResponding
                && panel.model.folderBadges[volume.id] == .volumeMissing
                && panel.model.folderBadges[closed.id] == .denied
        })
        #expect(await waitUntil {
            panel.model.subtitle(of: moved) == "Pasta movida  ·  Vazio"
                && panel.model.subtitle(of: slow) == "Pasta indisponível  ·  Vazio"
                && panel.model.subtitle(of: volume) == "Disco desconectado  ·  Vazio"
                && panel.model.subtitle(of: closed) == "Sem acesso  ·  Vazio"
        })
        scene.esc()

        // Menu items disable while a dialog is open.
        let menu = try #require(NexoApp.menu().item(withTitle: "Projeto")?.submenu)
        let openItem = try #require(menu.item(withTitle: "Abrir pasta…"))
        let switchItem = try #require(menu.item(withTitle: "Trocar de projeto…"))
        #expect(scene.window.validateMenuItem(openItem) && scene.window.validateMenuItem(switchItem))

        await scene.controller.enter(moved.id)
        try #require(scene.canvas.dialog != nil)
        #expect(!scene.window.validateMenuItem(openItem) && !scene.window.validateMenuItem(switchItem))
        scene.esc()
        #expect(scene.window.validateMenuItem(openItem) && scene.window.validateMenuItem(switchItem))
    }

    // MARK: S11(b) · Starting with last project missing opens dialog over recentOnly

    @Test func `starting with missing last project shows dialog over recentOnly`() async throws {
        defer { disk.cleanUp() }
        let site = makeProject(disk.base + "/site-pessoal")
        let other = makeProject(try disk.folder("other"))
        let scene = makeScene(projects: [site, other])
        scene.window.setContentSize(Metrics.minWindow)
        await scene.controller.start()

        #expect(scene.canvas.welcomeView?.model.mode == .recentOnly([site, other]))
        #expect(scene.canvas.dialog?.title.text == "Localizar site-pessoal")
        scene.window.layoutIfNeeded()
        #expect(scene.canvas.bounds.contains(try #require(scene.canvas.welcomeView?.frame)))

        // Dismissing the dialog leaves recentOnly on screen; choosing another project enters it.
        scene.esc()
        #expect(scene.canvas.dialog == nil && scene.canvas.welcomeView?.model.mode == .recentOnly([site, other]))
        await scene.controller.enter(other.id)
        #expect(scene.canvas.welcomeView == nil && scene.controller.document.id == other.id)
    }

    // MARK: S9 · Green located notice with and without restored terminals

    @Test(arguments: Theme.allCases)
    func `locating a folder shows green notice with Layout restaurado only when terminals are alive`(theme: Theme) async throws {
        defer { disk.cleanUp() }
        let (appFolder, appCommit) = try await disk.repository("app-pedidos")
        let draftFolder = try disk.folder("rascunho")
        let app = makeProject(appFolder, commit: appCommit)
        let draft = makeProject(draftFolder)

        let scene = makeScene(projects: [app, draft], noticeDuration: .milliseconds(250))
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        _ = try await scene.open(at: 100, 100)

        let movedApp = try disk.move(appFolder, to: "app-novo")
        let movedDraft = try disk.move(draftFolder, to: "rascunho-novo")

        // Project with a live terminal -> "Pasta localizada. Layout restaurado."
        scene.picker.answers = [movedApp]
        await scene.controller.locate(app.id)
        let restoredNotice = try #require(scene.canvas.notice)
        #expect(restoredNotice.text.text == "Pasta localizada. Layout restaurado.")
        #expect(restoredNotice.button?.label.text == "Ver pasta")
        #expect(restoredNotice.tint == Tokens.of(theme).success)
        scene.window.layoutIfNeeded()
        scene.click(try #require(restoredNotice.button))
        #expect(scene.revealedFolders == [movedApp])

        // Project without terminals -> "Pasta localizada." (no "Layout restaurado."), auto-dismisses.
        scene.picker.answers = [movedDraft]
        await scene.controller.locate(draft.id)
        let emptyNotice = try #require(scene.canvas.notice)
        #expect(emptyNotice.text.text == "Pasta localizada.")
        #expect(emptyNotice.button?.label.text == "Ver pasta")
        #expect(await waitUntil { scene.canvas.notice == nil })
    }

    // MARK: What is on top of what

    /// What a click here would reach.
    private func hit(_ scene: Scene, _ point: CGPoint) -> NSView? {
        scene.window.layoutIfNeeded()
        return scene.canvas.hitTest(scene.canvas.convert(point, to: scene.canvas.superview))
    }

    private func reaches(_ view: NSView?, _ scene: Scene, _ point: CGPoint) -> Bool {
        guard let view else { return false }
        return hit(scene, point)?.isDescendant(of: view) == true
    }

    private func middle(_ area: CGRect) -> CGPoint { CGPoint(x: area.midX, y: area.midY) }

    private func openingCard() -> OpeningHostView {
        OpeningHostView(model: OpeningModel(projectName: "lento", theme: .light) {})
    }

    @Test func `the panel covers the button that brings the terminals back`() async throws {
        defer { disk.cleanUp() }
        // As many as the panel needs to be as tall as it gets.
        let others = (0..<7).map { makeProject(disk.base + "/p\($0)") }
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos"))] + others)
        await scene.controller.start()
        try await scene.open()
        scene.window.setContentSize(Metrics.minWindow)
        scene.scroll(-3000, 0)
        try #require(await waitUntil { scene.canvas.showItems != nil })
        scene.window.switchProject(nil)
        scene.window.layoutIfNeeded()
        let panel = try #require(scene.canvas.workspacePanel), button = try #require(scene.canvas.showItems)
        let shared = button.frame.intersection(panel.frame)
        try #require(!shared.isEmpty)
        #expect(reaches(panel, scene, middle(shared)))
        scene.esc()
        #expect(reaches(button, scene, middle(shared)))
    }

    @Test func `without the service on the first launch, the notice and its button stay in reach`() async throws {
        defer { disk.cleanUp() }
        let scene = Scene(timeout: .milliseconds(200), projects: nil, connect: { throw NexoError.channelClosed })
        scene.window.setContentSize(Metrics.minWindow)
        await scene.controller.start()
        try #require(scene.canvas.welcomeView?.model.mode == .firstLaunch)
        let notice = try #require(scene.canvas.notice)
        #expect(notice.notice == .noService)
        #expect(reaches(notice.button, scene, scene.center(try #require(notice.button))))
        #expect(scene.canvas.bounds.contains(notice.frame))
    }

    @Test(arguments: [true, false])
    func `a notice does not cover Abrir pasta in a small window`(noticeFirst: Bool) async throws {
        defer { disk.cleanUp() }
        let site = makeProject(disk.base + "/site-pessoal"), other = makeProject(try disk.folder("other"))
        let scene = makeScene(projects: [site, other])
        scene.window.setContentSize(Metrics.minWindow)
        await scene.controller.start()
        scene.esc()
        scene.canvas.show(notice: .newerList)
        if noticeFirst {
            let model = try #require(scene.canvas.welcomeView?.model)
            scene.canvas.show(welcome: nil)
            scene.canvas.show(welcome: WelcomeHostView(model: model))
        }
        let welcome = try #require(scene.canvas.welcomeView), notice = try #require(scene.canvas.notice)
        try #require(welcome.model.mode == .recentOnly([site, other]))
        for _ in 0..<2 {
            #expect(notice.frame.minY >= welcome.frame.maxY)
            #expect(scene.canvas.bounds.contains(notice.frame))
            scene.canvas.needsLayout = true
            scene.window.layoutIfNeeded()
        }

        // It does not cover them, and is in its usual place. In a narrow window it is lower.
        for (window, usual) in [(Metrics.window, Metrics.Notice.bottomInset), (Metrics.minWindow, Metrics.Notice.narrowBottomInset)] {
            scene.window.setContentSize(window)
            scene.window.layoutIfNeeded()
            #expect(notice.frame.maxY <= scene.canvas.bounds.maxY - Metrics.Welcome.margin)
            #expect(!notice.frame.intersects(welcome.frame))
            if window == Metrics.minWindow { scene.canvas.show(welcome: nil) }
            scene.window.layoutIfNeeded()
            #expect(notice.frame.maxY == scene.canvas.bounds.maxY - usual)
        }
    }

    @Test(arguments: [Metrics.minWindow, Metrics.window], [true, false])
    func `the panel does not cover a notice, and both stay whole in the window`(window: CGSize, sameNames: Bool) throws {
        defer { disk.cleanUp() }
        let scene = Scene(), projects = (sameNames ? ["x/loja", "y/loja"] : ["loja", "api"]).map { makeProject("/tmp/" + $0) }
        scene.window.setContentSize(window)
        scene.canvas.show(notice: .layoutNotSaved)
        let panel = showPanel(projects, in: scene)
        for isLate in [false, true] {
            if isLate {
                scene.canvas.show(notice: nil)
                scene.canvas.show(notice: .otherLayoutNotSaved(makeProject("/tmp/" + String(repeating: "nome-comprido-", count: 5))))
            }
            scene.window.layoutIfNeeded()
            let notice = try #require(scene.canvas.notice), button = try #require(notice.button)
            for other in [panel, scene.canvas.createButton] { #expect(!notice.frame.intersects(other.frame)) }
            #expect(scene.canvas.bounds.contains(notice.frame) && scene.canvas.bounds.contains(panel.frame))
            #expect(notice.text.naturalWidth <= notice.text.frame.width && reaches(button, scene, scene.center(button)))
            // At least one row shows whole.
            let list = try #require(scrollView(in: panel))
            #expect(list.frame.height >= panel.model.look.row.height)
        }
        scene.canvas.show(panel: nil)
        let usual = window == Metrics.minWindow ? Metrics.Notice.narrowBottomInset : Metrics.Notice.bottomInset
        #expect(scene.canvas.notice?.frame.maxY == scene.canvas.bounds.maxY - usual)
    }

    @Test(arguments: [false, true], [Metrics.minWindow, Metrics.window])
    func `a slow reading shows over the welcome screen, with Cancelar in reach`(hasRecents: Bool, window: CGSize) async throws {
        defer { disk.cleanUp() }
        let slow = try disk.folder("lento"), missing = makeProject(disk.base + "/site-pessoal")
        let scene = makeScene(projects: hasRecents ? [missing] : nil, openingDelay: .milliseconds(20))
        scene.window.setContentSize(window)
        await scene.controller.start()
        if hasRecents { scene.esc() }
        try #require(scene.canvas.welcomeView != nil && scene.canvas.dialog == nil)

        disk.hold(slow)
        scene.picker.answers = [slow]
        let choosing = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        let opening = try #require(scene.canvas.openingView)
        scene.window.layoutIfNeeded()
        let measures = Metrics.Modal.of(windowHeight: window.height)
        let cancel = CGPoint(
            x: opening.frame.maxX - measures.margin - Metrics.Opening.cancelWidth / 2,
            y: opening.frame.maxY - measures.margin - measures.buttonHeight / 2
        )
        for point in [middle(opening.frame), cancel] { #expect(reaches(opening, scene, point)) }
        scene.esc()
        disk.release(slow)
        await choosing.value
        #expect(scene.canvas.openingView == nil && scene.canvas.welcomeView != nil)
    }

    @Test(arguments: [true, false])
    func `whichever comes first, the reading is over the notice, and a question over everything`(noticeFirst: Bool) throws {
        defer { disk.cleanUp() }
        let scene = Scene(), opening = openingCard()
        scene.window.setContentSize(Metrics.minWindow)
        if noticeFirst { scene.canvas.show(notice: .noService) }
        scene.canvas.show(opening: opening)
        if !noticeFirst { scene.canvas.show(notice: .noService) }
        scene.window.layoutIfNeeded()
        let notice = try #require(scene.canvas.notice)
        #expect(opening.frame.maxY < notice.frame.minY)
        // Force an overlap to exercise the stacking order even with the shorter card.
        notice.setFrameOrigin(CGPoint(x: opening.frame.midX - notice.frame.width / 2, y: opening.frame.midY))
        scene.window.layoutIfNeeded()
        let shared = notice.frame.intersection(opening.frame)
        try #require(!shared.isEmpty)
        #expect(reaches(opening, scene, middle(shared)))

        let content = FolderProblem.moved.dialog(project: "a", folder: "/a", home: "/")
        let dialog = DialogView(content, theme: .light) { _ in }
        scene.canvas.show(dialog: dialog)
        // What comes later does not get over it either.
        scene.canvas.show(notice: .newerList)
        scene.canvas.show(opening: openingCard())
        scene.window.layoutIfNeeded()
        let covered: [NSView?] = [scene.canvas.notice, scene.canvas.openingView, scene.canvas.toolbar]
        for view in covered { #expect(reaches(dialog, scene, scene.center(try #require(view)))) }
    }

    // MARK: One that was taken away

    /// What Git says of the folder the person chooses, where one that was taken away seems to be.
    enum Proof: CaseIterable { case same, other, unreadable, notChecked }

    /// macOS may ask the person about a folder as soon as something in it is read, and they did not choose the one of the link.
    @Test(arguments: Proof.allCases, [false, true])
    func `one that was taken away only comes back when Git says that it is there, and nothing opens its link`(
        proof: Proof, isLinked: Bool
    ) async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app")), link = disk.base + "/atalho", files = FileManager.default
        let blog = try await disk.repository("blog"), other = try await disk.repository("outro")
        if isLinked { try files.createSymbolicLink(atPath: link, withDestinationPath: blog.folder) }
        let project = makeProject(isLinked ? link : blog.folder, commit: blog.commit), scene = makeScene(projects: [app, project])
        await scene.controller.start()
        scene.controller.openSidebar()
        try #require(scene.canvas.sidebar).model.actions.remove(project.id)
        let question = try #require(scene.canvas.dialog)
        scene.window.layoutIfNeeded()
        scene.click(question.confirmButton)
        try #require(scene.controller.list.workspaces.map(\.id) == [app.id])

        var chosen = blog.folder
        if proof != .same {
            // The link leads to another one, or another one is in its place.
            try files.removeItem(atPath: project.folder)
            if isLinked {
                try files.createSymbolicLink(atPath: link, withDestinationPath: other.folder)
                chosen = other.folder
            } else {
                chosen = try disk.move(other.folder, to: "blog")
            }
        }
        if proof == .unreadable { disk.answer(chosen, .ready(path: chosen, git: .unreadable)) }
        if proof == .notChecked { disk.answer(chosen, .ready(path: chosen, git: .notChecked)) }
        scene.picker.answers = [chosen]
        await scene.controller.chooseFolder()
        try #require(await waitUntil { scene.controller.document.id != app.id && !scene.canvas.emptyCanvasView.isHidden })
        let list = scene.controller.list, opened = try #require(list.workspace(scene.controller.document.id))
        #expect(opened.folder == chosen && (opened.id == project.id) == (proof == .same) && list.workspaces.count == 2)
        // The other one waits for its folder.
        #expect(list.removed?.map(\.id) == (proof == .same ? nil : [project.id]))
        if isLinked { #expect(disk.checks(of: link).allSatisfy { $0 == .presence }) }
        try await scene.open(at: 460, 283)
        #expect(scene.service.shells.last?.folder == chosen)
    }

    // MARK: The pointer over a card

    enum Cover: CaseIterable { case panel, panelOverEnlarged, reading }

    @Test(arguments: Cover.allCases)
    func `a program does not hear of the pointer over what covers it`(cover: Cover) async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos"))])
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), screen = frameView.surface.screen, shell = scene.service.shells[0]
        shell.emit("\u{1B}[?1003h\u{1B}[?1006hready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        if cover == .panelOverEnlarged {
            scene.click(frameView.enlargeButton)
            try #require(await waitUntil { frameView.columns == Scene.enlargedGrid.columns })
        }
        /// The library hands each movement to every terminal of the window, and then the window tells the canvas. AppKit
        /// would also hand it to the one with the keyboard, for a second time. No `await` comes between it and the
        /// cursors, because the one of the process also changes in other tests.
        func move(to point: CGPoint) async -> [NSCursor] {
            NSCursor.iBeam.set()
            let event = scene.pointer(.mouseMoved, point)
            scene.canvas.frameViews.forEach { $0.surface.screen.mouseMoved(with: event) }
            scene.canvas.pointerMoved(event)
            let cursors = [NSCursor.current, screen.pointerCursor(modifiers: [])]
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
            return cursors
        }

        if cover == .reading { scene.canvas.show(opening: openingCard()) } else { scene.window.switchProject(nil) }
        scene.window.layoutIfNeeded()
        let card = try #require(scene.canvas.workspacePanel ?? scene.canvas.openingView)
        let shared = scene.canvas.convert(screen.bounds, from: screen).intersection(card.frame)
        try #require(!shared.isEmpty)
        // The last one is on the card, between the project and what is below it.
        let parts: [CGFloat] = [0.3, 0.5, 0.7], onCard: [CGFloat] = cover == .reading ? [] : [206]
        for y in parts.map({ shared.minY + shared.height * $0 }) + onCard {
            let point = CGPoint(x: shared.midX, y: y)
            try #require(shared.contains(point))
            // Where the design has the only project of the panel, the fixed "Sem projeto" row, and below the divider "Novo projeto…" and "Abrir outra pasta…".
            let isOnButton = cover != .reading && (
                (136..<196).contains(point.y) || (217..<277).contains(point.y) || (298..<386).contains(point.y)
            )
            let expected = isOnButton ? NSCursor.pointingHand : .arrow, cursors = await move(to: point)
            #expect(cursors == [expected, expected])
        }
        /// Whatever was sent before this has arrived.
        func arrive() async throws { _ = try await scene.controller.connection.client?.request(.list, as: Session.self) }
        try await arrive()
        #expect(shell.typed.isEmpty)

        // The same place, with nothing over it.
        if cover == .reading { scene.canvas.show(opening: nil) } else { scene.esc() }
        _ = await move(to: middle(shared))
        try await arrive()
        #expect(shell.typed.components(separatedBy: "\u{1B}[").count == 2)
    }

    @Test func `the panel changes the cursor under a pointer that does not move, and its field has the I-beam`() async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos"))])
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        // Later at the side of the rows of the panel.
        let text = CGPoint(x: 357, y: 200)
        scene.window.sendEvent(scene.pointer(.mouseMoved, text))
        #expect(NSCursor.current == .iBeam)
        scene.window.switchProject(nil)
        #expect(NSCursor.current == .arrow && frameView.surface.screen.pointerCursor(modifiers: []) == .arrow)

        let panel = try #require(scene.canvas.workspacePanel)
        try #require(await waitUntil { panel.filterField != nil })
        let field = scene.center(try #require(panel.filterField))
        NSCursor.arrow.set()
        scene.window.sendEvent(scene.pointer(.mouseMoved, field))
        #expect(NSCursor.current == .iBeam)
        scene.window.sendEvent(scene.pointer(.mouseMoved, CGPoint(x: panel.frame.midX, y: panel.frame.minY + 7)))
        #expect(NSCursor.current == .arrow)
    }

    /// The cursor after the pointer moves here. No `await` may come between the two, because the one of the process also
    /// changes in other tests.
    private func cursor(_ scene: Scene, _ x: CGFloat, _ y: CGFloat) -> NSCursor {
        NSCursor.crosshair.set()
        scene.window.sendEvent(scene.pointer(.mouseMoved, CGPoint(x: x, y: y)))
        return NSCursor.current
    }

    /// The numbers are where the design has each button, for a canvas of 1120 × 780.
    @Test func `each button of the panel has the cursor of a click, and the rest of the card the arrow`() {
        defer { disk.cleanUp() }
        let scene = Scene(), panel = showPanel([makeProject("/tmp/a"), makeProject("/tmp/b")], in: scene)
        // The first row, its last points, the second, "Sem projeto", "Novo projeto…", "Esc Fechar" and "Abrir outra pasta…".
        for (x, y) in [
            (560, 166), (366, 138), (754, 194), (560, 226), (560, 307), (560, 380), (366, 360), (754, 400), (704, 424), (754, 404),
            (500, 424), (366, 444),
        ] as [(CGFloat, CGFloat)] {
            #expect(cursor(scene, x, y) == .pointingHand, "\(x), \(y)")
        }
        // Above the field, beside its text, below it, beside a row, below the rows, below "Sem projeto" and below "Abrir outra pasta…".
        for (x, y) in [(560, 73), (374, 103), (560, 131), (357, 166), (560, 262), (560, 347), (560, 453)] as [(CGFloat, CGFloat)] {
            #expect(cursor(scene, x, y) == .arrow, "\(x), \(y)")
        }
        #expect(cursor(scene, 500, 103) == .iBeam)

        panel.model.query = "zzz"
        scene.window.layoutIfNeeded()
        #expect(cursor(scene, 430, 207) == .pointingHand)
        #expect(cursor(scene, 510, 207) == .arrow && cursor(scene, 560, 150) == .arrow)
    }

    @Test func `a row that does not show whole has the cursor of a click only where it shows`() {
        defer { disk.cleanUp() }
        let scene = Scene(), projects = (0..<30).map { makeProject("/tmp/p\($0)") }
        let panel = showPanel(projects, in: scene)
        for (delta, selected) in [(0, projects[0]), (20, projects[20]), (9, projects[29])] {
            panel.model.moveSelection(delta: delta)
            #expect(panel.model.selectedID == selected.id)
            scene.window.layoutIfNeeded()
            // Right below the scrollable list (in the divider above "Sem projeto") and right above it.
            #expect(cursor(scene, 560, 536) == .arrow && cursor(scene, 560, 131) == .arrow)
            let list = stride(from: 140, to: 522, by: 5).map { cursor(scene, 560, $0) }
            #expect(list.contains(.pointingHand) && list.allSatisfy { [.pointingHand, .arrow].contains($0) })
        }
    }

    @Test func `the buttons of the welcome cards and of the reading have the cursor of a click`() {
        defer { disk.cleanUp() }
        let first = Scene()
        first.canvas.show(welcome: welcomeCard(.firstLaunch))
        #expect(cursor(first, 775, 548) == .pointingHand && cursor(first, 620, 548) == .pointingHand)
        #expect(cursor(first, 828, 279) == .pointingHand)
        #expect(cursor(first, 500, 310) == .arrow && cursor(first, 420, 548) == .arrow)

        let recent = Scene()
        recent.canvas.show(welcome: welcomeCard(.recentOnly([makeProject("/tmp/a"), makeProject("/tmp/b")])))
        for (x, y) in [(775, 541), (500, 415), (500, 469), (828, 286)] as [(CGFloat, CGFloat)] {
            #expect(cursor(recent, x, y) == .pointingHand, "\(x), \(y)")
        }
        for (x, y) in [(420, 541), (500, 310), (500, 360)] as [(CGFloat, CGFloat)] {
            #expect(cursor(recent, x, y) == .arrow, "\(x), \(y)")
        }

        // Beside the reading, a click does nothing in the card behind it.
        recent.canvas.show(opening: openingCard())
        #expect(cursor(recent, 740, 441) == .pointingHand)
        #expect(cursor(recent, 500, 441) == .arrow && cursor(recent, 775, 541) == .arrow)
        recent.canvas.show(opening: nil)
        #expect(cursor(recent, 775, 541) == .pointingHand)
    }

    /// What marks a button for the cursor is behind it, and does not take the click.
    @Test func `a click gets to the buttons of the cards`() {
        defer { disk.cleanUp() }
        var clicked: [String] = []
        let scene = Scene(), project = makeProject("/tmp/a")
        // SwiftUI takes clicks only in a window that is on the screen, and only from the window.
        scene.window.orderFront(nil)
        defer { scene.window.orderOut(nil) }
        // macOS may make it smaller to fit the screen, and in this size it always fits.
        scene.window.setContentSize(Metrics.minWindow)
        func click(_ x: CGFloat, _ y: CGFloat) {
            scene.window.layoutIfNeeded()
            // It also needs a moment to draw the card and to see the press before the release.
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                scene.window.sendEvent(NSEvent.mouseEvent(
                    with: kind, location: scene.canvas.convert(CGPoint(x: x, y: y), to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: scene.window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1
                )!)
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
        }
        let opening = OpeningHostView(model: OpeningModel(projectName: "a", theme: .light) { clicked.append("cancel") })
        scene.canvas.show(opening: opening)
        click(opening.frame.maxX - 79, opening.frame.maxY - 41)
        scene.canvas.show(opening: nil)
        let welcome = WelcomeHostView(model: WelcomeModel(
            mode: .recentOnly([project]), theme: .light, home: "/tmp",
            onOpenFolder: { clicked.append("open") }, onSelectProject: { _ in clicked.append("recent") }
        ))
        scene.canvas.show(welcome: welcome)
        click(welcome.frame.maxX - 50, welcome.frame.maxY - 35)
        click(welcome.frame.midX, welcome.frame.minY + 146)
        scene.canvas.show(welcome: nil)
        let panel = WorkspacePanelHostView(model: WorkspacePanelModel(
            theme: .light, list: WorkspaceList([project]), activeID: nil, home: "/tmp",
            onSelect: { _ in clicked.append("row") }, onOpenFolder: { clicked.append("other") }, onClose: { clicked.append("close") }
        ))
        scene.canvas.show(panel: panel)
        click(panel.frame.midX, panel.frame.minY + 88)
        click(panel.frame.minX + 110, panel.frame.maxY - 32)
        click(panel.frame.maxX - 60, panel.frame.maxY - 32)
        #expect(clicked == ["cancel", "open", "recent", "row", "other", "close"])
    }

    // MARK: Shortcuts behind a card

    enum Above: CaseIterable { case panel, reading, folderProblem, picker }

    @Test(arguments: Above.allCases, [true, false])
    func `no shortcut gets to a terminal behind something else`(above: Above, enlarged: Bool) async throws {
        defer { disk.cleanUp() }
        let moved = makeProject(disk.base + "/site-pessoal")
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos")), moved])
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        // With these keys on, a program also hears of the ones with Command.
        shell.emit("\u{1B}[>1uready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        if enlarged {
            scene.click(frameView.enlargeButton)
            try #require(await waitUntil { frameView.columns == Scene.enlargedGrid.columns })
        }
        let menu = NexoApp.menu()
        let close = try #require(menu.item(withTitle: "Terminal")?.submenu?.item(withTitle: "Fechar terminal"))
        let paste = try #require(menu.item(withTitle: "Editar")?.submenu?.item(withTitle: "Colar"))
        let screen = frameView.surface.screen
        #expect(scene.window.validateMenuItem(close) && screen.validateUserInterfaceItem(paste))

        switch above {
        case .panel: scene.window.switchProject(nil)
        case .reading: scene.canvas.show(opening: openingCard())
        case .folderProblem:
            await scene.controller.enter(moved.id)
            try #require(scene.canvas.dialog?.title.text == "Localizar site-pessoal")
        case .picker: scene.window.folderPanel = NSWindow()
        }
        #expect(!scene.window.validateMenuItem(close) && !screen.validateUserInterfaceItem(paste))
        scene.clipboard.text = "ls\n"
        scene.window.closeTerminal(nil)
        screen.paste(self)
        // What the menu refuses gets to the window, and stops there.
        for key in ["w", "v", "o"] { scene.key(key, .command) }
        scene.key("O", [.command, .shift])
        /// Whatever was asked before this has been done.
        func arrive() async throws {
            await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
            _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
        }
        try await arrive()
        #expect(!shell.terminated && shell.typed.isEmpty)
        #expect(scene.canvas.frameViews == [frameView] && (scene.canvas.enlarged === frameView) == enlarged)

        // With nothing over it, both work again.
        switch above {
        case .panel, .folderProblem: scene.esc()
        case .reading: scene.canvas.show(opening: nil)
        case .picker: scene.window.folderPanel = nil
        }
        #expect(scene.window.validateMenuItem(close) && screen.validateUserInterfaceItem(paste))
        screen.paste(self)
        #expect(await waitUntil { shell.typed == "ls\r" })
        scene.window.closeTerminal(nil)
        #expect(await waitUntil { scene.canvas.frameViews.isEmpty })
        #expect(shell.terminated && !scene.window.validateMenuItem(close))
    }

    // MARK: Typing behind the reading

    private func arrived(_ scene: Scene) async throws {
        _ = try await scene.controller.connection.client?.request(.list, as: Session.self)
    }

    @Test(arguments: [false, true])
    func `what is typed under Lendo o projeto does not reach the terminal, which gets the keyboard back`(
        enlarged: Bool
    ) async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), slow = try disk.folder("lento")
        let scene = makeScene(projects: [app], openingDelay: .milliseconds(20))
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        shell.emit("ready")
        try #require(await waitUntil { frameView.text.contains("ready") })
        if enlarged {
            scene.click(frameView.enlargeButton)
            try #require(await waitUntil { frameView.columns == Scene.enlargedGrid.columns })
        }

        disk.hold(slow)
        scene.picker.answers = [slow]
        let choosing = Task { await scene.controller.chooseFolder() }
        try #require(await waitUntil { scene.canvas.openingView != nil })
        #expect(!frameView.isFocused && scene.window.firstResponder === scene.canvas)
        scene.type("a")
        scene.key("\r", code: 36)
        try await arrived(scene)
        #expect(shell.typed.isEmpty)

        scene.esc()
        #expect(scene.canvas.openingView == nil && frameView.isFocused)
        #expect((scene.canvas.enlarged === frameView) == enlarged)
        scene.key("x")
        #expect(await waitUntil { shell.typed == "x" })
        disk.release(slow)
        await choosing.value
        #expect(frameView.isFocused && scene.controller.document.id == app.id)
    }

    @Test func `the reading after Localizar pasta also keeps the keyboard from the terminal`() async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos")), moved = makeProject(disk.base + "/site-pessoal")
        let slow = try disk.folder("lento")
        let scene = makeScene(projects: [app, moved], openingDelay: .milliseconds(20))
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        await scene.controller.enter(moved.id)
        disk.hold(slow)
        scene.picker.answers = [slow]
        scene.click(try #require(scene.canvas.dialog?.confirmButton))
        try #require(await waitUntil { scene.canvas.openingView != nil })
        scene.type("a")
        scene.key("\r", code: 36)
        try await arrived(scene)
        #expect(shell.typed.isEmpty && !frameView.isFocused)
        scene.esc()
        disk.release(slow)
        #expect(frameView.isFocused)
    }

    @Test(arguments: [true, false])
    func `a question over the reading keeps the keyboard, whichever of them ends first`(questionFirst: Bool) async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos"))], openingDelay: .milliseconds(20))
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100), shell = scene.service.shells[0]
        shell.inForeground = .program(name: "sleep", agent: nil)
        if questionFirst {
            scene.window.closeTerminal(nil)
            try #require(await waitUntil { scene.canvas.dialog != nil })
            scene.canvas.show(opening: openingCard())
        } else {
            // Asked for just before the reading shows.
            scene.window.closeTerminal(nil)
            scene.canvas.show(opening: openingCard())
            try #require(await waitUntil { scene.canvas.dialog != nil })
        }
        let dialog = try #require(scene.canvas.dialog)
        #expect(scene.window.firstResponder === dialog.cancelButton)
        if questionFirst {
            scene.esc()
            #expect(scene.canvas.dialog == nil && scene.window.firstResponder === scene.canvas)
            scene.key("a")
            scene.canvas.show(opening: nil)
        } else {
            scene.canvas.show(opening: nil)
            #expect(scene.window.firstResponder === dialog.cancelButton)
            scene.esc()
        }
        #expect(frameView.isFocused)
        try await arrived(scene)
        #expect(shell.typed.isEmpty)
    }

    @Test func `without a terminal in use, the end of the reading gives the keyboard to none`() async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos"))])
        await scene.controller.start()
        let frameView = try await scene.open(at: 100, 100)
        scene.click(at: CGPoint(x: 700, y: 700))
        scene.canvas.show(opening: openingCard())
        scene.canvas.show(opening: nil)
        #expect(!frameView.isFocused && scene.window.firstResponder === scene.canvas)
    }

    // MARK: Every way to the panel

    private func switchItem() throws -> NSMenuItem {
        try #require(NexoApp.menu().item(withTitle: "Projeto")?.submenu?.item(withTitle: "Trocar de projeto…"))
    }

    private func press(_ arrow: Int, _ scene: Scene) {
        scene.key(String(UnicodeScalar(arrow)!), [.function, .numericPad], code: arrow == NSDownArrowFunctionKey ? 125 : 126)
    }

    @Test func `with a terminal enlarged, the shortcut and Ver projetos open the panel, and a switch gives the grid back`() async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("app-pedidos")), b = makeProject(try disk.folder("site-pessoal"))
        let scene = makeScene(projects: [a, b])
        await scene.controller.start()
        let opened = try await scene.open(at: 100, 100), id = opened.id, pid = opened.state.pid, frame = opened.frame
        scene.click(opened.enlargeButton)
        try #require(await waitUntil { opened.columns == Scene.enlargedGrid.columns && opened.rows == Scene.enlargedGrid.rows })

        #expect(scene.window.validateMenuItem(try switchItem()))
        scene.window.switchProject(nil)
        #expect(scene.canvas.workspacePanel != nil && scene.canvas.enlarged === opened)
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil && scene.canvas.enlarged === opened && opened.isFocused)

        // The folder already open, from the same place.
        scene.picker.answers = [a.folder]
        await scene.controller.chooseFolder()
        try #require(scene.canvas.notice?.notice == .alreadyOpen("app-pedidos"))
        scene.click(try #require(scene.canvas.notice?.button))
        #expect(scene.canvas.workspacePanel != nil && scene.canvas.notice == nil && scene.canvas.enlarged === opened)

        press(NSDownArrowFunctionKey, scene)
        scene.key("\r", code: 36)
        try #require(await waitUntil { scene.controller.document.id == b.id })
        #expect(scene.canvas.enlarged == nil && scene.canvas.frameViews.isEmpty)
        scene.window.switchProject(nil)
        press(NSDownArrowFunctionKey, scene)
        scene.key("\r", code: 36)
        try #require(await waitUntil { scene.controller.document.id == a.id })
        let back = try #require(scene.canvas.frameView(id))
        #expect(scene.canvas.enlarged == nil && back.state.pid == pid && back.frame == frame)
        #expect(await waitUntil { back.columns == Scene.grid.columns && back.rows == Scene.grid.rows })
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    /// As macOS does: the window hears of a shortcut before the menu.
    private func shortcut(_ key: String, _ scene: Scene, _ modifiers: NSEvent.ModifierFlags = .command) throws -> Bool {
        scene.window.performKeyEquivalent(with: try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: scene.window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
        )))
    }

    /// What is typed in the filter goes in here.
    private func filterEditor(_ scene: Scene) async throws -> NSTextView {
        let panel = try #require(scene.canvas.workspacePanel)
        try #require(await waitUntil { panel.filterField?.currentEditor() != nil })
        return try #require(panel.filterField?.currentEditor() as? NSTextView)
    }

    /// What is done in one turn of the main loop is undone together, and drawn once.
    private func nextTurn(_ editor: NSTextView, _ scene: Scene) async throws {
        try #require(await waitUntil { editor.undoManager?.groupingLevel == 0 })
        scene.window.layoutIfNeeded()
    }

    @Test func `the filter has the shortcuts of any field`() async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos")), makeProject(try disk.folder("api"))])
        await scene.controller.start()
        scene.window.switchProject(nil)
        var editor = try await filterEditor(scene)
        let model = try #require(scene.canvas.workspacePanel).model
        // Nothing to undo or to cut yet. They are still not for the canvas.
        for key in ["z", "x"] { #expect(try shortcut(key, scene)) }
        #expect(model.query.isEmpty && scene.clipboard.text == nil)

        editor.insertText("api", replacementRange: editor.selectedRange())
        #expect(model.query == "api")
        try await nextTurn(editor, scene)
        #expect(try shortcut("a", scene))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 3))
        #expect(try shortcut("x", scene))
        #expect(model.query.isEmpty && editor.string.isEmpty && scene.clipboard.text == "api")
        try await nextTurn(editor, scene)
        #expect(try shortcut("z", scene))
        #expect(model.query == "api" && editor.string == "api")
        #expect(try shortcut("z", scene, [.command, .shift]))
        #expect(model.query.isEmpty)

        // The button takes the text away, and there is nothing of it to undo.
        editor.insertText("zzz", replacementRange: editor.selectedRange())
        try await nextTurn(editor, scene)
        model.clearFilter()
        try #require(await waitUntil { scene.canvas.workspacePanel?.filterField?.stringValue.isEmpty == true })
        for _ in 0..<3 { #expect(try shortcut("z", scene)) }
        #expect(model.query.isEmpty)

        // Nor in the next panel, which has another field.
        editor = try await filterEditor(scene)
        editor.insertText("app", replacementRange: editor.selectedRange())
        try await nextTurn(editor, scene)
        scene.window.switchProject(nil)
        #expect(scene.canvas.workspacePanel == nil)
        #expect(try !shortcut("a", scene))
        scene.window.switchProject(nil)
        editor = try await filterEditor(scene)
        #expect(try shortcut("z", scene))
        #expect(scene.canvas.workspacePanel?.model.query.isEmpty == true && editor.string.isEmpty)
    }

    @Test func `Ver projetos keeps its notice while the panel cannot open`() async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("app-pedidos")), scene = makeScene(projects: [a])
        await scene.controller.start()
        scene.picker.answers = [a.folder]
        await scene.controller.chooseFolder()
        let button = try #require(scene.canvas.notice?.button)
        scene.canvas.show(opening: openingCard())
        #expect(button.accessibilityPerformPress())
        #expect(scene.canvas.workspacePanel == nil && scene.canvas.notice?.notice == .alreadyOpen("app-pedidos"))
        scene.canvas.show(opening: nil)
        #expect(button.accessibilityPerformPress())
        #expect(scene.canvas.workspacePanel != nil && scene.canvas.notice == nil)
    }

    @Test func `with a list of a newer version, welcome is hidden and the panel leads to what is alive`() async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("app-pedidos")), first = makeScene(projects: [a])
        await first.controller.start()
        let id = try await first.open().id
        first.controller.shutDown()
        try Data(#"{"version":99,"groups":[]}"#.utf8).write(to: first.base.appending(path: "workspaces.json"))
        let scene = await first.reopen()
        try #require(scene.canvas.welcomeView == nil && scene.canvas.notice?.notice == .newerList && scene.canvas.frameViews.isEmpty)

        #expect(scene.window.validateMenuItem(try switchItem()))
        scene.window.switchProject(nil)
        scene.window.layoutIfNeeded()
        let panel = try #require(scene.canvas.workspacePanel)
        #expect(panel.model.results.map(\.id) == [a.id])
        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        scene.click(at: CGPoint(x: panel.frame.maxX + 100, y: panel.frame.midY))
        #expect(scene.canvas.workspacePanel == nil && scene.canvas.welcomeView == nil)

        scene.window.switchProject(nil)
        // Sem projeto is active, so arrow up selects the adopted live project `a`.
        press(NSUpArrowFunctionKey, scene)
        scene.key("\r", code: 36)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.id) == [id] })
        #expect(scene.canvas.welcomeView == nil && scene.controller.document.id == a.id)
    }

    @Test func `without folder projects, the panel opens with Sem projeto and no filter`() async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: nil)
        await scene.controller.start()
        #expect(scene.window.validateMenuItem(try switchItem()))
        scene.window.switchProject(nil)
        let panel = try #require(scene.canvas.workspacePanel)
        #expect(!panel.model.hasFilter && panel.model.results.isEmpty && panel.model.openFolderTitle == "Abrir pasta…")
        scene.esc()
        #expect(scene.canvas.workspacePanel == nil && scene.canvas.welcomeView?.model.mode == .firstLaunch)
        scene.picker.answers = [try disk.folder("app-pedidos")]
        await scene.controller.chooseFolder()
        #expect(scene.window.validateMenuItem(try switchItem()))
    }

    // MARK: The second click of a double one

    enum Under: CaseIterable { case header, grid, text }

    /// The click that chooses a project takes its card away, and the second one finds the canvas of that project.
    @Test(arguments: [true, false], Under.allCases)
    func `a double click on a project only switches to it`(inPanel: Bool, under: Under) async throws {
        defer { disk.cleanUp() }
        let a = makeProject(try disk.folder("app-pedidos")), b = makeProject(try disk.folder("site-pessoal"))
        let gone = makeProject(disk.base + "/sumiu"), first = makeScene(projects: [b, a, gone])
        await first.controller.start()
        // Over the second row of each list.
        let point = inPanel ? CGPoint(x: 560, y: 226) : CGPoint(x: 640, y: 350)
        let id = switch under {
        case .header: try await first.open(at: point.x - 110, point.y - 17).id
        case .grid: try await first.open(at: point.x - 110, point.y + 10).id
        case .text: try await first.open(at: point.x - 110, point.y - 100).id
        }
        let shell = first.service.shells[0]
        shell.emit("\u{1B}[?1000h\u{1B}[?1006hready")
        try #require(await waitUntil { first.canvas.frameView(id)?.text.contains("ready") == true })

        var scene = first
        if inPanel {
            await scene.controller.enter(a.id)
            scene.window.switchProject(nil)
        } else {
            first.controller.shutDown()
            try first.listFile.write(WorkspaceList([gone, b, a]))
            scene = await first.reopen()
            scene.esc()
            try #require(scene.canvas.dialog == nil && scene.canvas.welcomeView != nil)
        }
        scene.window.layoutIfNeeded()
        let card: NSView? = inPanel ? scene.canvas.workspacePanel : scene.canvas.welcomeView
        try #require(reaches(card, scene, point))
        // SwiftUI does not take clicks in a window that never appeared.
        scene.click(at: point)
        if inPanel { scene.canvas.workspacePanel?.model.onSelect(b.id) } else { scene.canvas.welcomeView?.model.onSelectProject(b.id) }
        try #require(await waitUntil { scene.controller.document.id == b.id && scene.canvas.frameView(id)?.isFocused == true })
        let frameView = try #require(scene.canvas.frameView(id))
        try #require(await waitUntil { frameView.text.contains("ready") })
        scene.click(at: point, clicks: 2)
        #expect(scene.canvas.enlarged == nil)
        try #require(frameView.isFocused)
        // What is typed goes to the terminal in front, and a click for its program would have come before.
        scene.key("k")
        #expect(await waitUntil { shell.typed.contains("k") })
        #expect(shell.typed == "k")

        // The next click counts again.
        switch under {
        case .header:
            scene.doubleClick(point)
            #expect(scene.canvas.enlarged === frameView)
        case .grid:
            scene.click(at: point)
            #expect(!frameView.isFocused)
        case .text:
            scene.click(at: point)
            #expect(await waitUntil { shell.typed.hasPrefix("k\u{1B}[<0;") })
        }
    }

    enum Leaving: CaseIterable { case closePanel, clickOutside, cancelReading, answer, notice }

    @Test(arguments: Leaving.allCases)
    func `a double click on what leaves the canvas does not get to what was behind it`(leaving: Leaving) async throws {
        defer { disk.cleanUp() }
        let scene = makeScene(projects: [makeProject(try disk.folder("app-pedidos")), makeProject(disk.base + "/sumiu")])
        await scene.controller.start()
        let frameView = try await scene.open(at: 700, 100)
        let point: CGPoint
        switch leaving {
        case .closePanel:
            scene.window.switchProject(nil)
            point = CGPoint(x: 680, y: 343)
            scene.canvas.workspacePanel?.model.onClose()
        case .clickOutside:
            scene.window.switchProject(nil)
            point = CGPoint(x: 500, y: 600)
            scene.click(at: point)
        case .cancelReading:
            scene.canvas.show(opening: openingCard())
            point = CGPoint(x: 690, y: 441)
            scene.canvas.show(opening: nil)
        case .answer:
            await scene.controller.enter(scene.controller.list.workspaces[1].id)
            let button = try #require(scene.canvas.dialog?.buttons.first)
            point = scene.center(button)
            scene.click(at: point)
        case .notice:
            scene.canvas.show(notice: .listNotSaved) { scene.canvas.show(notice: nil) }
            let button = try #require(scene.canvas.notice?.button)
            point = scene.center(button)
            scene.click(at: point)
        }
        try #require(!scene.canvas.hasCard && scene.canvas.notice == nil && frameView.isFocused)
        try #require(hit(scene, point) === scene.canvas)
        scene.click(at: point, clicks: 2)
        #expect(frameView.isFocused)
        scene.click(at: point)
        #expect(!frameView.isFocused)
    }

    // MARK: Where the design has each thing

    /// The smallest rectangle with everything of this color in `area`, in canvas points.
    private func place(of color: ColorValue, in area: CGRect, _ image: NSBitmapImageRep) throws -> CGRect {
        try place(in: area, image) { $0.isClose(color) }
    }

    private func place(in area: CGRect, _ image: NSBitmapImageRep, where matches: (ColorValue) -> Bool) throws -> CGRect {
        let found = find(in: area, image, where: matches)
        return try #require(found)
    }

    private func find(
        in area: CGRect, _ image: NSBitmapImageRep, minimumCoverage: CGFloat = 0, where matches: (ColorValue) -> Bool
    ) -> CGRect? {
        let scale = CGFloat(image.pixelsWide) / image.size.width
        let columns = Int(area.minX * scale)..<Int(area.maxX * scale)
        let minimum = max(1, Int(CGFloat(columns.count) * minimumCoverage))
        var found = CGRect.null
        for y in Int(area.minY * scale)..<Int(area.maxY * scale) {
            var first = columns.upperBound, last = columns.lowerBound, count = 0
            for x in columns where matches(image.color(x, y)) {
                first = min(first, x)
                last = x
                count += 1
            }
            if count >= minimum {
                found = found.union(CGRect(
                    x: CGFloat(first) / scale, y: CGFloat(y) / scale, width: CGFloat(last - first + 1) / scale, height: 1 / scale
                ))
            }
        }
        return found.isNull ? nil : found
    }

    /// A row covers most of the list. Smaller controls such as "Limpar filtro" share its fill.
    private func selection(_ color: ColorValue, in area: CGRect, _ image: NSBitmapImageRep) -> CGRect? {
        find(in: area, image, minimumCoverage: 0.5) { $0.isClose(color) }
    }

    private func selectedRow(in panel: NSView, _ image: NSBitmapImageRep, _ tokens: Tokens) throws -> CGRect {
        let inside = panel.frame.insetBy(dx: 2, dy: 2)
        return try #require(selection(tokens.selectedRowBackground, in: inside, image))
    }

    /// For the darkest pixel of a dark text. The strokes of a light weight may have none with all of the color, and up to 5% of
    /// the background is left in it.
    private func isInk(_ color: ColorValue?, of text: ColorValue, on background: ColorValue) -> Bool {
        guard let color else { return false }
        return [\ColorValue.r, \.g, \.b].allSatisfy { channel in
            let full = Double(text[keyPath: channel]), behind = Double(background[keyPath: channel])
            // As in `isClose`, a color may be off by one.
            return (-1...max(1, (behind - full) * 0.05)).contains(Double(color[keyPath: channel]) - full)
        }
    }

    /// In the light theme, the closest to the color of a text.
    private func darkest(in area: CGRect, _ image: NSBitmapImageRep) -> ColorValue? {
        var darkest: ColorValue?
        _ = find(in: area, image) { color in
            if color.g < darkest?.g ?? .max { darkest = color }
            return false
        }
        return darkest
    }

    /// The rounded corners and the edges between two pixels are off by less than this.
    private func isAt(_ found: CGRect, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> Bool {
        zip([found.minX, found.minY, found.width, found.height], [x, y, width, height]).allSatisfy { abs($0 - $1) <= 1 }
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        if let found = view as? NSScrollView { return found }
        for child in view.subviews {
            if let found = scrollView(in: child) { return found }
        }
        return nil
    }

    /// Gives the list inside `view` one of the two scroll bars of macOS. The one that always shows takes its width from the list.
    /// Returns what a failure needs to tell about it.
    private func setScrollBar(alwaysShown: Bool, in view: NSView) throws -> String {
        func name(_ style: NSScroller.Style) -> String { style == .legacy ? "always shown" : "overlay" }
        let list = try #require(scrollView(in: view))
        list.scrollerStyle = alwaysShown ? .legacy : .overlay
        view.window?.layoutIfNeeded()
        let style = "bar of the list: \(name(list.scrollerStyle)), of the system: \(name(NSScroller.preferredScrollerStyle))"
        return "\(style), has a bar: \(list.hasVerticalScroller), list: \(list.frame.size), rows: \(list.contentView.frame.size)"
    }

    private func welcomeCard(_ mode: WelcomeMode) -> WelcomeHostView {
        WelcomeHostView(model: WelcomeModel(
            mode: mode, theme: .light, home: "/tmp", onOpenFolder: {}, onSelectProject: { _ in }
        ))
    }

    /// The numbers are the ones of the design, for a canvas of 1120 × 780.
    @Test func `the welcome cards and the reading are where the design has them`() throws {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(.light), first = Scene(), firstCard = welcomeCard(.firstLaunch)
        first.canvas.show(welcome: firstCard)
        first.window.layoutIfNeeded()
        #expect(firstCard.frame == CGRect(x: 334, y: 241, width: 532, height: 354))
        /// From the blue to the violet of the button (including its focus ring when focused), and not the light around it.
        func isOfButton(_ color: ColorValue) -> Bool { color.b > 200 && color.r < 140 }
        let ring = Metrics.Button.ringGap + Metrics.focus
        var button = try place(in: CGRect(x: 690, y: 518, width: 164, height: 60), first.screenshot(pixelsPerPoint: 2), where: isOfButton)
        #expect(abs(button.maxX - (838 + ring)) <= 1.5 && abs(button.midY - 548) <= 1.5)
        #expect(abs(button.width - (127 + ring * 2)) <= 3 && abs(button.height - (42 + ring * 2)) <= 3, "\(button)")

        let recent = Scene(), recentCard = welcomeCard(.recentOnly([makeProject("/tmp/a"), makeProject("/tmp/b")]))
        recent.canvas.show(welcome: recentCard)
        recent.window.layoutIfNeeded()
        #expect(recentCard.frame == CGRect(x: 334, y: 248, width: 532, height: 340))
        let image = try recent.screenshot(pixelsPerPoint: 2)
        button = try place(in: CGRect(x: 690, y: 515, width: 160, height: 55), image, where: isOfButton)
        #expect(abs(button.maxX - 838) <= 1.5 && abs(button.midY - 541) <= 1.5)
        // Rows start at 368 and at 388 and 442. The first is selected (blue), the second secondary.
        for (y, color) in [(388, tokens.blue), (442, tokens.secondary)] as [(CGFloat, ColorValue)] {
            let icon = try place(of: color, in: CGRect(x: 376, y: y, width: 40, height: 54), image)
            #expect(icon.minX >= 382 && icon.maxX <= 410 && abs(icon.midY - (y + 27)) <= 4, "\(icon)")
        }

        let reading = Scene(), card = openingCard()
        reading.canvas.show(opening: card)
        reading.window.layoutIfNeeded()
        #expect(card.frame == CGRect(x: 291, y: 291, width: 539, height: 199))
        let picture = try reading.screenshot(pixelsPerPoint: 2)
        let track = try place(of: tokens.progressTrack, in: CGRect(x: 300, y: 384, width: 520, height: 24), picture)
        #expect(track.minY == 392 && track.height == 8 && abs(track.maxX - 802) <= 1)
        let bar = try place(in: CGRect(x: 300, y: 384, width: 520, height: 24), picture, where: isOfButton)
        #expect(bar.minY == 392 && bar.height == 8 && abs(bar.minX - 319) <= 1)
    }

    @Test(arguments: [false, true])
    func `a list of recent projects that scrolls has its rows where a short one has them`(barAlwaysShown: Bool) throws {
        defer { disk.cleanUp() }
        func firstRow(_ projects: Int) throws -> (place: CGRect, bar: String) {
            let scene = Scene()
            let card = welcomeCard(.recentOnly((0..<projects).map { makeProject("/tmp/project-\($0)") }))
            scene.canvas.show(welcome: card)
            scene.window.layoutIfNeeded()
            let bar = try setScrollBar(alwaysShown: barAlwaysShown, in: card)
            card.model.moveSelection(delta: 0)
            let area = CGRect(x: 360, y: 350, width: 480, height: 70)
            return (try place(of: Tokens.of(.light).selectedRowBackground, in: area, scene.screenshot(pixelsPerPoint: 2)), bar)
        }
        let short = try firstRow(3), long = try firstRow(12)
        #expect(isAt(short.place, 368, 361, 464, 54), "\(short.place)")
        #expect(short.place == long.place, "\(long.bar)")
    }

    @Test func `the canvas of a project without terminals is where the design has it, whatever Git says`() {
        defer { disk.cleanUp() }
        for hint in [EmptyCanvasView.GitHint.none, .noGit, .noCommits] {
            let view = EmptyCanvasView(theme: .light)
            view.show(name: "biblioteca", folder: "/tmp/Projetos/biblioteca", home: "/tmp", gitHint: hint)
            view.frame = CGRect(origin: .zero, size: Metrics.window)
            view.layout()
            #expect(abs(view.title.frame.midY - 390) <= 1 && abs(view.path.frame.midY - 426) <= 1)
            #expect(abs(view.hint.frame.midY - 474) <= 1)
            if hint != .none { #expect(abs(view.footnote.frame.midY - 503) <= 1) }
            view.frame.size = Metrics.minWindow
            view.layout()
            #expect(view.bounds.contains(view.title.frame) && view.bounds.contains(view.footnote.frame))
        }
    }

    private func showPanel(
        _ projects: [Workspace], in scene: Scene, onSelect: @escaping (UUID) -> Void = { _ in }
    ) -> WorkspacePanelHostView {
        let panel = WorkspacePanelHostView(model: WorkspacePanelModel(
            theme: .light, list: WorkspaceList(projects), activeID: projects[0].id, home: "/tmp",
            onSelect: onSelect, onOpenFolder: {}, onClose: {}
        ))
        scene.canvas.show(panel: panel)
        scene.window.layoutIfNeeded()
        return panel
    }

    /// Letters, on the gradient of a card of the light theme.
    private func isInk(_ color: ColorValue) -> Bool { color.g < 170 }

    @Test func `the panel is where the design has it`() throws {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(.light), scene = Scene()
        // The names of the design. A single small letter of this weight may have no pixel with all of the color.
        let panel = showPanel([makeProject("/tmp/app-pedidos"), makeProject("/tmp/biblioteca")], in: scene)
        #expect(panel.frame == CGRect(x: 350, y: 66, width: 420, height: 394))
        var image = try scene.screenshot(pixelsPerPoint: 2)
        #expect(isAt(try selectedRow(in: panel, image, tokens), 364, 136, 392, 60))
        let field = try #require(panel.filterField)
        #expect(abs(scene.center(field).y - 103) <= 1)
        // The front of the folder has the whole color.
        let folder = try place(of: tokens.blue, in: CGRect(x: 370, y: 140, width: 40, height: 52), image)
        #expect(isAt(folder, 384.5, 164.5, 16, 7.5), "\(folder)")
        // Only the icon is blue.
        let name = CGRect(x: 415, y: 145, width: 180, height: 22)
        #expect(find(in: name, image) { $0.isClose(tokens.blue) } == nil)
        let nameInk = darkest(in: name, image)
        #expect(isInk(nameInk, of: tokens.text, on: tokens.selectedRowBackground), "\(String(describing: nameInk))")
        let line = try place(of: tokens.dialogBorder, in: CGRect(x: 355, y: 258, width: 410, height: 16), image)
        #expect(isAt(line, 378, 266, 364, 1), "\(line)")
        // "Novo projeto…" starts after its plus, and nothing else is in its row (below "Sem projeto" and its divider).
        let new = try place(in: CGRect(x: 408, y: 361, width: 346, height: 38), image, where: isInk)
        #expect(abs(new.minX - 414) <= 2 && abs(new.midY - 380) <= 3 && new.maxX < 540, "\(new)")
        // "Abrir outra pasta…" starts after its folder, and "Esc Fechar" ends where the rows have their menu end.
        let close = try place(in: CGRect(x: 640, y: 405, width: 114, height: 38), image, where: isInk)
        #expect(abs(close.maxX - 738) <= 1.5 && abs(close.midY - 424) <= 3, "\(close)")
        let other = try place(in: CGRect(x: 408, y: 405, width: 200, height: 38), image, where: isInk)
        #expect(abs(other.minX - 413) <= 1.5 && abs(other.midY - 424) <= 3, "\(other)")

        // The dot of a running program is before the menu of its row, and the project on the screen has none.
        panel.model.runningProjects = Set(panel.model.list.workspaces.map(\.id))
        scene.window.layoutIfNeeded()
        image = try scene.screenshot(pixelsPerPoint: 2)
        #expect(isAt(try place(of: tokens.progress, in: CGRect(x: 600, y: 200, width: 150, height: 52), image), 696, 222, 8, 8))
        #expect(find(in: CGRect(x: 600, y: 140, width: 150, height: 52), image) { $0.isClose(tokens.progress) } == nil)
        panel.model.runningProjects = []

        // Without results.
        panel.model.query = "zzz"
        scene.window.layoutIfNeeded()
        #expect(panel.frame.height == 374)
        image = try scene.screenshot(pixelsPerPoint: 2)
        let message = CGRect(x: 366, y: 140, width: 380, height: 44)
        let text = try place(in: message, image, where: isInk)
        #expect(abs(text.minX - 383) <= 1.5 && text.minY >= 154 && text.maxY <= 176, "\(text)")
        let messageInk = darkest(in: message, image)
        #expect(isInk(messageInk, of: tokens.text, on: tokens.dialogBackground), "\(String(describing: messageInk))")
        let clear = try place(in: CGRect(x: 366, y: 190, width: 380, height: 34), image, where: isInk)
        #expect(abs(clear.minX - 397) <= 1.5 && abs(clear.midY - 207) <= 3, "\(clear)")
    }

    /// With two projects of the same name, and one that the filter leaves out but has terminals.
    @Test func `the projects in the background are where the design has them`() throws {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(.light), scene = Scene()
        let projects = [makeProject("/tmp/x/api"), makeProject("/tmp/y/api"), makeProject("/tmp/z/api"), makeProject("/tmp/other")]
        let panel = showPanel(projects, in: scene)
        #expect(panel.frame == CGRect(x: 350, y: 66, width: 420, height: 514))
        panel.model.terminalCounts[projects[3].id] = 1
        panel.model.query = "api"
        scene.window.layoutIfNeeded()
        #expect(panel.frame == CGRect(x: 350, y: 66, width: 420, height: 565))
        var image = try scene.screenshot(pixelsPerPoint: 2)
        #expect(isAt(try selectedRow(in: panel, image, tokens), 364, 136, 392, 60))
        let line = try place(of: tokens.dialogBorder, in: CGRect(x: 355, y: 318, width: 410, height: 16), image)
        #expect(isAt(line, 364, 326, 392, 1), "\(line)")
        let title = try place(in: CGRect(x: 366, y: 332, width: 380, height: 34), image, where: isInk)
        #expect(abs(title.minX - 383) <= 1.5 && title.maxX < 500, "\(title)")

        panel.model.selectedID = projects[3].id
        scene.window.layoutIfNeeded()
        image = try scene.screenshot(pixelsPerPoint: 2)
        #expect(isAt(try selectedRow(in: panel, image, tokens), 364, 367, 392, 60))

        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        // Of the list there is room for three rows and a half above "Sem projeto".
        #expect(panel.frame == CGRect(x: 88, y: 60, width: 380, height: 404))
    }

    @Test(arguments: Theme.allCases)
    func `the worktrees panel of a folder without Git is where the design has it`(theme: Theme) throws {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(theme), scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let panel = WorktreePanelHostView(model: WorktreePanelModel(
            theme: theme, report: .noRepository, isReading: false, activeFolder: nil, onCanvasFolders: [],
            onSelect: { _ in }, onRetry: {}, onClose: {}
        ))
        scene.canvas.show(worktreePanel: panel)
        scene.window.layoutIfNeeded()
        #expect(panel.frame == CGRect(x: 724, y: 62, width: 380, height: 98))
        let image = try scene.screenshot(pixelsPerPoint: 2)
        // Each one is in a line of its own, and nothing is between them. The X is at the end of the first.
        for (name, line, top) in [
            ("title", CGRect(x: 738, y: 74, width: 310, height: 36), 90),
            ("text", CGRect(x: 738, y: 110, width: 310, height: 30), 120),
        ] as [(String, CGRect, CGFloat)] {
            let text = try place(in: line, image) { !$0.isClose(tokens.dialogBackground) }
            let found = "\(name): left \(text.minX), top \(text.minY) of \(top), right \(text.maxX)"
            #expect(abs(text.minX - 751) <= 2, "\(found)")
            #expect(abs(text.minY - top) <= 3, "\(found)")
            #expect(text.maxX > 888 && text.maxX < 1048, "\(found)")
        }

        scene.window.setContentSize(Metrics.minWindow)
        scene.window.layoutIfNeeded()
        #expect(panel.frame == CGRect(x: 244, y: 62, width: 380, height: 98))
    }

    @Test(arguments: Theme.allCases)
    func `the rows of the worktrees panel are where the design has them, and only the icon of the active one is blue`(
        theme: Theme
    ) throws {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(theme), scene = Scene()
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        let panel = WorktreePanelHostView(model: WorktreePanelModel(
            theme: theme, report: .repository(Self.worktrees, .complete), isReading: false, activeFolder: "/tmp/feat/filtros",
            onCanvasFolders: [], onSelect: { _ in }, onRetry: {}, onClose: {}
        ))
        panel.model.canCreate = true
        panel.model.menuWorktree = Self.worktrees[2]
        scene.canvas.show(worktreePanel: panel)
        scene.window.layoutIfNeeded()
        #expect(panel.frame == CGRect(x: 706, y: 62, width: 398, height: 277))
        let image = try scene.screenshot(pixelsPerPoint: 2)
        // At the rounded corners of a dark card, edge pixels can match the row fill. Measure each axis away from the corners.
        let color = tokens.selectedRowBackground
        let rows = CGRect(x: 750, y: 66, width: 310, height: 190)
        let band = try #require(selection(color, in: rows, image))
        let middle = CGRect(x: panel.frame.minX, y: band.midY - 2, width: panel.frame.width, height: 4)
        let span = try #require(selection(color, in: middle, image))
        let selected = CGRect(x: span.minX, y: band.minY, width: span.width, height: band.height)
        #expect(isAt(selected, 716, 72, 378, 60), "\(selected)")
        // The menu of the second one is open.
        let ends = ([132, 192, 269] as [CGFloat]).map { CGRect(x: 1042, y: $0 + 4, width: 46, height: 52) }
        #expect(isAt(try place(of: tokens.menuButtonBackground, in: ends[0], image), 1050, 145, 34, 34))
        for (y, color) in [(100.5, tokens.secondary), (160.5, tokens.text)] as [(CGFloat, ColorValue)] {
            let dots = try place(in: CGRect(x: 1053, y: y - 4, width: 28, height: 11), image) { $0.isClose(color) }
            #expect(isAt(dots, 1059.5, y, 15, 3))
        }
        // The main one has no menu, and the last row nothing at its end either.
        for end in ends.dropFirst() { #expect(find(in: end, image) { !$0.isClose(tokens.dialogBackground) } == nil) }
        for (row, isActive) in [(72, true), (132, false), (192, false)] as [(CGFloat, Bool)] {
            // The icon, the title and nothing else of the row.
            let icon = CGRect(x: 730, y: row + 5, width: 27, height: 50), title = CGRect(x: 764, y: row + 10, width: 270, height: 20)
            #expect((find(in: icon, image) { $0.isClose(tokens.blue) } != nil) == isActive)
            #expect(find(in: title, image) { $0.isClose(tokens.blue) } == nil)
            #expect(find(in: title, image) { $0.isClose(tokens.text) } != nil)
        }
    }

    /// As Git tells them. The main one is the one of the project.
    private static let worktrees = ["main", "feat/filtros", "fix/timeout"].map {
        Worktree(
            path: "/tmp/" + $0, branch: $0, commit: String(repeating: "0a", count: 20), isMain: $0 == "main",
            isCurrent: $0 == "main"
        )
    }

    @Test func `the worktrees are where the design has them below the projects`() throws {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(.light), scene = Scene()
        let panel = showPanel(["/tmp/a", "/tmp/b", "/tmp/c"].map { makeProject($0) }, in: scene)
        #expect(!panel.model.showsWorktrees)
        panel.model.worktrees = [Self.worktrees[1]]
        #expect(panel.model.showsWorktrees)
        panel.model.worktrees = WorktreePresentation.beyondMain(Self.worktrees)
        for row in [367, 427] as [CGFloat] {
            // Past the last project, and then to the next worktree.
            for _ in 0..<(row == 367 ? 3 : 1) { panel.model.moveSelection(delta: 1) }
            scene.window.layoutIfNeeded()
            let image = try scene.screenshot(pixelsPerPoint: 2)
            #expect(isAt(try selectedRow(in: panel, image, tokens), 364, row, 392, 60))
            // The line above the title of the section, and the title.
            let line = try place(of: tokens.dialogBorder, in: CGRect(x: 355, y: 318, width: 410, height: 16), image)
            #expect(isAt(line, 364, 326, 392, 1), "\(line)")
            let title = try place(in: CGRect(x: 366, y: 332, width: 380, height: 34), image, where: isInk)
            #expect(abs(title.minX - 383) <= 1.5 && title.maxX < 500, "\(title)")
            // Its name is right below the ones of the projects.
            let name = try place(in: CGRect(x: 410, y: row + 8, width: 300, height: 20), image, where: isInk)
            #expect(abs(name.minX - 418) <= 1.5, "\(name)")
        }
    }

    /// The list of the smallest window has no room for the message and for the projects in the background.
    @Test(arguments: [false, true])
    func `another filter shows the list from the top, and the arrows bring the selected row`(barAlwaysShown: Bool) throws {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(.light), scene = Scene()
        scene.window.setContentSize(Metrics.minWindow)
        let projects = ["/tmp/app-pedidos", "/tmp/São João", "/tmp/loja", "/tmp/x/api", "/tmp/y/api"].map { makeProject($0) }
        let panel = showPanel(projects, in: scene)
        panel.model.terminalCounts = [projects[0].id: 1, projects[1].id: 2, projects[2].id: 1]
        #expect(panel.frame == CGRect(x: 88, y: 60, width: 380, height: 404))
        let list = CGRect(x: 90, y: 124, width: 376, height: 168)

        func selectedRow() throws -> CGRect? {
            scene.window.layoutIfNeeded()
            return selection(tokens.selectedRowBackground, in: list, try scene.screenshot(pixelsPerPoint: 2))
        }
        func expectFirstRow(_ filter: String) throws {
            let bar = try setScrollBar(alwaysShown: barAlwaysShown, in: panel)
            let row = try selectedRow()
            #expect(row.map { isAt($0, 98, 124, 360, 48) } == true, "\(filter): \(String(describing: row)), \(bar)")
        }
        func expectMessage(_ filter: String) throws {
            scene.window.layoutIfNeeded()
            let image = try scene.screenshot(pixelsPerPoint: 2)
            let message = CGRect(x: 100, y: 126, width: 350, height: 46)
            let text = find(in: message, image, where: isInk)
            #expect(text.map { abs($0.minX - 115) <= 1.5 && $0.minY >= 142 && $0.maxY <= 164 } == true, "\(filter): \(String(describing: text))")
            let ink = darkest(in: message, image)
            #expect(isInk(ink, of: tokens.text, on: tokens.dialogBackground), "\(filter): \(String(describing: ink))")
            let clear = find(in: CGRect(x: 100, y: 178, width: 350, height: 34), image, where: isInk)
            #expect(clear.map { abs($0.minX - 129) <= 1.5 && abs($0.midY - 195) <= 3 } == true, "\(filter): \(String(describing: clear))")
        }

        panel.model.query = "api"
        try expectFirstRow("the first filter")
        panel.model.query = "zzz"
        try expectMessage("after another filter")
        #expect(try selectedRow() == nil)

        // Nothing is selected, and the arrow goes to the first one of the background, which was out of sight.
        panel.model.moveSelection(delta: -1)
        #expect(panel.model.selectedID == projects[0].id)
        var row = try #require(try selectedRow())
        #expect(row.height >= 47)
        // Out of the fade at the end of the list, also when it is almost the last one.
        for index in [1, 2] {
            panel.model.moveSelection(delta: 1)
            #expect(panel.model.selectedID == projects[index].id)
            row = try #require(try selectedRow())
            #expect(row.height >= 47, "\(index)")
        }

        panel.model.query = "zzzz"
        try expectMessage("after the arrows")
        panel.model.query = "api"
        for _ in 0..<3 { panel.model.moveSelection(delta: 1) }
        row = try #require(try selectedRow())
        #expect(row.minY > 180)
        panel.model.query = "ap"
        try expectFirstRow("another filter after the arrows")
    }

    @Test func `what the new screens share with the design is the same in the tokens`() {
        defer { disk.cleanUp() }
        let tokens = Tokens.of(.light)
        #expect(tokens.selectedRowBackground == ColorValue(0xECEFF8) && tokens.frameBorder == ColorValue(0xD3D8E4))
        #expect([tokens.previousPlaceFill, tokens.lassoFill].allSatisfy { $0.color == ColorValue(0x3781FC) })
        #expect(Fonts.sectionHeader == Fonts.inter(13, weight: 600) && Fonts.fieldLabel == Fonts.inter(13, weight: 400))
        #expect(Fonts.rowTitle == Fonts.inter(14, weight: 400) && Fonts.panelButton == Fonts.inter(13, weight: 400))
        #expect(Fonts.fieldText == Fonts.inter(14, weight: 400) && Fonts.emptyPanel == Fonts.inter(15, weight: 400))
        #expect(Fonts.emptyTitle == Fonts.inter(30, weight: 600) && Fonts.emptyHint == Fonts.inter(16, weight: 400))
        typealias W = Metrics.Welcome
        #expect(W.brandSize == 92 && W.brandRadius == 21)
        #expect(Metrics.WelcomeCard.regular.width == 532 && Metrics.WelcomeCard.compact.width == 464)
    }

    @Test func `the questions about a folder are where the design has them`() throws {
        defer { disk.cleanUp() }
        /// In canvas points, as in the design.
        struct Design {
            let problem: FolderProblem
            let card, cancel, confirm: CGRect
            let lines: [CGFloat]
            let weight: CGFloat
        }
        let designs = [
            Design(
                problem: .moved, card: CGRect(x: 319, y: 274, width: 482, height: 232),
                cancel: CGRect(x: 472, y: 436, width: 103, height: 42), confirm: CGRect(x: 585, y: 436, width: 188, height: 42),
                lines: [338, 367, 396], weight: 550
            ),
            Design(
                problem: .volumeMissing, card: CGRect(x: 291, y: 289, width: 539, height: 203),
                cancel: CGRect(x: 447, y: 422, width: 121, height: 42), confirm: CGRect(x: 578, y: 422, width: 224, height: 42),
                lines: [353, 382], weight: 500
            ),
        ]
        for design in designs {
            let scene = Scene()
            let dialog = DialogView(design.problem.dialog(project: "a", folder: "/a", home: "/"), theme: .light) { _ in }
            scene.canvas.show(dialog: dialog)
            scene.window.layoutIfNeeded()
            func shown(_ view: NSView) -> CGRect { scene.canvas.convert(view.bounds, from: view) }
            #expect(shown(dialog.card) == design.card)
            #expect(shown(dialog.cancelButton) == design.cancel && shown(dialog.confirmButton) == design.confirm)
            #expect(shown(dialog.title).minX == design.card.minX + 28)
            #expect(dialog.lines.map { shown($0).minY } == design.lines)
            #expect(dialog.lines.allSatisfy { shown($0).minX == design.card.minX + 28 })
            #expect(dialog.text.font == Fonts.inter(15, weight: design.weight))
        }
        let close = DialogView(.closing(TerminalID(), program: "npm", folder: "/a", home: "/"), theme: .light) { _ in }
        #expect(close.text.font == Fonts.inter(15, weight: 600))
    }

    // MARK: Appearance, cursor, and 640×480 fit in both themes

    @Test(arguments: Theme.allCases)
    func `workspace bar, running dot, notices, and cursor behave properly in both themes`(theme: Theme) async throws {
        defer { disk.cleanUp() }
        let app = makeProject(try disk.folder("app-pedidos"))
        let other = makeProject(try disk.folder("site-pessoal"))
        let scene = makeScene(projects: [app, other])
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()

        let tokens = Tokens.of(theme)
        scene.canvas.workspaceBar.hasOtherRunning = true
        scene.window.layoutIfNeeded()
        let bar = scene.canvas.workspaceBar
        let strip = scene.canvas.workspaceStrip
        #expect(strip.frame.minY == 11 && strip.frame.height == 46 && abs(strip.frame.midX - 560) <= 0.5)
        let shot = try scene.screenshot()
        // Under the names, in the middle of the well.
        #expect(Surface.of(.well, theme).paints(shot.color(Int(strip.frame.midX), Int(strip.frame.maxY) - 3)))
        let dotRect = scene.canvas.convert(bar.runningDot.bounds, from: bar.runningDot)
        #expect(shot.has(tokens.blue, in: dotRect))
        // Beside the arrow.
        #expect(bar.bounds.contains(bar.runningDot.frame) && bar.runningDot.frame.size == CGSize(width: 6, height: 6))

        // The bar and the first project are clickable. The padding of the card has the arrow.
        scene.window.sendEvent(scene.pointer(.mouseMoved, scene.center(bar)))
        #expect(NSCursor.current == .pointingHand)

        scene.window.switchProject(nil)
        let panel = try #require(scene.canvas.workspacePanel)
        scene.window.layoutIfNeeded()
        NSCursor.iBeam.set()
        let project = CGPoint(x: panel.frame.midX, y: panel.frame.minY + 100)
        scene.window.sendEvent(scene.pointer(.mouseMoved, project))
        #expect(NSCursor.current == .pointingHand)
        let padding = CGPoint(x: panel.frame.midX, y: panel.frame.minY + 6)
        scene.window.sendEvent(scene.pointer(.mouseMoved, padding))
        #expect(NSCursor.current == .arrow)
        scene.esc()

        // New notices fit in the smallest window (640×480) without clipping.
        scene.window.setContentSize(Metrics.minWindow)
        for kind in [
            CanvasNotice.alreadyOpen("app-pedidos"),
            .folderLocated(path: app.folder, restored: true),
            .folderLocated(path: app.folder, restored: false),
        ] {
            scene.canvas.show(notice: kind)
            scene.window.layoutIfNeeded()
            let notice = try #require(scene.canvas.notice)
            #expect(scene.canvas.bounds.contains(notice.frame))
            #expect(notice.text.frame.width >= notice.text.naturalWidth)
        }
    }
}
