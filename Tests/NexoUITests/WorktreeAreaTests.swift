import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
import NexoTestSupport
@testable import NexoUI
import Testing

private let commit = String(repeating: "0a", count: 20)
/// The same as `Scene.home`, away from the main thread.
private let home = "/private/tmp"
private let main = Worktree(path: home, branch: "main", commit: commit, isMain: true, isCurrent: true)

private func worktree(_ name: String, _ folder: Worktree.Folder = .ready) -> Worktree {
    Worktree(
        path: "/wt/" + name, branch: "feat/" + name, commit: commit, folder: folder,
        identity: folder == .ready ? name + "@1" : nil
    )
}

private func repository(_ names: String...) -> WorktreeReport {
    .repository([main] + names.map { worktree($0) }, .complete)
}

/// Stands for the disk and for Git: every folder is there, on the branch it says.
private final class FakeGit: @unchecked Sendable {
    private let lock = NSLock()
    private var _report = WorktreeReport.repository([main], .complete)
    private var _readings = 0
    private var _holdsReadings = false
    private var _held: [(CheckedContinuation<WorktreeReport, Never>, WorktreeReport)] = []
    private var _looks: [String: Int] = [:]
    private var _gates: [String: DispatchSemaphore] = [:]
    private var _branches: [String: String] = [
        home: "main", "/wt/exportar": "feat/exportar", "/wt/timeout": "feat/timeout", "/wt/busca": "feat/busca",
    ]
    private var _missing: Set<String> = []
    private var _denied: Set<String> = []
    private var _identities: [String: String] = [:]
    private var _worktreeChecks = 0
    private var _checkedFolders: [String] = []
    private var _heldCheckFolders: Set<String> = []
    private var _heldChecks: [(String, CheckedContinuation<Void, Never>)] = []
    private var _slowFolder: String?
    private var _startedInspections = 0
    private var _answeredInspections = 0

