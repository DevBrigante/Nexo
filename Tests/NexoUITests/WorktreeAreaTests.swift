import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let commit = String(repeating: "0a", count: 20)
/// The same as `Scene.home`, away from the main thread.
private let home = "/private/tmp"
private let main = Worktree(path: home, branch: "main", commit: commit, isMain: true, isCurrent: true)

private func worktree(_ name: String, _ folder: Worktree.Folder = .ready) -> Worktree {
    Worktree(path: "/wt/" + name, branch: "feat/" + name, commit: commit, folder: folder)
}

private func repository(_ names: String...) -> WorktreeReport {
    .repository([main] + names.map { worktree($0) }, truncated: false)
}

/// Stands for the disk and for Git: every folder is there, on the branch it says.
private final class FakeGit: @unchecked Sendable {
    private let lock = NSLock()
    private var _report = WorktreeReport.repository([main], truncated: false)
    private var _readings = 0
    private var _isHeld = false
    private var _branches: [String: String] = [
        home: "main", "/wt/exportar": "feat/exportar", "/wt/timeout": "feat/timeout", "/wt/busca": "feat/busca",
    ]
    private var _missing: Set<String> = []

    /// What the next reading says, of the folder of the project.
    var report: WorktreeReport {
        get { lock.withLock { _report } }
        set { lock.withLock { _report = newValue } }
    }
    var readings: Int { lock.withLock { _readings } }
    /// While held, a reading does not end.
    var isHeld: Bool {
        get { lock.withLock { _isHeld } }
        set { lock.withLock { _isHeld = newValue } }
    }
    func change(_ folder: String, to branch: String) { lock.withLock { _branches[folder] = branch } }
    func remove(_ folder: String) { lock.withLock { _ = _missing.insert(folder) } }

    func service() -> TestService {
        TestService(
            git: LocalGit(timeout: .seconds(30)) { [self] folder in lock.withLock { _branches[folder] } },
            inspectFolder: { [self] folder, _ in
                if lock.withLock({ _missing.contains(folder) }) { return .missing }
                return .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [self] folder in
                let report = lock.withLock {
                    _readings += 1
                    return folder == home ? _report : .noRepository
                }
                while isHeld { try? await Task.sleep(for: .milliseconds(10)) }
                return report
            }
        )
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    func area(_ name: String) -> CanvasArea? { controller.document.areas.first { $0.folder == "/wt/" + name } }
    var activeFolder: String? {
        controller.document.areas.first { $0.id == controller.document.activeArea }?.folder
    }
    var focused: TerminalID? { canvas.frameViews.first(where: \.isFocused)?.id }
    /// The names in blue.
    var highlighted: [String] { canvas.areaViews.filter(\.isHighlighted).compactMap(\.titleLabel.accessibleText) }

    /// Until everything that was asked of Git has an answer.
    func settleReadings() async throws { try #require(await waitUntil { !self.project.worktrees.isReading }) }

    /// Git says something else from now on, and the window hears of it.
    func read(_ report: WorktreeReport, _ git: FakeGit) async throws {
        try await settleReadings()
        git.report = report
        project.worktrees.refresh()
        try await settleReadings()
    }
}

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeAreaTests {
    private let git = FakeGit()

    private func start() async throws -> Scene {
        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleReadings()
        return scene
    }

    /// The terminals of a layout, all alive, each one in the area of this name. Git has the worktrees of those areas, and
    /// also the ones in `listed`, which are not on the canvas yet.
    private func scene(
        _ terminals: [(CGRect, String?)], empty: [(String, CGRect)] = [], listed: [String] = [], active: String? = nil,
        camera: Camera = Camera()
    ) async throws -> Scene {
        let first = try await start()
        for index in terminals.indices {
            first.drawArea(rect(20, 100, 300, 200))
            try #require(await waitUntil { first.canvas.frameViews.count == index + 1 })
        }
        var areas = empty.map { CanvasArea(folder: "/wt/" + $0, branch: "feat/" + $0, frame: $1) }
        for name in Set(terminals.compactMap { $0.1 }).sorted() {
            areas.append(CanvasArea(folder: "/wt/" + name, branch: "feat/" + name, frame: rect(0, 0, 560, 334)))
        }
        func id(_ name: String?) -> UUID? { name.flatMap { name in areas.first { $0.folder == "/wt/" + name }?.id } }
        let nodes = zip(first.canvas.frameViews, terminals).map {
            CanvasNode(terminal: $0.id.value, frame: $1.0, area: id($1.1))
        }
        let known = areas.map { String($0.folder.dropFirst("/wt/".count)) }
        git.report = .repository([main] + (known + listed).map { worktree($0) }, truncated: false)
        let scene = try await first.reopen(with: CanvasDocument(
            id: Scene.project, nodes: nodes, camera: SavedCamera(camera: camera, viewport: Metrics.window), areas: areas,
            activeArea: id(active)
        ))
        try await scene.settleReadings()
        return scene
    }

    // MARK: Arriving

    @Test func `the worktrees take their places on their own, and nothing else moves`() async throws {
        let scene = try await scene([(rect(100, 80, 600, 400), nil)], listed: ["timeout", "exportar", "busca"])
        let document = scene.controller.document
        #expect(document.areas.map(\.folder) == ["/wt/busca", "/wt/exportar", "/wt/timeout"])
        #expect(document.areas.map(\.frame) == [
            rect(840, 80, 560, 334), rect(1540, 80, 560, 334), rect(840, 554, 560, 334),
        ])
        #expect(scene.canvas.areaViews.map(\.titleLabel.accessibleText) == ["main", "feat/busca", "feat/exportar", "feat/timeout"])
        #expect(scene.highlighted == ["main"] && scene.canvas.worktreeBar.label == "main")
        #expect(scene.canvas.camera == Camera() && scene.canvas.frameViews[0].isFocused && document.activeArea == nil)
        #expect(document.nodes.map(\.frame) == [rect(100, 80, 600, 400)])
        #expect(scene.layoutFile.read() == .current(document))
        // They are where they were in another reading and in another window.
        try await scene.read(git.report, git)
        let reopened = await scene.reopen()
        try await reopened.settleReadings()
        #expect(scene.controller.document == document && reopened.controller.document.areas == document.areas)
    }

    @Test func `on an empty canvas they come to the middle, also after a first reading that failed`() async throws {
        git.report = .unreadable
        let scene = try await start()
        #expect(scene.controller.document.areas.isEmpty && !scene.canvas.emptyCanvasView.isHidden)
        let detached = Worktree(path: "/wt/revisao", branch: nil, commit: commit)
        try await scene.read(.repository([main, detached, worktree("exportar", .volumeMissing)], truncated: false), git)
        #expect(scene.controller.document.areas.map(\.frame) == [rect(280, 254, 560, 334)])
        #expect(scene.canvas.areaViews.map(\.titleLabel.text) == ["0a0a0a0"] && scene.canvas.emptyCanvasView.isHidden)
        #expect(scene.canvas.camera == Camera())
        // The disk is back.
        try await scene.read(.repository([main, detached, worktree("exportar")], truncated: false), git)
        #expect(scene.area("exportar")?.frame == rect(980, 254, 560, 334))
    }

    @Test(arguments: [false, true])
    func `one that arrives during a drawing waits for its end`(givingUp: Bool) async throws {
        let scene = try await scene([(rect(100, 80, 600, 400), nil)])
        scene.pickTool()
        try await scene.read(repository("exportar"), git)
        scene.mouse(.leftMouseDown, 720, 520)
        scene.mouse(.leftMouseDragged, 1100, 720)
        try await scene.read(git.report, git)
        #expect(scene.controller.document.areas.isEmpty && scene.canvas.preview != nil)
        if givingUp {
            scene.esc()
            #expect(scene.area("exportar")?.frame == rect(840, 80, 560, 334))
            return
        }
        scene.service.holdsOpening = true
        scene.mouse(.leftMouseUp, 1100, 720)
        #expect(scene.controller.document.areas.isEmpty && !scene.canvas.isToolActive)
        scene.service.holdsOpening = false
        scene.service.gate.signal()
        // After the terminal too, which may be where the area would have been.
        try #require(await waitUntil { scene.area("exportar") != nil })
        #expect(scene.area("exportar")?.frame == rect(1240, 80, 560, 334))
        #expect(scene.canvas.frameViews.map(\.frame) == [rect(100, 80, 600, 400), rect(720, 520, 380, 200)])
        #expect(scene.controller.document.nodes.map(\.area) == [nil, nil] && scene.activeFolder == nil)
    }