    /// What the next reading says, of the folder of the project.
    var report: WorktreeReport {
        get { lock.withLock { _report } }
        set { lock.withLock { _report = newValue } }
    }
    var readings: Int { lock.withLock { _readings } }
    var worktreeChecks: Int { lock.withLock { _worktreeChecks } }
    var checkedFolders: [String] { lock.withLock { _checkedFolders } }
    func holdChecks(of folder: String) { lock.withLock { _ = _heldCheckFolders.insert(folder) } }
    func releaseChecks(of folder: String) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            _heldCheckFolders.remove(folder)
            let ready = _heldChecks.filter { $0.0 == folder }.map(\.1)
            _heldChecks.removeAll { $0.0 == folder }
            return ready
        }
        for continuation in waiting { continuation.resume() }
    }
    /// Git is slow in this folder: only the quick look at it ends, until this is `nil` again.
    var slowFolder: String? {
        get { lock.withLock { _slowFolder } }
        set { lock.withLock { _slowFolder = newValue } }
    }
    /// How many of the slow ones were asked for.
    var startedInspections: Int { lock.withLock { _startedInspections } }
    /// The first `count` of them end, and the ones after go on waiting.
    func answerInspections(_ count: Int) { lock.withLock { _answeredInspections = count } }
    /// A reading that starts now has its answer, but only gives it at `releaseReadings`. The ones after `false` do not wait.
    var holdsReadings: Bool {
        get { lock.withLock { _holdsReadings } }
        set { lock.withLock { _holdsReadings = newValue } }
    }
    func releaseReadings() {
        let held = lock.withLock {
            defer { _held = [] }
            return _held
        }
        for (reading, report) in held { reading.resume(returning: report) }
    }

    /// How many times the branch of this folder was read.
    func looks(_ folder: String) -> Int { lock.withLock { _looks[folder, default: 0] } }
    /// The next one finds the branch of its start, and only tells it after the signal.
    func holdLook(_ folder: String) -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        lock.withLock { _gates[folder] = gate }
        return gate
    }
    func change(_ folder: String, to branch: String) { lock.withLock { _branches[folder] = branch } }
    /// macOS does not let Nexo open it, which a quick look does not notice.
    func setDenied(_ folders: Set<String>) { lock.withLock { _denied = folders } }
    func remove(_ folder: String) { lock.withLock { _ = _missing.insert(folder) } }
    func putBack(_ folder: String) { lock.withLock { _ = _missing.remove(folder) } }
    /// Another worktree is in this folder, on a branch with the same name.
    func replace(_ folder: String, by identity: String) { lock.withLock { _identities[folder] = identity } }

    private func look(_ folder: String) -> String? {
        let (branch, gate) = lock.withLock {
            _looks[folder, default: 0] += 1
            return (_branches[folder], _gates.removeValue(forKey: folder))
        }
        gate?.wait()
        return branch
    }

    func service(folder: URL? = nil, firstPID: Int = 1000) -> TestService {
        TestService(
            folder: folder, firstPID: firstPID, git: LocalGit(timeout: .seconds(30)) { [self] in look($0) },
            inspectFolder: { [self] folder, check in
                if check != .presence, slowFolder == folder {
                    let number = lock.withLock {
                        _startedInspections += 1
                        return _startedInspections
                    }
                    while lock.withLock({ _slowFolder == folder && number > _answeredInspections }) {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
                if lock.withLock({ _missing.contains(folder) }) { return .missing }
                if check != .presence, lock.withLock({ _denied.contains(folder) }) { return .denied }
                return .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { [self] folder in
                await withCheckedContinuation { reading in
                    let answer: WorktreeReport? = lock.withLock {
                        _readings += 1
                        let report = folder == home ? _report : .noRepository
                        guard _holdsReadings else { return report }
                        _held.append((reading, report))
                        return nil
                    }
                    if let answer { reading.resume(returning: answer) }
                }
            },
            checkWorktree: { [self] folder, claim in
                // To open one again, the service asks the worktree itself.
                let shouldHold = lock.withLock {
                    _worktreeChecks += 1
                    _checkedFolders.append(folder)
                    return _heldCheckFolders.contains(folder)
                }
                if shouldHold {
                    await withCheckedContinuation { continuation in
                        let resumeNow = lock.withLock {
                            guard _heldCheckFolders.contains(folder) else { return true }
                            _heldChecks.append((folder, continuation))
                            return false
                        }
                        if resumeNow { continuation.resume() }
                    }
                }
                return lock.withLock {
                    [home, folder].contains(claim.project)
                        && (_identities[folder] ?? claim.identity) == claim.identity
                }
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
    /// also the ones in `listed`, which nobody chose yet.
    private func scene(
        _ terminals: [(CGRect, String?)], empty: [(String, CGRect)] = [], listed: [String] = [], active: String? = nil,
        camera: Camera = Camera()
    ) async throws -> Scene {
        let first = try await start()
        for index in terminals.indices {
            first.drawArea(rect(100, 100, 300, 200))
            try #require(await waitUntil { first.canvas.frameViews.count == index + 1 })
        }
        var areas = empty.map { CanvasArea(folder: "/wt/" + $0, branch: "feat/" + $0, identity: $0 + "@1", frame: $1) }
        for name in Set(terminals.compactMap { $0.1 }).sorted() {
            areas.append(CanvasArea(
                folder: "/wt/" + name, branch: "feat/" + name, identity: name + "@1", frame: rect(0, 0, 560, 334)
            ))
        }
        func id(_ name: String?) -> UUID? { name.flatMap { name in areas.first { $0.folder == "/wt/" + name }?.id } }
        let nodes = zip(first.canvas.frameViews, terminals).map {
            CanvasNode(terminal: $0.id.value, frame: $1.0, area: id($1.1))
        }
        let known = areas.map { String($0.folder.dropFirst("/wt/".count)) }
        git.report = .repository([main] + (known + listed).map { worktree($0) }, .complete)
        let scene = try await first.reopen(with: CanvasDocument(
            id: Scene.project, nodes: nodes, camera: SavedCamera(camera: camera, viewport: Metrics.window), areas: areas,
            activeArea: id(active)
        ))
        try await scene.settleReadings()
        return scene
    }

    // MARK: Choosing a worktree

    @Test func `the worktrees stay out of the canvas until the person chooses them`() async throws {
        let scene = try await scene([(rect(100, 80, 600, 400), nil)], listed: ["timeout", "exportar", "busca"])
        #expect(scene.project.worktrees.report == git.report && scene.controller.document.areas.isEmpty)
        #expect(scene.canvas.areaViews.map(\.titleLabel.accessibleText) == ["main"] && scene.highlighted == ["main"])
        // Not even after another reading, a drawing or the terminal it opens.
        try await scene.read(git.report, git)
        scene.drawArea(rect(720, 520, 380, 200))
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        try await scene.settleReadings()
        #expect(scene.controller.document.areas.isEmpty && scene.controller.document.nodes.map(\.area) == [nil, nil])

        scene.project.choose(worktree("exportar"))
        let document = scene.controller.document
        #expect(document.areas.map(\.frame) == [rect(1240, 80, 560, 334)] && scene.activeFolder == "/wt/exportar")
        try await scene.read(git.report, git)
        let reopened = await scene.reopen()
        try await reopened.settleReadings()
        #expect(scene.controller.document.areas == document.areas && reopened.controller.document.areas == document.areas)
    }

    @Test func `on an empty canvas the chosen one goes to the middle, also after a first reading that failed`() async throws {
        git.report = .unreadable
        let scene = try await start()
        let detached = Worktree(path: "/wt/revisao", branch: nil, commit: commit)
        try await scene.read(.repository([main, detached, worktree("exportar", .volumeMissing)], .complete), git)
        scene.project.choose(worktree("exportar", .volumeMissing))
        #expect(scene.controller.document.areas.isEmpty && !scene.canvas.emptyCanvasView.isHidden)
        scene.project.choose(detached)
        #expect(scene.controller.document.areas.map(\.frame) == [rect(320, 251, 560, 334)])
        #expect(scene.canvas.emptyCanvasView.isHidden && scene.canvas.camera == Camera())
        // The disk is back.
        try await scene.read(.repository([main, detached, worktree("exportar")], .complete), git)
        scene.project.choose(worktree("exportar"))
        #expect(scene.area("exportar")?.frame == rect(1020, 251, 560, 334))
    }

    @Test func `choosing one puts its empty area in view, and choosing it again changes nothing`() async throws {
        let scene = try await scene([(rect(100, 80, 600, 400), nil)], listed: ["exportar"])
        let terminal = scene.canvas.frameViews[0]
        try #require(terminal.isFocused)
        scene.project.choose(worktree("exportar"))
        #expect(scene.area("exportar")?.frame == rect(840, 80, 560, 334))
        #expect(scene.activeFolder == "/wt/exportar" && scene.focused == nil)
        #expect(scene.canvas.camera == Camera(origin: CGPoint(x: 320, y: -48)))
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
        #expect(scene.canvas.camera.shows(rect(840, 80, 560, 334), in: CanvasMetrics.desk(in: Metrics.window)))
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    @Test func `after reopening an empty worktree choosing the project gives space to draw in the main folder`() async throws {
        let scene = try await scene([], listed: ["exportar"])
        scene.project.choose(worktree("exportar"))
        let area = try #require(scene.area("exportar"))
        let reopened = await scene.reopen()
        try await reopened.settleReadings()
        #expect(reopened.activeFolder == "/wt/exportar")
        #expect(reopened.canvas.camera.shows(area.frame, in: reopened.canvas.openDesk))

        reopened.project.choose(main)
        #expect(reopened.activeFolder == nil)
        #expect(!reopened.canvas.camera.shows(area.frame, in: reopened.canvas.openDesk))
        #expect(reopened.controller.document.areas == [area])
        try await reopened.open()
        #expect(reopened.service.shells.map(\.folder) == [home])
        #expect(reopened.controller.document.nodes.first?.area == nil)
    }

    @Test(arguments: [
        ("\u{7F}", NSEvent.ModifierFlags(), UInt16(51)),
        (String(UnicodeScalar(NSDeleteFunctionKey)!), NSEvent.ModifierFlags.function, UInt16(117)),
    ])
    func `an empty worktree area can be selected and removed with Delete without touching Git`(
        key: String, modifiers: NSEvent.ModifierFlags, code: UInt16
    ) async throws {
        let scene = try await scene([], listed: ["exportar"])
        scene.project.choose(worktree("exportar"))
        let area = try #require(scene.area("exportar"))
        let reopened = await scene.reopen()
        try await reopened.settleReadings()

        // Reopened with the empty area active: ring is visible and Esc clears the selection.
        let view = try #require(reopened.canvas.areaViews.first { $0.areaID == area.id })
        #expect(reopened.project.selectedArea == area.id && view.hasRing && view.isAccessibilitySelected())
        reopened.esc()
        #expect(reopened.project.selectedArea == nil && !view.hasRing && !view.isAccessibilitySelected())
        reopened.key(key, modifiers, code: code)
        #expect(reopened.controller.document.areas == [area])

        // Clicking inside the empty area selects it again; modifiers and repeats never remove it.
        let shown = reopened.canvas.shown(view.areaFrame)
        reopened.click(at: CGPoint(x: shown.midX, y: shown.midY))
        #expect(reopened.project.selectedArea == area.id && view.hasRing && reopened.window.firstResponder === reopened.canvas)
        reopened.key(key, modifiers.union(.command), code: code)
        reopened.key(key, modifiers, code: code, isRepeat: true)
        #expect(reopened.controller.document.areas == [area])

        // Clicking empty canvas outside the area clears the selection.
        reopened.click(at: CGPoint(x: shown.minX - 40, y: shown.midY))
        #expect(reopened.project.selectedArea == nil && !view.hasRing)
        reopened.key(key, modifiers, code: code)
        #expect(reopened.controller.document.areas == [area])

        // Clicking the area and pressing Delete removes only the canvas geometry and persists across reopen.
        reopened.click(at: CGPoint(x: shown.midX, y: shown.midY))
        reopened.key(key, modifiers, code: code)
        #expect(reopened.controller.document.areas.isEmpty && reopened.canvas.areaViews.isEmpty)
        #expect(reopened.activeFolder == nil && reopened.project.selectedArea == nil)
        #expect(!reopened.canvas.emptyCanvasView.isHidden)

        let afterReopen = await reopened.reopen()
        try await afterReopen.settleReadings()
        #expect(afterReopen.controller.document.areas.isEmpty && afterReopen.activeFolder == nil)
        // The Git worktree stays intact and can be opened again from the list.
        afterReopen.project.choose(worktree("exportar"))
        #expect(afterReopen.area("exportar") != nil && afterReopen.activeFolder == "/wt/exportar")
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

    enum Interruption: CaseIterable { case esc, folderGone, folderReplaced, branchChanged }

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
        case .folderReplaced: git.replace("/wt/exportar", by: "exportar@2")
        case .branchChanged: git.change("/wt/exportar", to: "outra")
        }
        scene.mouse(.leftMouseUp, 720, 520)
        if what == .esc {
            // The next one is the first the service hears of, and it goes to the project.
            try await scene.open(at: 100, 100)
            #expect(scene.canvas.notice == nil && scene.service.shells.map(\.folder) == [home])
            #expect(scene.controller.document.areas == before.areas && scene.activeFolder == nil)
            return
        }
        // It opened nothing, so what the person saw may be old.
        #expect(await waitUntil { scene.canvas.notice != nil && git.readings == readings + 1 })
        #expect(scene.canvas.notice?.notice == .destinationChanged)
        #expect(scene.canvas.notice?.text.text == "A pasta de destino mudou. Desenhe a área novamente.")
        #expect(scene.canvas.notice?.button?.label.text == "Voltar")
        #expect(scene.service.shells.isEmpty && scene.canvas.frameViews.isEmpty)
        #expect(scene.controller.document.areas == before.areas && scene.activeFolder == nil)
        // What is saved of it can still be reached.
        scene.project.choose(worktree("exportar"))
        #expect(scene.activeFolder == "/wt/exportar")
    }

    @Test(arguments: [false, true])
    func `a drawing that ends before Git answers opens only on the branch it started on`(changes: Bool) async throws {
        let scene = try await scene([], empty: [("exportar", rect(300, 200, 560, 334))]), areas = scene.controller.document.areas
        let looks = git.looks("/wt/exportar"), gate = git.holdLook("/wt/exportar")
        scene.pickTool()
        scene.mouse(.leftMouseDown, 320, 220)
        scene.mouse(.leftMouseDragged, 720, 520)
        try #require(await waitUntil { git.looks("/wt/exportar") == looks + 1 })
        // The saved name is not what the service will check.
        #expect(scene.canvas.preview != nil && scene.canvas.previewBranch == nil)
        scene.mouse(.leftMouseUp, 720, 520)
        if changes { git.change("/wt/exportar", to: "outra") }
        #expect(scene.service.shells.isEmpty)
        gate.signal()
        if changes {
            #expect(await waitUntil { scene.canvas.notice?.notice == .destinationChanged })
            #expect(scene.service.shells.isEmpty && scene.canvas.frameViews.isEmpty)
        } else {
            #expect(await waitUntil { scene.canvas.frameViews.count == 1 })
            #expect(scene.service.shells.map(\.folder) == ["/wt/exportar"] && scene.canvas.notice == nil)
        }
        #expect(scene.controller.document.areas.map(\.id) == areas.map(\.id))
    }

    @Test func `when nobody can tell the branch, the drawing does not show the last one known`() async throws {
        // In Git, with nothing there that tells a branch.
        let disk = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: disk.appending(path: ".git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: disk) }
        let folder = disk.path(percentEncoded: false), lost = Worktree(path: folder, branch: "feat/busca", commit: commit)
        git.report = .repository([main, lost], .complete)
        let scene = try await start()
        scene.project.choose(lost)
        try #require(scene.activeFolder == folder)
        scene.pickTool()
        #expect(scene.canvas.previewBranch == "feat/busca")
        scene.mouse(.leftMouseDown, 320, 300)
        scene.mouse(.leftMouseDragged, 720, 520)
        #expect(scene.canvas.preview != nil && scene.canvas.previewBranch == nil)
        // The look of this stroke ends only after the drawing has its answer.
        let look = try #require(scene.project.strokeBranch)
        _ = await look.value
        #expect(git.looks(folder) >= 1 && scene.canvas.preview != nil && scene.canvas.previewBranch == nil)
        // A reading that still tells the old branch does not bring it back.
        try await scene.read(git.report, git)
        #expect(scene.canvas.previewBranch == nil)
        scene.mouse(.leftMouseUp, 720, 520)
        #expect(await waitUntil { scene.service.shells.map(\.folder) == [folder] })
    }

    /// What was known of the folder of the project is from before the drawing.
    @Test(arguments: [GitState.none, .repository(branch: nil, hasCommits: true, firstCommit: nil)], ["main", nil])
    func `a drawing in the project shows what it found, and not what was known`(known: GitState, found: String?) async throws {
        let git = LocalGit(timeout: .seconds(30)) { _ in found }
        let scene = Scene(service: TestService(
            git: git, inspectFolder: { folder, _ in .ready(path: folder, git: known) }, readWorktrees: { _ in .noRepository }
        ))
        await scene.controller.start()
        scene.pickTool()
        try #require(await waitUntil { scene.canvas.previewBranch == (known == .none ? "Sem Git" : "HEAD destacado") })
        scene.mouse(.leftMouseDown, 100, 100)
        scene.mouse(.leftMouseDragged, 640, 442)
        #expect(scene.canvas.preview != nil)
        #expect(await waitUntil { scene.canvas.previewBranch == found ?? "Sem Git" })
        scene.esc()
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
            [main, Worktree(path: "/wt/exportar", branch: "feat/nova", commit: commit, identity: "exportar@1")], .complete
        )
        // `git switch` in the terminal, which is in the folder of the project.
        git.change(home, to: "outra")
        try #require(await waitUntil { area.titleLabel.accessibleText == "feat/nova" })
        #expect(scene.canvas.enlarged === terminal && area.areaFrame == frame)
        scene.click(scene.canvas.exitButton)
        try #require(scene.canvas.enlarged == nil && terminal.frame == frame)
        #expect(scene.canvas.areaViews.first === area && area.frame == rect(900, 268, 540, 32))
    }

    @Test(arguments: Theme.allCases, [nil, "exportar"] as [String?])
    func `the enlarged terminal has the name of its area above it, where the design has it`(
        theme: Theme, name: String?
    ) async throws {
        let scene = try await scene([(rect(100, 100, 540, 342), name)], active: name)
        let canvas = scene.canvas
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        #expect(canvas.enlargedLabel == nil)
        let terminal = canvas.frameViews[0]
        scene.click(terminal.enlargeButton)
        try #require(canvas.enlarged === terminal)
        let label = try #require(canvas.enlargedLabel), title = label.titleLabel, blue = Tokens.of(theme).blue
        #expect(label.frame.minY == 22.5 && title.frame.minX == 36)
        #expect(label.frame.minX + label.nameEnd == 1098)
        #expect(title.text == (name.map { "feat/" + $0 } ?? "main") && title.font == Fonts.inter(15, weight: 500))
        // In line with the branch on the canvas.
        #expect(abs(label.frame.minY + title.baseline - 39.4) <= 0.5, "\(title.baseline)")
        #expect(title.color == blue.ns)
        let image = try scene.screenshot(pixelsPerPoint: 2)
        #expect(image.has(blue, in: CGRect(x: (label.frame.minX + 12) * 2, y: 25 * 2, width: 18 * 2, height: 18 * 2)))

        // It takes no clicks, and the keyboard stays in the terminal.
        let point = CGPoint(x: label.frame.minX + title.frame.minX + 4, y: 33)
        #expect(terminal.isFocused && canvas.hitTest(canvas.convert(point, to: canvas.superview)) === canvas)
        scene.click(at: point)
        #expect(terminal.isFocused && canvas.enlarged === terminal)
        scene.click(canvas.exitButton)
        #expect(canvas.enlarged == nil && canvas.enlargedLabel == nil && label.superview == nil)
    }

    @Test func `the name above the enlarged terminal follows Git, and is cut in the middle in a narrow window`() async throws {
        let scene = try await scene([(rect(100, 100, 540, 342), "exportar")], active: "exportar")
        let canvas = scene.canvas
        scene.click(canvas.frameViews[0].enlargeButton)
        let label = try #require(canvas.enlargedLabel), title = label.titleLabel
        func exporting(_ branch: String?) -> WorktreeReport {
            .repository([main, Worktree(path: "/wt/exportar", branch: branch, commit: commit, identity: "exportar@1")], .complete)
        }
        let long = "feat/" + String(repeating: "exportar-", count: 20) + "fim"
        try await scene.read(exporting(long), git)
        for (size, end) in [(Metrics.window, 1098), (Metrics.minWindow, 622)] as [(CGSize, CGFloat)] {
            scene.window.setContentSize(size)
            scene.window.layoutIfNeeded()
            #expect(abs(label.frame.minX + label.nameEnd - end) <= 1)
            #expect(!label.frame.intersects(canvas.exitButton.frame))
            #expect(title.text.hasPrefix("feat/") && title.text.contains("…") && title.text.hasSuffix("fim"))
            #expect(title.naturalWidth <= title.frame.width && title.accessibleText == long)
        }
        // Without a branch it warns, as on the canvas.
        try await scene.read(exporting(nil), git)
        #expect(canvas.enlargedLabel === label && title.text == "0a0a0a0   ·   HEAD destacado")
        #expect(title.color == Tokens.of(canvas.theme).warning.ns)
    }

    @Test func `without Git nothing is written above the enlarged terminal`() async throws {
        git.report = .noRepository
        let scene = try await start()
        scene.drawArea()
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        scene.click(scene.canvas.frameViews[0].enlargeButton)
        #expect(scene.canvas.enlarged != nil && scene.canvas.enlargedLabel == nil)
    }

    // MARK: When Git is read

    /// The first project of the app is on the screen before its folder answers.
    @Test(arguments: [true, false])
    func `nothing is asked of Git before the folder of the first project opens, and a choice waits for it`(
        opens: Bool
    ) async throws {
        let looks = Record<String>(), released = Record<Bool>(), asked = Record<String>()
        let first = Workspace(id: Scene.project, folder: Scene.home), other = Workspace(id: UUID(), folder: "/other")
        let service = TestService(
            inspectFolder: { folder, _ in
                looks.add(folder)
                while folder == home, released.all.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
                return .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
            },
            readWorktrees: { folder in
                asked.add(folder)
                return folder == home ? repository("exportar") : .noRepository
            }
        )
        let scene = Scene(service: service, projects: [first, other])
        let starting = Task { await scene.controller.start() }
        try #require(await waitUntil { looks.all.contains(home) })
        scene.pickTool()
        try #require(scene.canvas.isToolActive)
        scene.esc()
        scene.controller.openPanel()
        scene.controller.openWorktreePanel()
        #expect(try #require(scene.canvas.worktreePanel).model.content == .loading)
        scene.project.choose(worktree("exportar"))
        // The service has everything that was sent before this.
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(asked.all.isEmpty && scene.controller.document.areas.isEmpty)

        guard opens else {
            await scene.controller.enter(other.id)
            released.add(true)
            await starting.value
            try await scene.settleReadings()
            #expect(scene.controller.document.id == other.id && asked.all == ["/other"])
            return
        }
        released.add(true)
        await starting.value
        try await scene.settleReadings()
        #expect(asked.all == [home] && scene.activeFolder == "/wt/exportar")
        // Someone who leaves before the request goes out asks nothing.
        scene.project.worktrees.refresh()
        scene.project.worktrees.leave()
        scene.project.worktrees.refresh()
        try await scene.settleReadings()
        #expect(asked.all == [home, home])
    }

    @Test func `it is read only when something asks, and only a complete reading takes an area away`() async throws {
        let scene = try await scene(
            [(rect(100, 100, 300, 200), "timeout")],
            empty: [("exportar", rect(500, 100, 560, 334)), ("busca", rect(1200, 100, 560, 334))], active: "exportar"
        )
        let areas = scene.controller.document.areas, pid = scene.canvas.frameViews[0].state.pid
        var readings = git.readings
        // More than one turn of what looks at the terminals.
        let looks = git.looks(home)
        try #require(await waitUntil { git.looks(home) >= looks + 3 })
        #expect(git.readings == readings)

        for report in [
            WorktreeReport.unreadable, .repository([main], .truncated), .repository([main, worktree("busca")], .complete),
        ] {
            #expect(scene.controller.document.areas == areas && scene.activeFolder == "/wt/exportar")
            git.report = report
            scene.controller.openPanel()
            readings += 1
            try #require(await waitUntil { git.readings == readings })
            try await scene.settleReadings()
            if report == .unreadable {
                guard case .repository(let worktrees, .complete)? = scene.project.worktrees.report else {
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

    @Test func `a switch that comes with another folder reaches the bar and the area, and another repository does not`() async throws {
        let scene = try await scene([(rect(100, 100, 300, 200), nil)]), shell = scene.service.shells[0]
        let footer = scene.canvas.frameViews[0].branch
        func names() -> [String?] { [scene.canvas.worktreeBar.label] + scene.canvas.areaViews.map(\.titleLabel.accessibleText) }
        try #require(await waitUntil { footer.text == "main" })
        #expect(names() == ["main", "main"])
        // `cd src && git switch nova`, between two looks of the service.
        git.report = .repository([Worktree(path: home, branch: "nova", commit: commit, isMain: true, isCurrent: true)], .complete)
        git.change(home + "/src", to: "nova")
        shell.folder = home + "/src"
        #expect(await waitUntil { names() == ["nova", "nova"] && footer.text == "nova" })

        // A repository inside the worktree.
        git.change(home + "/src/lib", to: "outra")
        shell.folder = home + "/src/lib"
        try #require(await waitUntil { footer.text == "outra" })
        try await scene.settleReadings()
        #expect(names() == ["nova", "nova"])
    }

    // MARK: The folder of a worktree

    @Test func `one that Git moved keeps its terminals and its place, and the next one opens in the new folder`() async throws {
        let frame = rect(100, 100, 300, 200)
        let scene = try await scene([(frame, "exportar")], empty: [("busca", rect(500, 100, 560, 334))], active: "exportar")
        let before = scene.controller.document, pid = scene.canvas.frameViews[0].state.pid
        git.change("/novo/exportar", to: "feat/exportar")
        // Another one has the branch now, and it does not take the terminals.
        let moved = Worktree(path: "/novo/exportar", branch: "feat/exportar", commit: commit, identity: "exportar@1")
        let other = Worktree(path: "/wt/outra", branch: "feat/exportar", commit: commit, identity: "outra@1")
        try await scene.read(.repository([main, other, worktree("busca")], .partial), git)
        #expect(scene.controller.document == before)
        try await scene.read(.repository([main, moved, worktree("busca")], .complete), git)
        #expect(scene.controller.document.areas.map(\.id) == before.areas.map(\.id))
        #expect(Set(scene.controller.document.areas.map(\.folder)) == ["/novo/exportar", "/wt/busca"])
        #expect(scene.controller.document.nodes == before.nodes && scene.controller.document.activeArea == before.activeArea)
        #expect(scene.canvas.frameViews.map(\.state.pid) == [pid] && scene.highlighted == ["feat/exportar"])
        #expect(scene.layoutFile.read() == .current(scene.controller.document))

        scene.drawArea(rect(150, 400, 300, 200))
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.service.shells.last?.folder == "/novo/exportar")
    }

    @Test func `another worktree in the same folder gets an area of its own, and only when it is chosen`() async throws {
        let scene = try await scene([(rect(100, 100, 300, 200), "exportar")], active: "exportar")
        let before = scene.controller.document, old = try #require(scene.area("exportar"))
        let new = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: commit, identity: "exportar@2")
        git.replace("/wt/exportar", by: "exportar@2")
        try await scene.read(.repository([main, new], .complete), git)
        #expect(scene.controller.document == before)
        // In the panels, the row is of the new one.
        #expect(scene.project.activeAreaFolder == "" && scene.project.onCanvasAreaFolders.isEmpty)
        scene.drawArea(rect(150, 400, 300, 200))
        #expect(await waitUntil { scene.canvas.notice?.notice == .destinationChanged })
        try await scene.settleReadings()
        #expect(scene.controller.document == before && scene.service.shells.count == 1)

        scene.project.choose(new)
        let areas = scene.controller.document.areas, own = try #require(areas.last)
        #expect(areas.count == 2 && areas.first == old && own.folder == old.folder && own.identity == "exportar@2")
        #expect(scene.controller.document.activeArea == own.id && scene.project.activeAreaFolder == "/wt/exportar")
        #expect(scene.controller.document.nodes == before.nodes)
        let place = scene.canvas.camera.toView(own.frame)
        scene.drawArea(rect(place.minX + 20, place.minY + 100, 300, 200))
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.service.shells.last?.folder == "/wt/exportar")
        #expect(scene.controller.document.nodes.map(\.area) == [old.id, own.id])
        #expect(scene.layoutFile.read() == .current(scene.controller.document))
    }

    /// What is wrong is in the panels. `nil` is one that Git no longer has.
    @Test(arguments: [.missing, .volumeMissing, .denied, .notResponding, nil] as [Worktree.Folder?])
    func `a worktree with a problem loses neither terminals, nor places, nor its name`(folder: Worktree.Folder?) async throws {
        let scene = try await scene([(rect(100, 100, 300, 200), "exportar")], active: "exportar")
        let document = scene.controller.document, pid = scene.canvas.frameViews[0].state.pid
        let label = try #require(scene.canvas.areaViews.first).titleLabel
        try await scene.read(.repository([main] + (folder.map { [worktree("exportar", $0)] } ?? []), .complete), git)
        #expect(scene.project.worktrees.report == git.report)
        #expect(label.text == "feat/exportar" && label.accessibleText == "feat/exportar")
        #expect(scene.controller.document == document && scene.canvas.frameViews.map(\.state.pid) == [pid])
        #expect(scene.canvas.worktreeBar.label == "feat/exportar")

        // The keyboard goes on in the terminal, whatever the folder has.
        scene.key("e")
        #expect(await waitUntil { scene.service.shells[0].typed == "e" })
        try await scene.read(repository("exportar"), git)
        #expect(scene.controller.document == document)
    }

    @Test func `the shell of a worktree out of the project comes back when macOS lets Nexo into its folder again`() async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = "/wt/exportar", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(
            .open(id: id, project: Scene.project, folder: folder, expectedBranch: nil, grid: TerminalFrameView.grid(for: frame.size)),
            as: TerminalState.self
        )
        client.close()
        last.crash()

        let service = git.service(folder: store, firstPID: 2000)
        service.refusedFolders = [folder]
        git.setDenied([folder])
        git.report = .repository([main, worktree("exportar", .denied)], .complete)
        let area = CanvasArea(folder: folder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        let scene = Scene(service: service)
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame, area: area.id)], areas: [area]
        ))
        await scene.controller.start()
        try #require(await waitUntil { scene.canvas.dialog?.title.text == "Sem acesso à pasta" })
        scene.esc()
        try await scene.settleReadings()
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.shellFailed] && service.shells.isEmpty)

        // The folder of the project never had a problem, so only the list tells.
        git.setDenied([])
        service.refusedFolders = []
        git.report = repository("exportar")
        scene.controller.openPanel()
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(service.shells.map(\.folder) == [folder] && scene.controller.document.nodes.map(\.area) == [area.id])
        #expect(scene.canvas.dialog == nil && scene.canvas.notice == nil)
    }

    @Test(arguments: [false, true])
    func `a terminal whose folder has another worktree waits for its own, or for the person to choose`(isChosen: Bool) async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = "/wt/exportar", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil,
            worktree: WorktreeClaim(project: home, identity: "exportar@1"), grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.replace(folder, by: "exportar@2")
        let other = Worktree(path: folder, branch: "feat/exportar", commit: commit, identity: "exportar@2")
        git.report = .repository([main, other], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let area = CanvasArea(folder: folder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame, area: area.id)], areas: [area]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.shells.isEmpty)
        #expect(scene.controller.document.nodes.map(\.area) == [area.id] && scene.canvas.dialog == nil)
        let notice = try await scene.notice("A pasta exportar não foi encontrada.")
        #expect(notice.button?.label.text == "Localizar")

        if isChosen {
            scene.picker.answers = [folder]
            scene.click(try #require(notice.button))
        } else {
            git.replace(folder, by: "exportar@1")
            scene.controller.openPanel()
        }
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] && scene.canvas.notice == nil })
        #expect(service.shells.map(\.folder) == [folder])
    }

    @Test func `the worktrees panel reopens a returned worktree, refuses another in its place, and does not keep asking`() async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = "/wt/exportar", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil,
            worktree: WorktreeClaim(project: home, identity: "exportar@1"), grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.replace(folder, by: "exportar@2")
        let other = Worktree(path: folder, branch: "feat/exportar", commit: commit, identity: "exportar@2")
        git.report = .repository([main, other], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let area = CanvasArea(folder: folder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame, area: area.id)], areas: [area]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil {
            git.checkedFolders.count(where: { $0 == folder }) >= 4 && !scene.controller.connection.isReopening
        })
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.shells.isEmpty)

        // While another worktree is in the folder, opening the worktrees panel sends a bounded refusal and stops asking.
        let checksBefore = git.worktreeChecks
        #expect(scene.controller.openWorktreePanel())
        try await scene.settleReadings()
        try #require(await waitUntil { git.worktreeChecks > checksBefore && !scene.controller.connection.isReopening })
        let settledChecks = git.worktreeChecks, settledReadings = git.readings
        #expect(settledChecks - checksBefore <= 2)
        #expect(await !waitUntil(.milliseconds(200)) {
            git.worktreeChecks != settledChecks || git.readings != settledReadings
        })
        #expect(scene.canvas.worktreePanel != nil)
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.shells.isEmpty)
        scene.esc()

        // When the original worktree returns to the folder, opening the worktrees panel brings its shell back.
        git.replace(folder, by: "exportar@1")
        git.report = repository("exportar")
        #expect(scene.controller.openWorktreePanel())
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] && scene.canvas.notice == nil })
        #expect(service.shells.map(\.folder) == [folder])
    }

    @MainActor
    private final class HeldPicker: FolderPicker {
        private var waiting: CheckedContinuation<String?, Never>?
        private(set) var isOpen = false
        func pick(message: String, prompt: String) async -> String? {
            isOpen = true
            return await withCheckedContinuation { waiting = $0 }
        }
        func finish(with answer: String?) {
            isOpen = false
            waiting?.resume(returning: answer)
            waiting = nil
        }
    }

    @Test func `a deferred worktree recovery resumes after cancelling the folder picker`() async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = "/wt/exportar", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil,
            worktree: WorktreeClaim(project: home, identity: "exportar@1"), grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.replace(folder, by: "exportar@2")
        git.report = .repository([main, Worktree(path: folder, branch: "feat/exportar", commit: commit, identity: "exportar@2")], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let picker = HeldPicker()
        scene.controller.environment.folderPicker = picker
        let area = CanvasArea(folder: folder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame, area: area.id)], areas: [area]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil {
            git.checkedFolders.count(where: { $0 == folder }) >= 4 && !scene.controller.connection.isReopening
        })

        // While the folder picker is open, a fresh worktree reading queues recovery instead of dropping it.
        let locating = Task { await scene.project.locate(folder) }
        try #require(await waitUntil { picker.isOpen })
        git.replace(folder, by: "exportar@1")
        try await scene.read(repository("exportar"), git)
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.shells.isEmpty)

        picker.finish(with: nil)
        await locating.value
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] && scene.canvas.notice == nil })
        #expect(service.shells.map(\.folder) == [folder])
    }

    @Test func `giving up on the folder picker opens the shell when its worktree is back, and in no other`() async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = "/wt/exportar", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil,
            worktree: WorktreeClaim(project: home, identity: "exportar@1"), grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.remove(folder)
        git.report = .repository([main, worktree("exportar", .missing)], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let picker = HeldPicker()
        scene.controller.environment.folderPicker = picker
        let area = CanvasArea(folder: folder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame, area: area.id)], areas: [area]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        #expect(scene.canvas.notice?.text.text == "A pasta exportar não foi encontrada.")

        // Nothing tells the window of what happens on the disk while the person looks for the folder.
        func giveUp(after change: () -> Void) async throws {
            let button = try #require(scene.canvas.notice?.button), readings = git.readings
            scene.click(button)
            try #require(await waitUntil { picker.isOpen })
            change()
            try #require(git.readings == readings)
            picker.finish(with: nil)
            try #require(await waitUntil { git.readings > readings && !scene.controller.connection.isReopening })
            try await scene.settleReadings()
        }
        try await giveUp {
            git.putBack(folder)
            git.replace(folder, by: "exportar@2")
            git.report = .repository(
                [main, Worktree(path: folder, branch: "feat/exportar", commit: commit, identity: "exportar@2")], .complete
            )
        }
        // The new reading may have asked for another try.
        #expect(await waitUntil { !scene.controller.connection.isReopening })
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.shells.isEmpty)
        #expect(scene.canvas.notice?.text.text == "A pasta exportar não foi encontrada.")

        try await giveUp {
            git.replace(folder, by: "exportar@1")
            git.report = repository("exportar")
        }
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] && scene.canvas.notice == nil })
        #expect(service.shells.map(\.folder) == [folder])
    }

    enum Meanwhile: CaseIterable {
        /// Another folder is being shown, or was: given up on again, by the folder or by the project, or found.
        case anotherFolder, givenUpAgain, projectGivenUp, chosen
        case anotherProject
    }

    @Test(arguments: Meanwhile.allCases)
    func `a late answer about the project opens nothing after another folder was shown or out of view`(
        meanwhile: Meanwhile
    ) async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = home + "/api", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil, worktree: nil,
            grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.remove(folder)
        git.remove("/wt/gone")
        // Or a reading of the worktrees would open the shell by itself.
        git.report = .noRepository
        let service = git.service(folder: store, firstPID: 2000), other = Workspace(id: UUID(), folder: "/wt/busca")
        let scene = Scene(service: service, projects: [Workspace(id: Scene.project, folder: home), other])
        let picker = HeldPicker()
        scene.controller.environment.folderPicker = picker
        try scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame)]))
        await scene.controller.start()
        try await scene.settleReadings()
        #expect(scene.canvas.notice?.text.text == "A pasta api não foi encontrada.")

        scene.click(try #require(scene.canvas.notice?.button))
        try #require(await waitUntil { picker.isOpen })
        git.putBack(folder)
        git.slowFolder = home
        picker.finish(with: nil)
        try #require(await waitUntil { git.startedInspections > 0 })
        let late = git.startedInspections
        var locating: Task<Void, Never>?
        func locate(_ work: @escaping @MainActor () async -> Void) async throws {
            locating = Task { await work() }
            try #require(await waitUntil { picker.isOpen })
        }
        switch meanwhile {
        case .anotherFolder:
            try await locate { await scene.project.locate("/wt/exportar") }
        case .givenUpAgain, .projectGivenUp:
            try await locate {
                guard meanwhile == .givenUpAgain else { return await scene.controller.locate(Scene.project) }
                await scene.project.locate(folder)
            }
            picker.finish(with: nil)
            try #require(await waitUntil { git.startedInspections > late })
        case .chosen:
            // Nothing opens there, and the terminal goes on waiting.
            try await locate { await scene.project.locate(folder) }
            picker.finish(with: "/wt/gone")
            await locating?.value
        case .anotherProject:
            await scene.controller.enter(other.id)
            try #require(scene.controller.document.id == other.id)
        }
        git.answerInspections(late)
        #expect(await !waitUntil(.seconds(1)) { !service.shells.isEmpty })

        git.slowFolder = nil
        switch meanwhile {
        case .anotherFolder: picker.finish(with: nil)
        case .givenUpAgain, .projectGivenUp: break
        case .chosen:
            #expect(await !waitUntil(.seconds(1)) { !service.shells.isEmpty })
            #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing])
            return
        case .anotherProject: await scene.controller.enter(Scene.project)
        }
        await locating?.value
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(service.shells.map(\.folder) == [folder])
    }

    @Test func `a late answer about the project opens no shell by itself after the folder picker, and another is asked for`() async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = home + "/api", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil, worktree: nil,
            grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.remove(folder)
        git.report = .noRepository
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service), picker = HeldPicker()
        scene.controller.environment.folderPicker = picker
        try scene.layoutFile.write(CanvasDocument(id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame)]))
        await scene.controller.start()
        try await scene.settleReadings()
        #expect(scene.canvas.notice?.text.text == "A pasta api não foi encontrada.")

        git.putBack(folder)
        git.slowFolder = home
        try await scene.read(repository(), git)
        try #require(await waitUntil { git.startedInspections > 0 })
        // It is about another folder, and closes before the answer comes.
        let locating = Task { await scene.project.locate("/wt/exportar") }
        try #require(await waitUntil { picker.isOpen })
        let late = git.startedInspections
        picker.finish(with: nil)
        await locating.value
        git.answerInspections(late)
        #expect(await waitUntil { git.startedInspections > late })
        #expect(scene.canvas.frameViews.map(\.state.situation) == [.folderMissing] && service.shells.isEmpty)

        git.slowFolder = nil
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(service.shells.map(\.folder) == [folder])
    }

    @Test func `opening the folder picker in the same turn as a worktree reading defers the automatic batch`() async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = "/wt/exportar", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil,
            worktree: WorktreeClaim(project: home, identity: "exportar@1"), grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.replace(folder, by: "exportar@2")
        git.report = .repository([main, Worktree(path: folder, branch: "feat/exportar", commit: commit, identity: "exportar@2")], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let picker = HeldPicker()
        scene.controller.environment.folderPicker = picker
        let area = CanvasArea(folder: folder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame, area: area.id)], areas: [area]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil {
            git.checkedFolders.count(where: { $0 == folder }) >= 4 && !scene.controller.connection.isReopening
        })

        // Queue `missingReopen` and enter `locate` in the same MainActor turn before the Task starts.
        git.replace(folder, by: "exportar@1")
        let before = git.checkedFolders.count
        let observer = Task<Bool, Never> {
            let isOpen = await waitUntil { picker.isOpen }
            guard isOpen else { return false }
            let quiet = await !waitUntil(.milliseconds(150)) {
                git.checkedFolders.dropFirst(before).contains(folder)
            }
            picker.finish(with: nil)
            return quiet
        }
        scene.project.worktrees.onAnswer?(repository("exportar"))
        await scene.project.locate(folder)
        #expect(await observer.value)
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] && scene.canvas.notice == nil })
        #expect(service.shells.map(\.folder) == [folder])
    }

    @Test func `cancelling the folder picker after interrupting an automatic batch resumes the remaining shells`() async throws {
        let store = TestFolder.new(), firstID = TerminalID(), secondID = TerminalID()
        let firstFolder = "/wt/exportar", secondFolder = "/wt/busca"
        let firstFrame = rect(100, 100, 540, 342), secondFrame = rect(680, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        for (id, folder, identity, frame) in [
            (firstID, firstFolder, "exportar@1", firstFrame),
            (secondID, secondFolder, "busca@1", secondFrame),
        ] {
            _ = try await client.request(.open(
                id: id, project: Scene.project, folder: folder, expectedBranch: nil,
                worktree: WorktreeClaim(project: home, identity: identity), grid: TerminalFrameView.grid(for: frame.size)
            ), as: TerminalState.self)
        }
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.replace(firstFolder, by: "exportar@2")
        git.replace(secondFolder, by: "busca@2")
        git.report = .repository([
            main,
            Worktree(path: firstFolder, branch: "feat/exportar", commit: commit, identity: "exportar@2"),
            Worktree(path: secondFolder, branch: "feat/busca", commit: commit, identity: "busca@2"),
        ], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let picker = HeldPicker()
        scene.controller.environment.folderPicker = picker
        let firstArea = CanvasArea(folder: firstFolder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        let secondArea = CanvasArea(folder: secondFolder, branch: "feat/busca", identity: "busca@1", frame: rect(600, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project,
            nodes: [
                CanvasNode(terminal: firstID.value, frame: firstFrame, area: firstArea.id),
                CanvasNode(terminal: secondID.value, frame: secondFrame, area: secondArea.id),
            ],
            areas: [firstArea, secondArea]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil {
            git.checkedFolders.count(where: { $0 == firstFolder }) >= 4
                && git.checkedFolders.count(where: { $0 == secondFolder }) >= 4
                && !scene.controller.connection.isReopening
        })

        // Both worktrees return; open the folder picker while the first request is in flight so the batch is interrupted.
        git.replace(firstFolder, by: "exportar@1")
        git.replace(secondFolder, by: "busca@1")
        git.holdChecks(of: firstFolder)
        let before = git.checkedFolders.count
        try await scene.read(repository("exportar", "busca"), git)
        try #require(await waitUntil {
            git.checkedFolders.dropFirst(before).contains(firstFolder) && scene.controller.connection.isReopening
        })
        let readingsBeforeCancel = git.readings

        let locating = Task { await scene.project.locate(firstFolder) }
        try #require(await waitUntil { picker.isOpen })
        git.releaseChecks(of: firstFolder)
        try #require(await waitUntil {
            scene.canvas.frameView(firstID)?.state.situation == .live && !scene.controller.connection.isReopening
        })
        #expect(scene.canvas.frameView(secondID)?.state.situation == .folderMissing)
        #expect(!git.checkedFolders.dropFirst(before).contains(secondFolder))

        // Cancelling the picker resumes the remaining shell without another worktree reading.
        picker.finish(with: nil)
        await locating.value
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live, .live] })
        #expect(service.shells.map(\.folder) == [firstFolder, secondFolder])
        #expect(git.readings == readingsBeforeCancel)
    }

    @Test func `cancelling an automatic reopen stops remaining requests, and explicit reopen takes priority over it`() async throws {
        let store = TestFolder.new(), firstID = TerminalID(), secondID = TerminalID()
        let firstFolder = "/wt/exportar", secondFolder = "/wt/busca", chosenFolder = "/wt/timeout"
        let firstFrame = rect(100, 100, 540, 342), secondFrame = rect(680, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        for (id, folder, identity, frame) in [
            (firstID, firstFolder, "exportar@1", firstFrame),
            (secondID, secondFolder, "busca@1", secondFrame),
        ] {
            _ = try await client.request(.open(
                id: id, project: Scene.project, folder: folder, expectedBranch: nil,
                worktree: WorktreeClaim(project: home, identity: identity), grid: TerminalFrameView.grid(for: frame.size)
            ), as: TerminalState.self)
        }
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.replace(firstFolder, by: "exportar@2")
        git.replace(secondFolder, by: "busca@2")
        git.report = .repository([
            main,
            Worktree(path: firstFolder, branch: "feat/exportar", commit: commit, identity: "exportar@2"),
            Worktree(path: secondFolder, branch: "feat/busca", commit: commit, identity: "busca@2"),
        ], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let firstArea = CanvasArea(folder: firstFolder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        let secondArea = CanvasArea(folder: secondFolder, branch: "feat/busca", identity: "busca@1", frame: rect(600, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project,
            nodes: [
                CanvasNode(terminal: firstID.value, frame: firstFrame, area: firstArea.id),
                CanvasNode(terminal: secondID.value, frame: secondFrame, area: secondArea.id),
            ],
            areas: [firstArea, secondArea]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil {
            git.checkedFolders.count(where: { $0 == firstFolder }) >= 4
                && git.checkedFolders.count(where: { $0 == secondFolder }) >= 4
                && !scene.controller.connection.isReopening
        })
        let connection = scene.controller.connection

        // A batch where the service refuses every shell still completes with a bounded number of checks.
        let beforeRefused = git.worktreeChecks
        #expect(await connection.reopenAutomatically([(firstID, firstFolder), (secondID, secondFolder)]) == .completed)
        #expect(git.worktreeChecks - beforeRefused == 4 && service.shells.isEmpty)

        // Cancelling mid-batch lets the in-flight request finish, skips the rest, reports interrupted, and clears isReopening.
        git.holdChecks(of: firstFolder)
        let beforeCancel = git.checkedFolders.count
        let cancelled = Task { await connection.reopenAutomatically([(firstID, firstFolder), (secondID, secondFolder)]) }
        try #require(await waitUntil {
            git.checkedFolders.dropFirst(beforeCancel).contains(firstFolder) && connection.isReopening
        })
        cancelled.cancel()
        git.releaseChecks(of: firstFolder)
        #expect(await cancelled.value == .interrupted)
        #expect(!connection.isReopening)
        let afterCancel = git.checkedFolders.dropFirst(beforeCancel)
        #expect(afterCancel.contains(firstFolder) && !afterCancel.contains(secondFolder))

        // An explicit choice cancels the rest of an automatic batch, waits for the in-flight one, and respects a shell that
        // already came back in its old folder.
        git.replace(firstFolder, by: "exportar@1")
        git.holdChecks(of: firstFolder)
        let beforeExplicit = git.checkedFolders.count
        let automatic = Task { await connection.reopenAutomatically([(firstID, firstFolder), (secondID, secondFolder)]) }
        try #require(await waitUntil {
            git.checkedFolders.dropFirst(beforeExplicit).contains(firstFolder) && connection.isReopening
        })
        let explicit = Task {
            await connection.reopen([(firstID, chosenFolder), (secondID, chosenFolder)], chosen: chosenFolder)
        }
        // Explicit waits for the in-flight automatic request before sending anything of its own.
        #expect(await !waitUntil(.milliseconds(100)) {
            git.checkedFolders.dropFirst(beforeExplicit).contains(chosenFolder)
        })
        git.releaseChecks(of: firstFolder)
        #expect(await automatic.value == .interrupted)
        await explicit.value
        #expect(!connection.isReopening)
        #expect(!git.checkedFolders.dropFirst(beforeExplicit).contains(secondFolder))
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live, .live] })
        #expect(service.shells.map(\.folder) == [firstFolder, chosenFolder])
        #expect(scene.canvas.frameView(firstID)?.state.folder == firstFolder)
        #expect(scene.canvas.frameView(secondID)?.state.folder == chosenFolder)
    }

    @Test func `concurrent list and reopen requests open at most one shell`() async throws {
        let store = TestFolder.new(), id = TerminalID(), folder = "/wt/exportar", frame = rect(100, 100, 540, 342)
        defer { try? FileManager.default.removeItem(at: store) }
        let last = git.service(folder: store), client = NexoClient(channel: try last.connect()) { _ in }
        _ = try await client.request(.open(
            id: id, project: Scene.project, folder: folder, expectedBranch: nil,
            worktree: WorktreeClaim(project: home, identity: "exportar@1"), grid: TerminalFrameView.grid(for: frame.size)
        ), as: TerminalState.self)
        try #require(try await client.request(.quit(confirmed: [], saving: true), as: QuitResult.self) == .ended)
        last.crash()

        git.replace(folder, by: "exportar@2")
        git.report = .repository([main, Worktree(path: folder, branch: "feat/exportar", commit: commit, identity: "exportar@2")], .complete)
        let service = git.service(folder: store, firstPID: 2000), scene = Scene(service: service)
        let area = CanvasArea(folder: folder, branch: "feat/exportar", identity: "exportar@1", frame: rect(0, 0, 560, 334))
        try scene.layoutFile.write(CanvasDocument(
            id: Scene.project, nodes: [CanvasNode(terminal: id.value, frame: frame, area: area.id)], areas: [area]
        ))
        await scene.controller.start()
        try await scene.settleReadings()
        try #require(await waitUntil {
            git.checkedFolders.count(where: { $0 == folder }) >= 4 && !scene.controller.connection.isReopening
        })

        git.replace(folder, by: "exportar@1")
        git.holdChecks(of: folder)
        let clientNow = try #require(scene.controller.connection.client)
        let before = git.worktreeChecks
        let listing = Task { _ = try? await clientNow.request(.list, as: Session.self) }
        let reopening = Task { _ = try? await clientNow.request(.reopen(id, folder: folder, isChosen: false), as: TerminalState.self) }
        try #require(await waitUntil { git.worktreeChecks >= before + 2 })
        git.releaseChecks(of: folder)
        await listing.value
        await reopening.value
        #expect(await waitUntil { scene.canvas.frameViews.map(\.state.situation) == [.live] })
        #expect(service.shells.map(\.folder) == [folder])
    }

    @Test func `the label of a worktree without a branch warns of it, also in the active area`() async throws {
        let scene = try await scene([(rect(100, 100, 300, 200), nil), (rect(500, 100, 300, 200), "exportar")])
        let tokens = Tokens.of(scene.canvas.theme), warned = "0a0a0a0   ·   HEAD destacado"
        let labels = scene.canvas.areaViews.map(\.titleLabel)
        #expect(labels.map(\.text) == ["main", "feat/exportar"])
        #expect(labels.map(\.color) == [tokens.blue.ns, tokens.secondary.ns])

        let review = Worktree(path: "/wt/exportar", branch: nil, commit: commit, identity: "exportar@1")
        try await scene.read(.repository([main, review], .complete), git)
        #expect(labels.map(\.text) == ["main", warned] && labels.map(\.accessibleText) == ["main", warned])
        #expect(labels.map(\.color) == [tokens.blue.ns, tokens.warning.ns])
        scene.project.choose(review)
        #expect(scene.highlighted == [warned] && labels.map(\.color) == [tokens.secondary.ns, tokens.warning.ns])

        let project = Worktree(path: home, branch: nil, commit: commit, isMain: true, isCurrent: true)
        try await scene.read(.repository([project, worktree("exportar")], .complete), git)
        #expect(labels.map(\.text) == [warned, "feat/exportar"])
        #expect(labels.map(\.color) == [tokens.warning.ns, tokens.blue.ns])
    }

    @Test func `an answer from before the project left the screen changes nothing after it is back`() async throws {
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
        git.holdsReadings = true
        git.report = .repository([main], .complete)
        scene.project.worktrees.refresh()
        try #require(await waitUntil { git.readings == readings + 1 })
        git.holdsReadings = false
        git.report = good
        let project = scene.project
        await scene.controller.enter(second.id)
        try await scene.settleReadings()
        #expect(scene.controller.document.id == second.id && scene.controller.document.areas.isEmpty)
        #expect(!project.worktrees.isReading)

        await scene.controller.enter(first.id)
        // The one of this visit does not wait for the old one.
        try await scene.settleReadings()
        #expect(scene.project === project && project.worktrees.report == good && scene.controller.document.areas == areas)
        git.releaseReadings()
        // By the end of these, the old answer is here too. A new one would not bring the area back.
        for _ in 0..<3 { try await scene.read(good, git) }
        #expect(project.worktrees.report == good)
        #expect(scene.controller.document.areas == areas && scene.activeFolder == "/wt/exportar")
    }
}