    // MARK: Choosing a worktree

    @Test func `choosing one puts its empty area in view, and choosing it again changes nothing`() async throws {
        let scene = try await scene([(rect(100, 80, 600, 400), nil)], listed: ["exportar"])
        let terminal = scene.canvas.frameViews[0]
        try #require(terminal.isFocused)
        scene.project.choose(worktree("exportar"))
        #expect(scene.area("exportar")?.frame == rect(840, 80, 560, 334))
        #expect(scene.activeFolder == "/wt/exportar" && scene.focused == nil)
        #expect(scene.canvas.camera == Camera(origin: CGPoint(x: 300, y: -14)))
        scene.key("a")
        let document = scene.controller.document
        scene.project.choose(worktree("exportar"))
        #expect(scene.controller.document == document && scene.canvas.camera == document.camera?.camera)
        #expect(scene.layoutFile.read() == .current(document))

        // One that is gone only leads to an area that is already here.
        scene.project.choose(worktree("busca", .missing))
        #expect(scene.controller.document == document)
        scene.project.choose(main)
        #expect(scene.activeFolder == nil && terminal.isFocused)
        scene.project.choose(worktree("exportar", .volumeMissing))
        #expect(scene.activeFolder == "/wt/exportar" && scene.controller.document.areas == document.areas)
        scene.canvas.request(.fitAll)
        #expect(scene.canvas.camera.shows(rect(840, 80, 560, 334), in: Metrics.window))
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    @Test func `the keyboard goes to the terminal in front of the area, and a click changes the active one`() async throws {
        let scene = try await scene([
            (rect(100, 100, 300, 200), nil), (rect(500, 100, 300, 200), "exportar"), (rect(550, 150, 300, 200), "exportar"),
        ], empty: [("busca", rect(1200, 100, 560, 334))])
        let ids = scene.canvas.frameViews.map(\.id)
        #expect(scene.focused == ids[0])
        scene.project.choose(worktree("exportar"))
        #expect(scene.focused == ids[2] && scene.activeFolder == "/wt/exportar")
        scene.key("e")
        #expect(await waitUntil { scene.service.shells[2].typed == "e" })
        // On its header, wherever the camera is.
        let header = scene.shownFrame(try #require(scene.canvas.frameView(ids[0])))
        scene.click(at: CGPoint(x: header.minX + 60, y: header.minY + 12))
        #expect(scene.focused == ids[0] && scene.activeFolder == nil)
        scene.project.choose(worktree("busca"))
        #expect(scene.focused == nil && scene.activeFolder == "/wt/busca")
        scene.key("b")

        // Coming back, the empty area is still the one in use, and no terminal of another takes the keys.
        let document = scene.controller.document, pids = scene.canvas.frameViews.map(\.state.pid)
        let reopened = await scene.reopen()
        #expect(reopened.controller.document.areas == document.areas && reopened.controller.document.nodes == document.nodes)
        #expect(reopened.canvas.frameViews.map(\.state.pid) == pids)
        #expect(reopened.activeFolder == "/wt/busca" && reopened.focused == nil)
        #expect(scene.service.shells.map(\.typed) == ["", "", "e"])
    }

    // MARK: Drawing

    @Test(arguments: [0.42, 1, 1.56] as [CGFloat], [
        (CGPoint(x: 1350, y: 350), "/private/tmp", "main"), (CGPoint(x: 950, y: 150), "/wt/exportar", "feat/exportar"),
        (CGPoint(x: 100, y: 900), "/wt/timeout", "feat/timeout"),
    ] as [(start: CGPoint, folder: String, branch: String)])
    func `a terminal opens in the worktree where its drawing started`(
        scale: CGFloat, drawing: (start: CGPoint, folder: String, branch: String)
    ) async throws {
        // The start of the drawing is always at (100, 100) of the canvas.
        let origin = CGPoint(x: drawing.start.x - 100 / scale, y: drawing.start.y - 100 / scale), end = 100 + 400 * scale
        let scene = try await scene([
            (rect(1300, 300, 300, 200), nil), (rect(840, 500, 300, 200), "timeout"), (rect(1500, 60, 300, 200), "timeout"),
        ], empty: [("exportar", rect(900, 120, 560, 334))], active: "timeout", camera: Camera(origin: origin, scale: scale))
        try #require(scene.canvas.camera.scale == scale)
        #expect(scene.highlighted == ["feat/timeout"])

        // Given up, the name in blue is again the one of the active area.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 100, 100)
        scene.mouse(.leftMouseDragged, end, end)
        // The one in use stays as it was, and the one of the drawing joins it.
        #expect(Set(scene.highlighted) == ["feat/timeout", drawing.branch])
        scene.esc()
        scene.mouse(.leftMouseUp, end, end)
        #expect(scene.highlighted == ["feat/timeout"] && scene.canvas.frameViews.count == 3)

        scene.pickTool()
        scene.mouse(.leftMouseDown, 100, 100)
        scene.mouse(.leftMouseDragged, end, end)
        try #require(await waitUntil { scene.canvas.previewBranch == drawing.branch })
        let preview = try #require(scene.canvas.preview), area = CGRect(origin: drawing.start, size: CGSize(width: 400, height: 400))
        #expect(preview.frame == area)
        #expect(scene.activeFolder == "/wt/timeout" && scene.canvas.worktreeBar.label == "feat/timeout")
        // The one in use stays as it was, and the one of the drawing joins it.
        #expect(Set(scene.highlighted) == ["feat/timeout", drawing.branch])
        scene.mouse(.leftMouseUp, end, end)
        try #require(await waitUntil { scene.canvas.frameViews.count == 4 })
        #expect(scene.canvas.frameViews.last?.frame == area)
        #expect(scene.service.shells.last?.folder == drawing.folder)
        #expect(await waitUntil { scene.canvas.frameViews.last?.branch.text == drawing.branch })
        let node = try #require(scene.controller.document.nodes.last)
        let expected = drawing.folder == home ? nil : drawing.folder
        #expect(scene.controller.document.areas.first { $0.id == node.area }?.folder == expected)
        #expect(scene.activeFolder == expected)
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
    }

    enum Interruption: CaseIterable { case esc, folderGone, branchChanged }

    @Test(arguments: Interruption.allCases)
    func `a drawing that opens nothing leaves everything as it was`(what: Interruption) async throws {
        let scene = try await scene([], empty: [("exportar", rect(300, 200, 560, 334))]), before = scene.controller.document
        // Newer than what Git said, so that it only shows when the look of the drawing itself has answered.
        git.change("/wt/exportar", to: "feat/nova")
        scene.pickTool()
        scene.mouse(.leftMouseDown, 320, 220)
        scene.mouse(.leftMouseDragged, 720, 520)
        try #require(await waitUntil { scene.canvas.previewBranch == "feat/nova" })
        try await scene.settleReadings()
        let readings = git.readings
        switch what {
        case .esc: scene.esc()
        case .folderGone: git.remove("/wt/exportar")
        case .branchChanged: git.change("/wt/exportar", to: "outra")
        }
        scene.mouse(.leftMouseUp, 720, 520)
        if what == .esc {
            // The next one is the first the service hears of, and it goes to the project.
            try await scene.open(at: 20, 100)
            #expect(scene.canvas.notice == nil && scene.service.shells.map(\.folder) == [home])
            #expect(scene.controller.document.areas == before.areas && scene.activeFolder == nil)
            return
        }
        // It opened nothing, so what the person saw may be old.
        #expect(await waitUntil { scene.canvas.notice != nil && git.readings == readings + 1 })
        if what == .folderGone {
            #expect(scene.canvas.notice?.notice == .destinationMissing("/wt/exportar"))
            #expect(scene.canvas.notice?.text.text == "A pasta exportar não foi encontrada. Nenhum terminal foi aberto.")
            #expect(scene.canvas.notice?.button?.label.text == "Voltar")
        }
        if what == .branchChanged { #expect(scene.canvas.notice?.notice == .destinationChanged) }
        #expect(scene.service.shells.isEmpty && scene.canvas.frameViews.isEmpty)
        #expect(scene.controller.document.areas == before.areas && scene.activeFolder == nil)
    }

    // MARK: Enlarged

    @Test func `a new branch while the terminal is enlarged leaves the area where the terminal is`() async throws {
        let frame = rect(900, 300, 540, 342)
        let scene = try await scene(
            [(frame, "exportar")], active: "exportar", camera: Camera(origin: CGPoint(x: 600, y: 100))
        )
        let terminal = scene.canvas.frameViews[0], area = try #require(scene.canvas.areaViews.first)
        try #require(area.areaFrame == frame)
        try #require(await waitUntil { terminal.branch.text == "main" })
        scene.click(terminal.enlargeButton)
        try #require(scene.canvas.enlarged === terminal && terminal.frame != frame)

        git.report = .repository(
            [main, Worktree(path: "/wt/exportar", branch: "feat/nova", commit: commit)], truncated: false
        )
        // `git switch` in the terminal, which is in the folder of the project.
        git.change(home, to: "outra")
        try #require(await waitUntil { area.titleLabel.accessibleText == "feat/nova" })
        #expect(scene.canvas.enlarged === terminal && area.areaFrame == frame)
        scene.click(scene.canvas.exitButton)
        try #require(scene.canvas.enlarged == nil && terminal.frame == frame)
        #expect(scene.canvas.areaViews.first === area && area.frame == rect(900, 268, 540, 32))
    }

    // MARK: When Git is read

    @Test func `it is read only when something asks, and only a complete reading takes an area away`() async throws {
        let scene = try await scene(
            [(rect(100, 100, 300, 200), "timeout")],
            empty: [("exportar", rect(500, 100, 560, 334)), ("busca", rect(1200, 100, 560, 334))], active: "exportar"
        )
        let areas = scene.controller.document.areas, pid = scene.canvas.frameViews[0].state.pid
        var readings = git.readings
        // More than one turn of what looks at the terminals.
        try await Task.sleep(for: .seconds(5))
        #expect(git.readings == readings)

        for report in [
            WorktreeReport.unreadable, .repository([main], truncated: true), .repository([main, worktree("busca")], truncated: false),
        ] {
            #expect(scene.controller.document.areas == areas && scene.activeFolder == "/wt/exportar")
            git.report = report
            scene.controller.openPanel()
            readings += 1
            try #require(await waitUntil { git.readings == readings })
            try await scene.settleReadings()
            if report == .unreadable {
                guard case .repository(let worktrees, false)? = scene.project.worktrees.report else {
                    Issue.record("the last good list was lost")
                    return
                }
                #expect(worktrees.count == 4)
            }
            scene.controller.closePanel()
        }
        #expect(scene.highlighted == [] && scene.canvas.worktreeBar.label == "main")
        #expect(scene.controller.document.areas == areas.filter { $0.folder != "/wt/exportar" } && scene.activeFolder == nil)
        #expect(scene.canvas.frameViews.map(\.state.pid) == [pid])

        scene.pickTool()
        #expect(await waitUntil { git.readings == readings + 1 })
        scene.esc()
        try await scene.settleReadings()
        // `git switch` in the terminal, which is in the folder of the project.
        git.change(home, to: "outra")
        #expect(await waitUntil { git.readings == readings + 2 })
    }

    // MARK: The folder of a worktree

    @Test func `one that Git moved keeps its terminals and its place, and the next one opens in the new folder`() async throws {
        let frame = rect(100, 100, 300, 200)
        let scene = try await scene([(frame, "exportar")], empty: [("busca", rect(500, 100, 560, 334))], active: "exportar")
        let before = scene.controller.document, pid = scene.canvas.frameViews[0].state.pid
        git.change("/novo/exportar", to: "feat/exportar")
        try await scene.read(.repository([
            main, Worktree(path: "/novo/exportar", branch: "feat/exportar", commit: commit), worktree("busca"),
        ], truncated: false), git)
        #expect(scene.controller.document.areas.map(\.id) == before.areas.map(\.id))
        #expect(Set(scene.controller.document.areas.map(\.folder)) == ["/novo/exportar", "/wt/busca"])
        #expect(scene.controller.document.nodes == before.nodes && scene.controller.document.activeArea == before.activeArea)
        #expect(scene.canvas.frameViews.map(\.state.pid) == [pid] && scene.highlighted == ["feat/exportar"])
        #expect(scene.layoutFile.read() == .current(scene.controller.document))

        scene.drawArea(rect(150, 400, 300, 200))
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.service.shells.last?.folder == "/novo/exportar")
    }

    /// `nil` is one that Git no longer has.
    @Test(arguments: [
        (.missing, "Pasta movida"), (.volumeMissing, "Disco desconectado"), (.denied, "Sem acesso"),
        (.notResponding, "Pasta indisponível"), (nil, "Pasta movida"),
    ] as [(Worktree.Folder?, String)])
    func `a worktree with a problem says it, and loses neither terminals nor places`(
        folder: Worktree.Folder?, text: String
    ) async throws {
        let scene = try await scene([(rect(100, 100, 300, 200), "exportar")], active: "exportar")
        let document = scene.controller.document, pid = scene.canvas.frameViews[0].state.pid
        let label = try #require(scene.canvas.areaViews.first).titleLabel
        #expect(label.accessibleText == "feat/exportar")
        try await scene.read(.repository([main] + (folder.map { [worktree("exportar", $0)] } ?? []), truncated: false), git)
        #expect(label.accessibleText == "feat/exportar  ·  " + text)
        #expect(scene.controller.document == document && scene.canvas.frameViews.map(\.state.pid) == [pid])
        #expect(scene.canvas.worktreeBar.label == "feat/exportar")

        // The keyboard goes on in the terminal, whatever the folder has.
        scene.key("e")
        #expect(await waitUntil { scene.service.shells[0].typed == "e" })
        try await scene.read(repository("exportar"), git)
        #expect(label.accessibleText == "feat/exportar" && scene.controller.document == document)
    }

    @Test func `an answer that arrives with another project on the screen changes nothing`() async throws {
        let first = Workspace(id: Scene.project, folder: Scene.home), second = Workspace(id: UUID(), folder: "/other")
        git.report = repository("exportar")
        let scene = Scene(service: git.service(), projects: [first, second])
        await scene.controller.start()
        try await scene.settleReadings()
        scene.project.choose(worktree("exportar"))
        let areas = scene.controller.document.areas
        try #require(areas.count == 1)

        // Without the worktree, a complete reading would take its area away.
        let good = git.report, readings = git.readings
        git.isHeld = true
        git.report = .repository([main], truncated: false)
        scene.project.worktrees.refresh()
        try #require(await waitUntil { git.readings == readings + 1 })
        let late = scene.project.worktrees
        git.report = good
        await scene.controller.enter(second.id)
        #expect(scene.controller.document.id == second.id && scene.controller.document.areas.isEmpty)
        git.isHeld = false
        try #require(await waitUntil { !late.isReading })
        try await scene.settleReadings()
        #expect(scene.controller.document.areas.isEmpty)
        await scene.controller.enter(first.id)
        try await scene.settleReadings()
        #expect(scene.controller.document.areas == areas && scene.activeFolder == "/wt/exportar")
    }
}
