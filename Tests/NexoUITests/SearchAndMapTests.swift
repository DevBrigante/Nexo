import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import NexoTestSupport
import Testing

private let sampleCommit = "aef1b28" + String(repeating: "0", count: 33)
private let projectFolder = "/private/tmp"

private final class MapSearchGit: @unchecked Sendable {
    private let lock = NSLock()
    private var _reports: [String: WorktreeReport] = [:]

    func set(_ report: WorktreeReport, for folder: String) {
        lock.withLock { _reports[folder] = report }
    }

    func service() -> TestService {
        TestService(
            inspectFolder: { [self] folder, _ in
                switch lock.withLock({ _reports[folder] }) {
                case .noRepository:
                    return .ready(path: folder, git: .none)
                case .unreadable:
                    return .ready(path: folder, git: .unreadable)
                case .repository(let items, _):
                    let branch = items.first { $0.isCurrent }?.branch
                    return .ready(path: folder, git: .repository(branch: branch, hasCommits: true, firstCommit: nil))
                case nil:
                    return .ready(path: folder, git: .repository(branch: "main", hasCommits: true, firstCommit: nil))
                }
            },
            readWorktrees: { [self] folder in
                lock.withLock { _reports[folder] ?? .noRepository }
            }
        )
    }
}

/// Stands between the window and the service so a test can hold a `.close` request until search is open.
private actor CloseRelay {
    private var isHolding = false
    private(set) var held: [Frame] = []
    private var far: Channel?

    var hasHeld: Bool { !held.isEmpty }
    func hold() { isHolding = true }
    func release() {
        isHolding = false
        let queued = held
        held = []
        for frame in queued { far?.send(frame) }
    }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        self.far = far
        Task {
            while let frame = try? await near.next() {
                if isHolding, frame.kind == .control, case .close? = try? Message.readCall(frame.body).request {
                    held.append(frame)
                } else {
                    far.send(frame)
                }
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }
}

/// Stands between the window and the service so a test can hold a `.createWorktree` request and fail it while the Create menu
/// covers the canvas over an open map.
private actor CreateWorktreeRelay {
    private var held: (n: Int, channel: Channel)?

    var hasHeld: Bool { held != nil }

    func failCreate() throws {
        let pending = try #require(held)
        held = nil
        send(WorktreeOutcome.failed(.tooSlow, leavesWorktree: false), pending.n, pending.channel)
    }

    func connect(to service: TestService) throws -> Channel {
        let (windowSide, near) = try TestService.pair()
        let far = try service.connect()
        Task {
            while let frame = try? await near.next() {
                if frame.kind == .control, let call = try? Message.readCall(frame.body) {
                    switch call.request {
                    case .checkWorktree:
                        send(WorktreeCheck(problem: nil), call.n, near)
                        continue
                    case .branches:
                        send(
                            BranchReport.branches(
                                [Branch(name: "main", isInUse: true, worktree: projectFolder)], isTruncated: false
                            ),
                            call.n, near
                        )
                        continue
                    case .createWorktree:
                        held = (call.n, near)
                        continue
                    default:
                        break
                    }
                }
                far.send(frame)
            }
            far.close()
        }
        Task {
            while let frame = try? await far.next() { near.send(frame) }
            near.close()
        }
        return windowSide
    }

    private func send(_ answer: some Encodable, _ n: Int, _ channel: Channel) {
        if let frame = try? Message.encode(Result<_, NexoError>.success(answer), n: n) { channel.send(frame) }
    }
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    func settleWorktrees() async throws { try #require(await waitUntil { !self.project.worktrees.isReading }) }
    func downArrow() { key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125) }
    func upArrow() { key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126) }
    func pressReturn() { key("\r", code: 36) }

    /// Opens a terminal inside an exact canvas-view rectangle.
    @discardableResult
    func open(in rect: CGRect) async throws -> TerminalFrameView {
        let before = canvas.frameViews.count
        drawArea(rect, pickingTool: true)
        try #require(await waitUntil { self.canvas.frameViews.count == before + 1 })
        let frameView = try #require(canvas.frameViews.last)
        service.shells.last?.emit("%")
        try #require(await waitUntil { frameView.text.hasPrefix("%") })
        return frameView
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct SearchAndMapTests {
    // MARK: Search

    @Test func `search finds worktrees, terminals and projects with branch context and navigates cleanly`() async throws {
        let git = MapSearchGit()
        let app = Workspace(id: Scene.project, folder: projectFolder)
        let other = Workspace(id: UUID(), folder: "/other/pagamentos")
        let worktrees = [
            Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true),
            Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit),
            Worktree(path: "/wt/timeout", branch: "fix/timeout", commit: sampleCommit),
        ]
        git.set(.repository(worktrees, .complete), for: projectFolder)
        git.set(
            .repository([Worktree(path: other.folder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)], .complete),
            for: other.folder
        )

        let scene = Scene(service: git.service(), projects: [app, other])
        await scene.controller.start()
        try await scene.settleWorktrees()

        // Open a terminal on main and another inside feat/filtros (to the right of main).
        let mainTerm = try await scene.open(at: 100, 100)
        scene.project.choose(worktrees[1])
        try #require(scene.project.activeAreaFolder == "/wt/filtros")
        let filtrosArea = try #require(scene.controller.document.areas.first { $0.folder == "/wt/filtros" })
        let filtrosShown = scene.canvas.shown(filtrosArea.frame)
        let filtrosTerm = try await scene.open(
            in: CGRect(x: filtrosShown.minX + 20, y: filtrosShown.minY + 20, width: 320, height: 220)
        )
        scene.service.shells[1].inForeground = .program(name: "codex", agent: .codex)
        scene.service.shells[1].emit("ok")
        try #require(await waitUntil { filtrosTerm.state.agent == .codex })

        // Return to main and pan far enough left so filtrosTerm is completely off-screen before opening it from search.
        scene.project.choose(worktrees[0])
        scene.scroll(1200, 0)
        try #require(mainTerm.isFocused && scene.project.activeAreaFolder == nil)
        try #require(!scene.canvas.camera.shows(filtrosTerm.frame, in: scene.canvas.desk))
        let cameraBeforeSearch = scene.canvas.camera

        // Click the magnifying glass in the rail to open search.
        scene.click(scene.canvas.searchButton)
        let panel = try #require(scene.canvas.searchPanel)
        #expect(panel.model.headerTitle == "Buscar em tmp")
        #expect(!panel.model.isSearching)
        // Blank search shows recent items from existing data (terminals in z-order + other projects).
        #expect(panel.model.recentItems.map(\.target).contains(.terminal(mainTerm.id.value)))
        #expect(panel.model.recentItems.map(\.target).contains(.project(other.id)))
        #expect(scene.canvas.camera == cameraBeforeSearch)

        // Searching "filtros" finds the worktree first, then Codex in feat/filtros, without moving the camera.
        panel.model.query = "filtros"
        #expect(scene.canvas.camera == cameraBeforeSearch)
        let results = panel.model.results
        #expect(results.map(\.target) == [.worktree(CanvasController.worktreeKey(worktrees[1])), .terminal(filtrosTerm.id.value)])
        #expect(results[0].subtitle == "Worktree  ·  1 terminal")
        #expect(results[1].title == "Codex")
        #expect(results[1].subtitleLeading == "feat/filtros")

        // Arrow down selects Codex and announces it; Return opens it and brings the whole terminal into view.
        scene.downArrow()
        #expect(panel.model.selectedTarget == .terminal(filtrosTerm.id.value))
        #expect(scene.announcements.last?.contains("Codex") == true)
        #expect(scene.announcements.last?.contains("feat/filtros") == true)
        scene.pressReturn()
        #expect(scene.canvas.searchPanel == nil)
        #expect(filtrosTerm.isFocused)
        #expect(scene.project.activeAreaFolder == "/wt/filtros")
        #expect(scene.canvas.camera != cameraBeforeSearch)
        #expect(scene.canvas.desk.contains(scene.shownFrame(filtrosTerm)))

        // Searching a worktree that is not on canvas yet creates and focuses its area on Return.
        scene.click(scene.canvas.searchButton)
        let panel2 = try #require(scene.canvas.searchPanel)
        panel2.model.query = "timeout"
        #expect(panel2.model.results.map(\.target) == [.worktree(CanvasController.worktreeKey(worktrees[2]))])
        scene.pressReturn()
        #expect(scene.canvas.searchPanel == nil)
        #expect(scene.project.activeAreaFolder == "/wt/timeout")
        #expect(scene.controller.document.areas.map(\.folder).contains("/wt/timeout"))

        // Searching another project switches to it via WorkspaceController.enter(_:).
        scene.click(scene.canvas.searchButton)
        let panel3 = try #require(scene.canvas.searchPanel)
        panel3.model.query = "pagamentos"
        #expect(panel3.model.results.map(\.target) == [.project(other.id)])
        #expect(panel3.model.results[0].subtitleLeading == "Projeto")
        scene.pressReturn()
        try #require(await waitUntil { scene.canvas.workspaceStrip.openTab?.name.text == "pagamentos" })
    }

    @Test func `Return reveals the original file in Finder and Esc cancels a pending file search`() async throws {
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appending(path: "-show\u{202E}me\n.command")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
        try #require(chmod(script.path, 0o700) == 0)
        let git = MapSearchGit()
        git.set(.noRepository, for: folder.path)
        let scene = Scene(service: git.service(), home: folder.path)
        await scene.controller.start()
        try await scene.settleWorktrees()
        let camera = scene.canvas.camera
        try #require(scene.controller.openSearchPanel())
        let panel = try #require(scene.canvas.searchPanel)
        panel.model.query = "showme"
        try #require(await waitUntil { !panel.model.isLoadingFiles })
        let file = try #require(panel.model.results.first)
        #expect(file.title == "-showme.command" && file.subtitleTrailing == "-showme.command")
        #expect(panel.model.confirmTitle == "Mostrar no Finder")
        scene.pressReturn()
        try #require(await waitUntil { scene.canvas.searchPanel == nil })
        #expect(scene.revealedFiles == [script.path])
        #expect(scene.canvas.camera == camera && scene.service.shells.isEmpty)

        try #require(scene.controller.openSearchPanel())
        let next = try #require(scene.canvas.searchPanel)
        #expect(next.model.query.isEmpty && next.model.recentItems.isEmpty)
        next.model.query = "showme"
        try #require(next.model.isLoadingFiles)
        scene.esc()
        #expect(scene.canvas.searchPanel == nil && !next.model.isLoadingFiles)
    }

    @Test func `search handles accents, Unicode forms, clean names, no results and clear button`() async throws {
        let git = MapSearchGit()
        let hostileBranch = "feat/relato\u{0301}rio\u{07}\u{1B}[31m-ac\u{0327}a\u{0303}o"
        let hostileWorktree = Worktree(path: "/wt/rel", branch: hostileBranch, commit: sampleCommit)
        git.set(.repository([
            Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true),
            hostileWorktree,
        ], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()

        scene.click(scene.canvas.searchButton)
        let panel = try #require(scene.canvas.searchPanel)

        // Precomposed query matches decomposed branch name and strips control characters.
        panel.model.query = "RELATÓRIO AÇÃO"
        let match = try #require(panel.model.results.first)
        #expect(match.target == .worktree(CanvasController.worktreeKey(hostileWorktree)))
        #expect(!match.title.unicodeScalars.contains { $0.properties.generalCategory == .control })

        // Unmatched query enters no-results state and clearSearch returns to blank state.
        panel.model.query = "reembolso"
        #expect(panel.model.isSearching && panel.model.results.isEmpty)
        #expect(panel.model.noResultsTitle == "Nenhum resultado para “reembolso”")
        panel.model.clearSearch()
        #expect(!panel.model.isSearching && panel.model.query.isEmpty)
    }

    @Test func `Esc, X and click outside close search preserving camera, focus and active area, and keys stay isolated`() async throws {
        let git = MapSearchGit()
        let wt = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        git.set(.repository([
            Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true),
            wt,
        ], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        let terminal = try await scene.open(at: 100, 120)
        try #require(terminal.isFocused)
        scene.scroll(40, 20)
        let savedCamera = scene.canvas.camera
        let savedArea = scene.project.activeAreaFolder

        // Typing in the terminal never opens search.
        scene.key("k", .command)
        scene.key("f", .command)
        #expect(scene.canvas.searchPanel == nil)

        // Open search, type immediately and navigate arrows, press Esc -> query captured, nothing typed in shell, focus returns.
        scene.click(scene.canvas.searchButton)
        let p1 = try #require(scene.canvas.searchPanel)
        scene.key("x")
        #expect(p1.model.query == "x")
        p1.model.query = "filtros"
        scene.downArrow()
        scene.esc()
        #expect(scene.canvas.searchPanel == nil)
        #expect(scene.canvas.camera == savedCamera)
        #expect(scene.project.activeAreaFolder == savedArea)
        #expect(terminal.isFocused)
        // Wait for a round-trip on the same channel before checking that nothing leaked to the shell.
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.service.shells[0].typed.isEmpty)
        scene.key("z")
        try #require(await waitUntil { scene.service.shells[0].typed == "z" })

        // Click on the dimming backdrop outside the card closes search and restores focus.
        scene.click(scene.canvas.searchButton)
        let p2 = try #require(scene.canvas.searchPanel)
        scene.window.layoutIfNeeded()
        #expect(!p2.cardFrame.contains(CGPoint(x: 10, y: 10)))
        scene.click(at: CGPoint(x: 10, y: 10))
        #expect(scene.canvas.searchPanel == nil)
        #expect(scene.canvas.camera == savedCamera && terminal.isFocused)

        // X (onClose) closes search preserving state.
        scene.click(scene.canvas.searchButton)
        try #require(scene.canvas.searchPanel).model.onClose()
        #expect(scene.canvas.searchPanel == nil && scene.canvas.camera == savedCamera && terminal.isFocused)
    }

    @Test func `search and map are blocked over dialogs and hidden when enlarged`() async throws {
        let relay = CloseRelay()
        let service = TestService()
        let scene = Scene(service: service) { try await relay.connect(to: service) }
        await scene.controller.start()
        let terminal = try await scene.open(at: 400, 120)

        // Enlarged terminal hides search button and zoom controls (with map button) and blocks opening both panels.
        scene.click(terminal.enlargeButton)
        try #require(scene.canvas.enlarged === terminal)
        #expect(scene.canvas.searchButton.isHidden && scene.canvas.toolbar.isHidden)
        #expect(!scene.controller.openSearchPanel())
        #expect(!scene.controller.openMapPanel())
        scene.click(scene.canvas.exitButton)
        try #require(scene.canvas.enlarged == nil)
        #expect(!scene.canvas.searchButton.isHidden)

        // Clicking outside search (even over a close button) only dismisses search.
        service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        scene.click(scene.canvas.searchButton)
        let search = try #require(scene.canvas.searchPanel)
        scene.window.layoutIfNeeded()
        try #require(!search.cardFrame.contains(scene.center(terminal.closeButton)))
        scene.click(terminal.closeButton)
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.canvas.searchPanel == nil && scene.canvas.dialog == nil)

        // A dialog arriving while search is open dismisses search and blocks reopening search or map over the question.
        await relay.hold()
        scene.click(terminal.closeButton)
        try #require(await waitUntil { await relay.hasHeld })
        scene.click(scene.canvas.searchButton)
        try #require(scene.canvas.searchPanel != nil)
        await relay.release()
        try #require(await waitUntil { scene.canvas.dialog != nil })
        #expect(scene.canvas.searchPanel == nil)
        #expect(!scene.controller.openSearchPanel())
        #expect(!scene.controller.openMapPanel())
        scene.esc()
        try #require(scene.canvas.dialog == nil)
    }

    // MARK: Map

    @Test func `map shows areas and miniature terminals, navigates without moving terminals, and preserves camera on Esc and X`() async throws {
        let git = MapSearchGit()
        let wtFiltros = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        let wtTimeout = Worktree(path: "/wt/timeout", branch: "fix/timeout", commit: sampleCommit)
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        git.set(.repository([wtMain, wtFiltros, wtTimeout], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()

        let tMain = try await scene.open(at: 100, 100)
        scene.project.choose(wtFiltros)
        let filtrosArea = try #require(scene.controller.document.areas.first { $0.folder == "/wt/filtros" })
        let filtrosShown = scene.canvas.shown(filtrosArea.frame)
        let tFiltros = try await scene.open(
            in: CGRect(x: filtrosShown.minX + 20, y: filtrosShown.minY + 20, width: 320, height: 220)
        )
        let beforePositions = Dictionary(uniqueKeysWithValues: scene.controller.document.nodes.map { ($0.id, $0.frame) })

        // Open map from the map icon in the rail.
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.branches.map(\.title) == ["feat/filtros", "fix/timeout", "main"])
        #expect(map.model.branches.first { $0.isActive }?.title == "feat/filtros")
        #expect(map.model.terminals.count == 2)
        #expect(map.model.areas.contains { $0.isActive })

        // Esc closes map preserving camera and focus.
        let camBeforeEsc = scene.canvas.camera
        scene.esc()
        #expect(scene.canvas.mapPanel == nil)
        #expect(scene.canvas.camera == camBeforeEsc && tFiltros.isFocused)

        // X (onClose) closes map preserving camera.
        scene.click(scene.canvas.toolbar.mapButton)
        try #require(scene.canvas.mapPanel).model.onClose()
        #expect(scene.canvas.mapPanel == nil && scene.canvas.camera == camBeforeEsc)

        // Selecting main via arrows + Return jumps to main without moving any terminal.
        scene.click(scene.canvas.toolbar.mapButton)
        let map2 = try #require(scene.canvas.mapPanel)
        scene.downArrow() // fix/timeout
        scene.downArrow() // main
        #expect(map2.model.selectedID == CanvasController.worktreeKey(wtMain))
        scene.pressReturn()
        #expect(scene.canvas.mapPanel == nil)
        #expect(scene.project.activeAreaFolder == nil)
        #expect(tMain.isFocused)
        let afterPositions = Dictionary(uniqueKeysWithValues: scene.controller.document.nodes.map { ($0.id, $0.frame) })
        #expect(afterPositions == beforePositions)
    }

    @Test func `map updates live while open when moving, creating and closing terminals`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let first = try await scene.open(in: CGRect(x: 100, y: 120, width: 300, height: 200))

        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.terminals.count == 1)
        let initialFrame = try #require(map.model.terminals.first).frame

        // Create a second terminal on the left side while map stays open on the bottom right.
        let second = try await scene.open(in: CGRect(x: 100, y: 420, width: 300, height: 200))
        #expect(scene.canvas.mapPanel != nil)
        #expect(map.model.terminals.count == 2)

        // Move the first terminal while map is open and verify the minimap reflects the new frame.
        let dragStart = CGPoint(x: first.frame.minX + 120, y: first.frame.minY + 14)
        scene.mouse(.leftMouseDown, dragStart.x, dragStart.y)
        scene.mouse(.leftMouseDragged, dragStart.x + 60, dragStart.y + 40)
        scene.mouse(.leftMouseUp, dragStart.x + 60, dragStart.y + 40)
        #expect(scene.canvas.mapPanel != nil)
        let movedFrame = try #require(map.model.terminals.first { $0.id == first.id.value }).frame
        #expect(movedFrame != initialFrame)

        // Close the second terminal while map is open.
        scene.click(second.closeButton)
        try #require(await waitUntil { map.model.terminals.count == 1 })
        #expect(scene.canvas.mapPanel != nil)
        #expect(map.model.terminals.map(\.id) == [first.id.value])
    }

    @Test(arguments: [Metrics.minWindow, Metrics.window], Theme.allCases)
    func `map and search fit inside narrow and wide windows in both themes with empty canvas, no git and many areas`(
        windowSize: CGSize, theme: Theme
    ) async throws {
        // 1. Empty canvas without Git.
        let noGit = MapSearchGit()
        noGit.set(.noRepository, for: projectFolder)
        let emptyScene = Scene(service: noGit.service())
        emptyScene.window.setContentSize(windowSize)
        emptyScene.window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        await emptyScene.controller.start()
        try await emptyScene.settleWorktrees()

        emptyScene.pressMap()
        let emptyMap = try #require(emptyScene.canvas.mapPanel)
        emptyScene.window.layoutIfNeeded()
        #expect(emptyMap.model.branchContent == .noRepository)
        #expect(emptyMap.model.areas.isEmpty && emptyMap.model.terminals.isEmpty)
        #expect(emptyScene.canvas.bounds.contains(emptyMap.frame))
        #expect(emptyMap.frame.contains(emptyScene.canvas.zoomControls.frame))

        emptyScene.pressSearch()
        let emptySearch = try #require(emptyScene.canvas.searchPanel)
        emptyScene.window.layoutIfNeeded()
        #expect(emptyScene.canvas.bounds.contains(emptySearch.cardFrame))
        emptyScene.esc()

        // 2. Many areas with long names and distant coordinates.
        let manyGit = MapSearchGit()
        var worktrees = [Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)]
        for i in 1...25 {
            let longName = "feat/branch-muito-comprida-\(i)-" + String(repeating: "abc", count: 20)
            worktrees.append(Worktree(path: "/wt/w\(i)", branch: longName, commit: sampleCommit))
        }
        manyGit.set(.repository(worktrees, .complete), for: projectFolder)
        let distantArea = CanvasArea(
            folder: "/wt/w1", branch: worktrees[1].branch, frame: CGRect(x: 200_000, y: 0, width: 560, height: 334)
        )
        let nearArea = CanvasArea(
            folder: "/wt/w2", branch: worktrees[2].branch, frame: CGRect(x: 0, y: 0, width: 560, height: 334)
        )
        let manyScene = Scene(service: manyGit.service())
        manyScene.window.setContentSize(windowSize)
        manyScene.window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        await manyScene.controller.start()
        let reopened = try await manyScene.reopen(with: CanvasDocument(id: Scene.project, areas: [nearArea, distantArea]))
        reopened.window.setContentSize(windowSize)
        reopened.window.appearance = NSAppearance(named: theme == .dark ? .darkAqua : .aqua)
        try await reopened.settleWorktrees()

        reopened.pressMap()
        let manyMap = try #require(reopened.canvas.mapPanel)
        reopened.window.layoutIfNeeded()
        #expect(manyMap.model.branches.count == 26)
        #expect(reopened.canvas.bounds.contains(manyMap.frame))
        #expect(manyMap.frame.minY >= Metrics.Map.topMargin)
        let minimapLayout = manyMap.model.layout(in: Metrics.Map.mini)
        #expect(minimapLayout.areas.count == 2)
        for area in minimapLayout.areas {
            #expect(area.frame.width >= Metrics.Map.minArea.width)
            #expect(area.frame.height >= Metrics.Map.minArea.height)
        }
    }

    @Test func `map keyboard follows focus: terminal keeps arrows, Return and Esc while map stays open without highlight`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let wtFiltros = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        git.set(.repository([wtMain, wtFiltros], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        let terminal = try await scene.open(in: CGRect(x: 100, y: 100, width: 420, height: 260))

        // Opening the map gives the canvas the keyboard so arrows move its highlight.
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        scene.upArrow()
        #expect(map.model.selectedID == CanvasController.worktreeKey(wtFiltros))

        // Clicking the terminal moves keyboard focus there, clears the map highlight, and keeps the map open.
        scene.click(terminal.surface)
        #expect(terminal.isFocused)
        #expect(scene.canvas.mapPanel === map)
        #expect(map.model.selectedID == nil)

        // All keys, including arrows, Return and Esc, go to the terminal while the map stays open and unhighlighted.
        scene.downArrow()
        scene.pressReturn()
        scene.esc()
        #expect(scene.canvas.mapPanel === map && map.model.selectedID == nil)
        try #require(await waitUntil { scene.service.shells[0].typed == "\u{1B}[B\r\u{1B}" })

        // Closing via the map button dismisses the map while preserving terminal focus.
        scene.click(scene.canvas.toolbar.mapButton)
        #expect(scene.canvas.mapPanel == nil && terminal.isFocused)
    }

    @Test func `map arrows and Return do nothing during drawing or arranging while Esc cancels the gesture`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let wtFiltros = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        git.set(.repository([wtMain, wtFiltros], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        let first = try await scene.open(in: CGRect(x: 100, y: 120, width: 300, height: 200))

        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.selectedID == nil)

        // During drawing, arrows and Return do nothing and Esc cancels the drawing while leaving the map open.
        scene.pickTool()
        scene.mouse(.leftMouseDown, 120, 420)
        scene.mouse(.leftMouseDragged, 360, 580)
        scene.upArrow()
        scene.pressReturn()
        #expect(scene.canvas.mapPanel === map && map.model.selectedID == nil)
        scene.esc()
        #expect(!scene.canvas.isToolActive && scene.canvas.mapPanel === map)
        scene.mouse(.leftMouseUp, 360, 580)
        #expect(scene.canvas.frameViews.count == 1)

        // During arranging, arrows and Return do nothing and Esc cancels the move while leaving the map open.
        let initialFrame = first.frame
        let dragStart = CGPoint(x: first.frame.minX + 120, y: first.frame.minY + 14)
        scene.mouse(.leftMouseDown, dragStart.x, dragStart.y)
        scene.mouse(.leftMouseDragged, dragStart.x + 60, dragStart.y + 40)
        try #require(scene.canvas.isArranging)
        scene.upArrow()
        scene.pressReturn()
        #expect(scene.canvas.mapPanel === map && map.model.selectedID == nil)
        scene.esc()
        scene.mouse(.leftMouseUp, dragStart.x + 60, dragStart.y + 40)
        #expect(scene.canvas.mapPanel === map && first.frame == initialFrame)
    }

    @Test func `vanished selected search item clears selection until a new selection or query`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let wtFiltros = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        git.set(.repository([wtMain, wtFiltros], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        let mainTerm = try await scene.open(at: 100, 100)
        scene.project.choose(wtFiltros)
        let area = try #require(scene.controller.document.areas.first { $0.folder == "/wt/filtros" })
        let shown = scene.canvas.shown(area.frame)
        let filtrosTerm = try await scene.open(in: CGRect(x: shown.minX + 20, y: shown.minY + 20, width: 320, height: 220))
        scene.service.shells[1].inForeground = .program(name: "codex", agent: .codex)
        scene.service.shells[1].emit("ok")
        try #require(await waitUntil { filtrosTerm.state.agent == .codex })
        scene.project.choose(wtMain)
        try #require(mainTerm.isFocused)

        scene.click(scene.canvas.searchButton)
        let panel = try #require(scene.canvas.searchPanel)
        panel.model.query = "filtros"
        scene.downArrow()
        #expect(panel.model.selectedTarget == .terminal(filtrosTerm.id.value))

        // The chosen terminal vanishes while search is open: selection clears so a Return does not open another row.
        scene.service.shells[1].exit()
        try #require(await waitUntil { panel.model.results.count == 1 })
        #expect(panel.model.selectedTarget == nil)
        scene.pressReturn()
        #expect(scene.canvas.searchPanel === panel && scene.project.activeAreaFolder == nil)

        // Pressing an arrow or changing the query restores selection.
        scene.downArrow()
        #expect(panel.model.selectedTarget == .worktree(CanvasController.worktreeKey(wtFiltros)))
    }

    @Test func `preserved area and new worktree in the same folder are distinct items in search and map`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let oldWt = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: sampleCommit, identity: "exportar@1")
        let newWt = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: sampleCommit, identity: "exportar@2")
        git.set(.repository([wtMain, oldWt], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        scene.project.choose(oldWt)
        let preserved = try #require(scene.controller.document.areas.first { $0.folder == "/wt/exportar" })
        let shown = scene.canvas.shown(preserved.frame)
        _ = try await scene.open(in: CGRect(x: shown.minX + 20, y: shown.minY + 20, width: 300, height: 200))

        // Replace the worktree at the same folder with a new identity; the old area with its terminal stays preserved.
        git.set(.repository([wtMain, newWt], .complete), for: projectFolder)
        scene.project.worktrees.refresh()
        try await scene.settleWorktrees()

        scene.click(scene.canvas.searchButton)
        let search = try #require(scene.canvas.searchPanel)
        search.model.query = "exportar"
        let worktreeResults = search.model.results.filter { $0.kind == .worktree }
        #expect(worktreeResults.map(\.target) == [.worktree(CanvasController.worktreeKey(newWt)), .area(preserved.id)])
        scene.esc()

        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        let branchIDs = map.model.branches.map(\.id)
        #expect(branchIDs.contains(CanvasController.worktreeKey(newWt)))
        #expect(branchIDs.contains("area:\(preserved.id.uuidString)"))
        #expect(Set(branchIDs).count == branchIDs.count)
    }

    @Test func `worktree read failure keeps areas navigable with failure state and retry even after a good reading`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let wtFiltros = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        git.set(.repository([wtMain, wtFiltros], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        scene.project.choose(wtFiltros)

        // A later read fails after a good reading: branches remain navigable and readFailed turns on.
        git.set(.unreadable, for: projectFolder)
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        try await scene.settleWorktrees()
        #expect(map.model.branches.map(\.title) == ["feat/filtros", "main"])
        #expect(map.model.readFailed)

        // Retrying after Git recovers clears the failure state while keeping the branches.
        git.set(.repository([wtMain, wtFiltros], .complete), for: projectFolder)
        map.model.onRetry()
        try await scene.settleWorktrees()
        #expect(!map.model.readFailed && map.model.branches.map(\.title) == ["feat/filtros", "main"])
    }

    @Test func `search and map geometry match the frozen design boards at 1120 by 780`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let wtFiltros = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        let wtTimeout = Worktree(path: "/wt/timeout", branch: "fix/timeout", commit: sampleCommit)
        git.set(.repository([wtMain, wtFiltros, wtTimeout], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        scene.window.setContentSize(Metrics.window)
        await scene.controller.start()
        try await scene.settleWorktrees()
        scene.window.layoutIfNeeded()

        // The magnifying glass is the third button of the rail, after the house.
        #expect(scene.canvas.searchButton.frame == CGRect(x: 22, y: 224, width: 52, height: 52))

        // The search card is 640 wide, in the middle, and starts at y=126. Its rows start 14 from its side.
        scene.click(scene.canvas.searchButton)
        let search = try #require(scene.canvas.searchPanel)
        scene.window.layoutIfNeeded()
        #expect(search.cardFrame.minX == 240 && search.cardFrame.width == 640 && search.cardFrame.minY == 126)
        #expect(search.model.layout == .regular && search.cardFrame.minX + search.model.layout.padding == 254)
        scene.esc()

        // The map card has the small map, the zoom and a row for each branch, 34 from the end of the window.
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        scene.window.layoutIfNeeded()
        #expect(map.frame == CGRect(x: 786, y: 396, width: 300, height: 350))
        #expect(scene.canvas.zoomControls.frame == CGRect(x: 800, y: 568, width: 272, height: 44))
    }

    @Test("search and map navigation reveal the whole target from a panned canvas at 42%, 100% and 156%", arguments: [0.42, 1.0, 1.56] as [CGFloat])
    func navigationAtScales(scale: CGFloat) async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let wtFiltros = Worktree(path: "/wt/filtros", branch: "feat/filtros", commit: sampleCommit)
        git.set(.repository([wtMain, wtFiltros], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()

        _ = try await scene.open(at: 100, 100)
        scene.project.choose(wtFiltros)
        let area = try #require(scene.controller.document.areas.first { $0.folder == "/wt/filtros" })
        let shownArea = scene.canvas.shown(area.frame)
        let filtrosTerm = try await scene.open(in: CGRect(x: shownArea.minX + 20, y: shownArea.minY + 20, width: 320, height: 220))
        scene.service.shells[1].inForeground = .program(name: "codex", agent: .codex)
        scene.service.shells[1].emit("ok")
        try #require(await waitUntil { filtrosTerm.state.agent == .codex })

        let visible = scene.canvas.desk.insetBy(dx: -1, dy: -1)

        // Pan away and zoom, then navigate to the terminal via search.
        scene.project.choose(wtMain)
        scene.pinch(to: scale, at: CGPoint(x: 560, y: 390))
        scene.scroll(1600, 900)
        scene.click(scene.canvas.searchButton)
        let search = try #require(scene.canvas.searchPanel)
        search.model.query = "codex"
        scene.pressReturn()
        #expect(scene.canvas.searchPanel == nil && filtrosTerm.isFocused)
        #expect(visible.contains(scene.shownFrame(filtrosTerm)), "search at \(scale)")

        // Pan away and zoom again, then navigate back to the area via the map.
        scene.project.choose(wtMain)
        scene.pinch(to: scale, at: CGPoint(x: 560, y: 390))
        scene.scroll(1600, 900)
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        scene.upArrow()
        try #require(map.model.selectedID == CanvasController.worktreeKey(wtFiltros))
        scene.pressReturn()
        #expect(scene.canvas.mapPanel == nil && scene.project.activeAreaFolder == "/wt/filtros")
        #expect(visible.contains(scene.shownFrame(filtrosTerm)), "map at \(scale)")
    }

    @Test func `first characters typed immediately after opening search populate the query without reaching the terminal`() async throws {
        let scene = Scene()
        await scene.controller.start()
        let terminal = try await scene.open(at: 100, 120)
        try #require(terminal.isFocused)

        scene.click(scene.canvas.searchButton)
        let panel = try #require(scene.canvas.searchPanel)
        scene.key("f")
        scene.key("i")
        scene.key("l")
        #expect(panel.model.query == "fil")

        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.service.shells[0].typed.isEmpty)
        scene.esc()
        #expect(scene.canvas.searchPanel == nil && terminal.isFocused)
    }

    @Test func `worktrees with creation other than done cannot be chosen in search or map`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        let wtDone = Worktree(path: "/wt/pronta", branch: "feat/pronta", commit: sampleCommit, identity: "pronta@1", creation: .done)
        let wtUnderway = Worktree(
            path: "/wt/preparando", branch: "feat/preparando", commit: sampleCommit, identity: "prep@1", creation: .underway
        )
        let wtUnfinished = Worktree(
            path: "/wt/interrompida", branch: "feat/interrompida", commit: sampleCommit, identity: "inter@1", creation: .unfinished
        )
        git.set(.repository([wtMain, wtDone, wtUnderway, wtUnfinished], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()

        // Search excludes underway and unfinished worktrees while keeping done ones.
        scene.click(scene.canvas.searchButton)
        let search = try #require(scene.canvas.searchPanel)
        let targets = search.model.items.map(\.target)
        #expect(targets.contains(.worktree(CanvasController.worktreeKey(wtDone))))
        #expect(!targets.contains(.worktree(CanvasController.worktreeKey(wtUnderway))))
        #expect(!targets.contains(.worktree(CanvasController.worktreeKey(wtUnfinished))))
        search.model.query = "preparando"
        #expect(search.model.results.isEmpty)
        search.model.query = "interrompida"
        #expect(search.model.results.isEmpty)
        scene.esc()

        // Map lists underway and unfinished worktrees as disabled and never navigates to them.
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        let underwayRow = try #require(map.model.branches.first { $0.id == CanvasController.worktreeKey(wtUnderway) })
        let unfinishedRow = try #require(map.model.branches.first { $0.id == CanvasController.worktreeKey(wtUnfinished) })
        let doneRow = try #require(map.model.branches.first { $0.id == CanvasController.worktreeKey(wtDone) })
        #expect(!underwayRow.isEnabled && !unfinishedRow.isEnabled && doneRow.isEnabled)
        #expect(map.model.enabledBranches.map(\.title) == ["feat/pronta", "main"])
        map.model.select(underwayRow)
        map.model.select(unfinishedRow)
        #expect(scene.canvas.mapPanel === map && scene.project.activeAreaFolder == nil)
        #expect(scene.controller.document.areas.isEmpty)
    }

    @Test func `preparing area stays out of map and framing, and finishing creation updates open search and map`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        git.set(.repository([wtMain], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        _ = try await scene.open(at: 100, 100)

        // Baseline map framing before any preparing area exists.
        scene.click(scene.canvas.toolbar.mapButton)
        let initialMap = try #require(scene.canvas.mapPanel)
        let mapSize = Metrics.Map.mini
        let baselineFrames = initialMap.model.areas.map(\.frame)
        let baselineWorld = initialMap.model.layout(in: mapSize).worldBounds
        scene.esc()

        // Start preparing a worktree: canvas shows the preparing box, but the map ignores it and preserves framing.
        let plan1 = WorktreePlan(project: projectFolder, start: .new(branch: "feat/nova", from: .branch("main")), folder: "/wt/nova")
        scene.project.startMaking(plan1)
        try #require(scene.canvas.areaViews.contains { $0.isPreparing })

        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.areas.map(\.frame) == baselineFrames)
        #expect(map.model.layout(in: mapSize).worldBounds == baselineWorld)
        #expect(!map.model.areas.contains { $0.isActive })

        // Finishing creation while the map is open updates both the minimap areas and the branch list.
        let created1 = Worktree(path: "/wt/nova", branch: "feat/nova", commit: sampleCommit, identity: "nova@1")
        git.set(.repository([wtMain, created1], .complete), for: projectFolder)
        scene.project.finishMaking(created1)
        #expect(scene.canvas.mapPanel === map)
        #expect(map.model.areas.count == 2)
        #expect(map.model.branches.contains { $0.title == "feat/nova" && $0.isEnabled && $0.isActive })
        scene.project.worktrees.readAnew()
        try await scene.settleWorktrees()
        #expect(map.model.branches.contains { $0.id == CanvasController.worktreeKey(created1) && $0.isEnabled && $0.isActive })
        scene.esc()

        // Finishing creation while search is open makes the new worktree immediately searchable.
        let plan2 = WorktreePlan(project: projectFolder, start: .new(branch: "feat/segunda", from: .branch("main")), folder: "/wt/segunda")
        scene.project.startMaking(plan2)
        scene.click(scene.canvas.searchButton)
        let search = try #require(scene.canvas.searchPanel)
        search.model.query = "segunda"
        #expect(search.model.results.isEmpty)

        let created2 = Worktree(path: "/wt/segunda", branch: "feat/segunda", commit: sampleCommit, identity: "segunda@1")
        git.set(.repository([wtMain, created1, created2], .complete), for: projectFolder)
        scene.project.finishMaking(created2)
        #expect(scene.canvas.searchPanel === search)
        #expect(search.model.results.contains { $0.title == "feat/segunda" })
        scene.project.worktrees.readAnew()
        try await scene.settleWorktrees()
        #expect(search.model.results.contains { $0.target == .worktree(CanvasController.worktreeKey(created2)) })
    }

    @Test func `worktree form and branch list modals close search and map and block reopening them`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        git.set(.repository([wtMain], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()

        // Opening the worktree form closes search and blocks both search and map.
        scene.click(scene.canvas.searchButton)
        try #require(scene.canvas.searchPanel != nil)
        scene.project.creator.open()
        let form = try #require(scene.canvas.modal as? WorktreeFormView)
        #expect(scene.canvas.dialog == nil && scene.canvas.searchPanel == nil)
        #expect(!scene.controller.openSearchPanel() && !scene.controller.openMapPanel())

        // Opening the branch list modal also blocks search and map.
        scene.click(form.existingButton)
        try #require(scene.canvas.modal is BranchListView)
        #expect(scene.canvas.dialog == nil)
        #expect(!scene.controller.openSearchPanel() && !scene.controller.openMapPanel())

        // Closing the branch list returns to the form; closing the form uncovers the canvas.
        scene.esc()
        try #require(scene.canvas.modal is WorktreeFormView)
        scene.esc()
        try #require(scene.canvas.modal == nil)

        // Opening the worktree form while the map is open closes the map and blocks reopening both.
        scene.click(scene.canvas.toolbar.mapButton)
        try #require(scene.canvas.mapPanel != nil)
        scene.project.creator.open()
        try #require(scene.canvas.modal is WorktreeFormView)
        #expect(scene.canvas.mapPanel == nil)
        #expect(!scene.controller.openSearchPanel() && !scene.controller.openMapPanel())
        scene.esc()
        try #require(scene.canvas.modal == nil)
    }

    @Test func `holding Esc in search or map does not dismiss what comes next`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        git.set(.repository([wtMain], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        let terminal = try await scene.open(at: 100, 120)
        try #require(terminal.isFocused)

        // Holding Esc to close search does not leak Esc into the terminal that regains focus.
        scene.click(scene.canvas.searchButton)
        try #require(scene.canvas.searchPanel != nil)
        scene.esc()
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(scene.canvas.searchPanel == nil && terminal.isFocused)
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.service.shells[0].typed.isEmpty)

        // Holding Esc to deactivate the drawing tool does not also close the open map behind it.
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        scene.pickTool()
        try #require(scene.canvas.isToolActive)
        scene.esc()
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(!scene.canvas.isToolActive && scene.canvas.mapPanel === map)
        #expect(!terminal.isFocused)

        // Holding Esc to close the map does not leak Esc into the terminal that regains focus.
        scene.esc()
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(scene.canvas.mapPanel == nil && terminal.isFocused)
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.service.shells[0].typed.isEmpty)

        // Holding Esc to leave the branch list returns to the worktree form without closing the form too.
        scene.project.creator.open()
        let form = try #require(scene.canvas.modal as? WorktreeFormView)
        scene.click(form.existingButton)
        try #require(scene.canvas.modal is BranchListView)
        scene.esc()
        scene.key("\u{1B}", code: 53, isRepeat: true)
        #expect(scene.canvas.modal is WorktreeFormView)
        scene.esc()
        try #require(scene.canvas.modal == nil)
    }

    @Test func `Esc closing Create menu over open map keeps focus out of terminal and still shows a pending failure`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        git.set(.repository([wtMain], .complete), for: projectFolder)
        let relay = CreateWorktreeRelay(), service = git.service()
        let scene = Scene(service: service) { try await relay.connect(to: service) }
        scene.controller.environment.typingPause = .zero
        await scene.controller.start()
        try await scene.settleWorktrees()

        let terminal = try await scene.open(in: CGRect(x: 100, y: 120, width: 320, height: 220))
        try #require(terminal.isFocused)

        // Start a worktree creation and hold its reply until the map and Create menu are open.
        scene.project.creator.open()
        let form = try #require(scene.canvas.modal as? WorktreeFormView)
        form.branch.onChange?("feat/nova")
        try #require(await waitUntil { form.confirmButton.isEnabled })
        scene.click(form.confirmButton)
        try #require(await waitUntil { await relay.hasHeld })
        try #require(scene.canvas.modal == nil)

        // Refocus the terminal so opening the map records it as the previous focus target.
        scene.click(terminal.surface)
        try #require(terminal.isFocused)

        // Open the map (taking focus out of the terminal), then open the Create menu over it.
        scene.click(scene.canvas.toolbar.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        #expect(!terminal.isFocused)
        scene.click(scene.canvas.createButton)
        try #require(scene.canvas.createMenu != nil && scene.canvas.mapPanel === map)

        // Closing the Create menu with Esc while no failure is waiting leaves the map open and the terminal unfocused.
        scene.esc()
        #expect(scene.canvas.createMenu == nil && scene.canvas.mapPanel === map && !terminal.isFocused)

        // Reopen the Create menu over the map, deliver the failure while the menu covers the canvas, then dismiss with Esc.
        scene.click(scene.canvas.createButton)
        try #require(scene.canvas.createMenu != nil && scene.canvas.mapPanel === map)
        try await relay.failCreate()
        try #require(await waitUntil { !scene.project.creator.isMaking && scene.project.nextTurn != nil })
        #expect(scene.canvas.dialog == nil)

        scene.esc()
        #expect(scene.canvas.createMenu == nil && scene.canvas.mapPanel === map && !terminal.isFocused)
        await scene.project.finishTelling()
        let dialog = try #require(scene.canvas.dialog)
        #expect(dialog.title.text == "A worktree não foi criada")
        #expect(!terminal.isFocused)
        _ = try await scene.controller.connection.client?.request(.clock, as: Int.self)
        #expect(scene.service.shells[0].typed.isEmpty)
    }

    @Test func `creating a new worktree remains accessible from the Worktrees panel after closing search or map`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        git.set(.repository([wtMain], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()

        // Close search, open Worktrees panel, trigger Nova worktree.
        scene.click(scene.canvas.searchButton)
        try #require(scene.canvas.searchPanel != nil)
        scene.esc()
        try #require(scene.canvas.searchPanel == nil)

        scene.click(scene.canvas.worktreeBar)
        let panel1 = try #require(scene.canvas.worktreePanel)
        #expect(panel1.model.canCreate)
        panel1.model.onCreate()
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.modal is WorktreeFormView)
        scene.esc()
        try #require(scene.canvas.modal == nil)

        // Close map, open Worktrees panel, trigger Nova worktree.
        scene.click(scene.canvas.toolbar.mapButton)
        try #require(scene.canvas.mapPanel != nil)
        scene.esc()
        try #require(scene.canvas.mapPanel == nil)

        scene.click(scene.canvas.worktreeBar)
        let panel2 = try #require(scene.canvas.worktreePanel)
        #expect(panel2.model.canCreate)
        panel2.model.onCreate()
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.modal is WorktreeFormView)
        scene.esc()
        try #require(scene.canvas.modal == nil)
    }

    @Test func `Space held on the button that makes a worktree writes nothing in its form`() async throws {
        let git = MapSearchGit()
        let wtMain = Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)
        git.set(.repository([wtMain], .complete), for: projectFolder)
        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()
        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel)
        for _ in 0..<3 where panel.model.focus != .create { scene.key("\t", code: 48) }
        try #require(panel.model.focus == .create)

        scene.key(" ", code: 49)
        let form = try #require(scene.canvas.modal as? WorktreeFormView), field = form.branch.field
        try #require(field.currentEditor() != nil)
        let before = field.stringValue
        for _ in 0..<3 { scene.key(" ", code: 49, isRepeat: true) }
        #expect(field.stringValue == before && scene.canvas.modal === form)
        // It is the held one that does not count.
        scene.key("x")
        #expect(field.stringValue != before)
    }

    @Test("search card grows with results until they do not fit and click-outside uses current height", arguments: [Metrics.window, Metrics.minWindow])
    func searchCardHeightGrowsWithResults(windowSize: CGSize) async throws {
        let git = MapSearchGit()
        var worktrees = [Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true)]
        for i in 1...10 {
            let branch = i <= 3 ? "feat/alpha-beta-\(i)" : i == 4 ? "feat/alpha-\(i)" : "feat/gamma-\(i)"
            worktrees.append(Worktree(path: "/wt/r\(i)", branch: branch, commit: sampleCommit, identity: "r\(i)@1"))
        }
        git.set(.repository(worktrees, .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        scene.window.setContentSize(windowSize)
        await scene.controller.start()
        try await scene.settleWorktrees()
        scene.window.layoutIfNeeded()

        scene.pressSearch()
        let search = try #require(scene.canvas.searchPanel)
        scene.window.layoutIfNeeded()

        typealias P = Metrics.SearchPanel
        let isLow = windowSize == Metrics.minWindow, maxAvailable = windowSize.height - P.minTop - P.bottomMargin
        let layout = P.layout(windowHeight: windowSize.height)
        let allowed = CGRect(x: P.margin, y: P.minTop, width: windowSize.width - P.margin * 2, height: maxAvailable)
        #expect(search.model.layout == (isLow ? .compact : .regular))
        if isLow { #expect(search.cardFrame.minY == P.minTop && search.cardFrame.width == 560) }

        // 0 results: the card is as tall as what it says. First that it looks at the files (251, or 199 at 640x480), and
        // then that it found nothing (271, or 226), with the notice when a folder could not be read.
        search.model.query = "nao-existe"
        #expect(search.model.results.isEmpty && search.model.isLoadingFiles)
        #expect(search.cardFrame.height == (isLow ? 199 : 251))
        if windowSize == Metrics.window { #expect(search.cardFrame.minY == P.top) }
        #expect(allowed.contains(search.cardFrame))
        try #require(await waitUntil { !search.model.isLoadingFiles })
        try #require(search.model.results.isEmpty)
        let notice = search.model.fileNotice == nil ? 0 : layout.noticeHeight
        #expect(search.cardFrame.height == (isLow ? 226 : 271) + notice)
        #expect(allowed.contains(search.cardFrame))

        // 3 results: three rows (312, or 250 at 640x480).
        search.model.query = "beta"
        #expect(search.model.results.count == 3)
        let threeHeight = search.cardFrame.height
        #expect(threeHeight == (isLow ? 250 : 312))
        if windowSize == Metrics.window { #expect(search.cardFrame.minY == P.top) }

        // 4 results: one more row.
        search.model.query = "alpha"
        #expect(search.model.results.count == 4)
        let fourHeight = search.cardFrame.height
        #expect(fourHeight > threeHeight && fourHeight <= min(P.maxHeight, maxAvailable))
        #expect(fourHeight == threeHeight + layout.row)
        if windowSize == Metrics.window { #expect(search.cardFrame.minY == P.top) }
        #expect(allowed.contains(search.cardFrame))

        // Many results (10): below 552 (or window height minus margins), with the last visible row cut in the middle. Six rows
        // and a half show in both windows.
        search.model.query = "feat"
        #expect(search.model.results.count == 10)
        #expect(search.cardFrame.height == (isLow ? 418 : 522))
        if windowSize == Metrics.window { #expect(search.cardFrame.minY == P.top) }
        #expect(allowed.contains(search.cardFrame))
        let listViewport = search.cardFrame.height - layout.frameHeight
        #expect(listViewport.truncatingRemainder(dividingBy: layout.row) == layout.row / 2)

        // Click outside uses the current grown card height: below the keys of the grown card keeps search open, below the
        // card closes it.
        if windowSize == Metrics.window {
            let insideGrown = CGPoint(x: search.cardFrame.midX, y: search.cardFrame.maxY - layout.padding / 2)
            try #require(insideGrown.y > P.top + threeHeight && search.cardFrame.contains(insideGrown))
            scene.click(at: insideGrown)
            #expect(scene.canvas.searchPanel === search)

            let belowGrown = CGPoint(x: search.cardFrame.midX, y: search.cardFrame.maxY + 12)
            try #require(!search.cardFrame.contains(belowGrown))
            scene.click(at: belowGrown)
            #expect(scene.canvas.searchPanel == nil)
        }
    }

    @Test(arguments: [Metrics.minWindow, Metrics.window])
    func existingRowsStayPutWhenFilesAndNoticeArrive(size: CGSize) async throws {
        typealias P = Metrics.SearchPanel
        let layout = P.layout(windowHeight: size.height)
        let folder = TestFolder.new()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0...64 { try Data().write(to: folder.appending(path: "find-\(index).md")) }
        let scene = Scene()
        scene.window.setContentSize(size)
        let items = (0..<3).map { index in
            SearchItem(
                target: .worktree("branch-\(index)"), kind: .worktree, icon: .symbol(.branch), title: "find-\(index)",
                subtitleLeading: "Worktree", subtitleTrailing: "", searchableContext: nil, action: .area(UUID())
            )
        }
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: items, recentItems: [], onOpen: { _ in }, onClose: {}
        )
        let panel = SearchPanelHostView(model: model)
        scene.canvas.show(searchPanel: panel)
        model.fileScope = .init(folder: folder.path, name: "app", report: nil)
        model.query = "find"
        model.moveSelection(delta: 1)
        func frames() -> [CGRect] {
            func rows(_ view: NSView) -> [CGRect] {
                if view is ClickArea, view.bounds.height == layout.row {
                    return [panel.convert(view.bounds, from: view)]
                }
                return view.subviews.flatMap { rows($0) }
            }
            scene.window.layoutIfNeeded()
            return rows(panel).sorted { $0.minY < $1.minY }
        }
        try #require(await waitUntil { frames().count == items.count })
        let before = frames(), top = panel.cardFrame.minY, scroll = model.scroll
        #expect(top == (size == Metrics.minWindow ? P.minTop : P.top))
        model.fileScope = .init(folder: folder.path, name: "app", report: .noRepository)
        try #require(await waitUntil { !model.isLoadingFiles && frames().count == items.count + 64 })
        #expect(model.fileNotice?.isWarning == false && model.scroll == scroll)
        #expect(model.selectedTarget == items[1].target && panel.cardFrame.minY == top)
        #expect(Array(frames().prefix(items.count)) == before)
        let listBottom = panel.cardFrame.maxY - layout.padding - layout.legendHeight - layout.noticeHeight - layout.listBottom
        let cut = try #require(frames().last { $0.minY < listBottom })
        #expect(abs(cut.midY - listBottom) <= 1)
    }

    @Test(arguments: [
        Metrics.window, Metrics.minWindow, CGSize(width: 700, height: 530), CGSize(width: 900, height: 577),
        CGSize(width: 800, height: 611), CGSize(width: 1400, height: 1000),
    ])
    func `a list that does not fit ends in half a row, whatever the size of the window`(size: CGSize) async throws {
        func items(_ count: Int) -> [SearchItem] {
            (0..<count).map { index in
                SearchItem(
                    target: .worktree("path:/wt/r\(index)"), kind: .worktree, icon: .symbol(.branch), title: "feat/r\(index)",
                    subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: nil, action: .area(UUID())
                )
            }
        }
        let scene = Scene()
        scene.window.setContentSize(size)
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: [], recentItems: [], onOpen: { _ in }, onClose: {}
        )
        let panel = SearchPanelHostView(model: model)
        scene.canvas.show(searchPanel: panel)
        // A low window has lower rows.
        let full = Metrics.SearchPanel.layout(windowHeight: size.height).row
        /// How much of each row shows, from the first one down.
        func rows() -> [CGFloat] {
            func areas(_ view: NSView) -> [ClickArea] {
                view.subviews.flatMap { view in (view as? ClickArea).map { [$0] } ?? areas(view) }
            }
            scene.window.layoutIfNeeded()
            return areas(panel).filter { $0.bounds.height == full }
                .sorted { panel.convert($0.bounds, from: $0).minY < panel.convert($1.bounds, from: $1).minY }
                .map { $0.bounds.intersection($0.visibleRect).height }
        }

        let available = SearchPanelHostView.verticalPlace(in: size.height).available
        #expect(model.layout == (size.height < Metrics.SearchPanel.lowWindow ? .compact : .regular))
        for query in ["", "feat"] {
            var cut = 0
            for count in 1...10 {
                (model.items, model.recentItems, model.query) = (items(count), items(count), query)
                try #require(await waitUntil { rows().count == count })
                // SwiftUI may still have something to do about the last change.
                await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
                let shown = rows(), whole = shown.filter { $0 > full - 1 }.count
                #expect(panel.cardFrame.height <= available)
                if model.desiredHeight <= available {
                    #expect(panel.cardFrame.height == model.desiredHeight && whole == count)
                } else {
                    cut += 1
                    let last = try #require(shown.last { $0 > 1 })
                    #expect(abs(last - full / 2) <= 3, "\(count) rows, \(last) of the last one")
                    #expect(whole < count && shown.filter { $0 > 1 }.count == whole + 1)
                }
            }
            #expect(cut > 0)
        }
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `the end of the list fades only while rows are below`(size: CGSize) async throws {
        typealias P = Metrics.SearchPanel
        func items(_ count: Int) -> [SearchItem] {
            (0..<count).map { index in
                SearchItem(
                    target: .worktree("path:/wt/r\(index)"), kind: .worktree, icon: .symbol(.branch), title: "feat/r\(index)",
                    subtitleLeading: "Worktree", subtitleTrailing: "Vazia", searchableContext: nil, action: .area(UUID())
                )
            }
        }
        let scene = Scene()
        scene.window.setContentSize(size)
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: items(10), recentItems: [], onOpen: { _ in }, onClose: {}
        )
        let panel = SearchPanelHostView(model: model)
        scene.canvas.show(searchPanel: panel)
        let layout = P.layout(windowHeight: size.height)
        /// Where the fade is, while the card has one.
        func fade() -> CGRect? {
            func find(_ view: NSView) -> ListFadeView? {
                (view as? ListFadeView) ?? view.subviews.lazy.compactMap { find($0) }.first
            }
            scene.window.layoutIfNeeded()
            guard let view = find(panel), !view.isHiddenOrHasHiddenAncestor, !view.bounds.isEmpty else { return nil }
            return panel.convert(view.bounds, from: view)
        }
        model.query = "feat"
        try #require(await waitUntil { fade() != nil })
        // Over the end of the rows, from one side of them to the other, and above the keys.
        let card = panel.cardFrame, over = try #require(fade())
        let listBottom = card.maxY - layout.padding - layout.legendHeight - layout.listBottom
        #expect(abs(over.maxY - listBottom) <= 0.5 && abs(over.height - layout.fade) <= 0.5, "\(over)")
        #expect(abs(over.minX - (card.minX + layout.padding)) <= 0.5 && abs(over.maxX - (card.maxX - layout.padding)) <= 0.5)
        let height = card.height
        for _ in 1..<10 { model.moveSelection(delta: 1) }
        try #require(await waitUntil { fade() == nil })
        #expect(panel.cardFrame.height == height)
        model.moveSelection(delta: -9)
        try #require(await waitUntil { fade() != nil })
        model.items = items(3)
        try #require(await waitUntil { fade() == nil })
    }

    @Test(arguments: [Metrics.window, Metrics.minWindow])
    func `without results, the button stays above the notice even with a title of two lines`(size: CGSize) async throws {
        typealias P = Metrics.SearchPanel
        let scene = Scene()
        scene.window.setContentSize(size)
        let model = SearchPanelModel(
            theme: .light, projectName: "app", items: [], recentItems: [], onOpen: { _ in }, onClose: {}
        )
        let panel = SearchPanelHostView(model: model)
        scene.canvas.show(searchPanel: panel)
        // The folder does not exist.
        model.fileScope = .init(folder: TestFolder.new().path, name: "app", report: .noRepository)
        let layout = P.layout(windowHeight: size.height)
        func button() -> CGRect? {
            func areas(_ view: NSView) -> [ClickArea] {
                view.subviews.flatMap { view in (view as? ClickArea).map { [$0] } ?? areas(view) }
            }
            scene.window.layoutIfNeeded()
            let small = areas(panel).first { $0.bounds.height == Metrics.Button.smallHeight }
            return small.map { panel.convert($0.bounds, from: $0) }
        }
        for (query, lines) in [("missing", 1), (String(repeating: "missing-", count: 20), 2)] {
            model.query = query
            try #require(await waitUntil { !model.isLoadingFiles && button() != nil })
            // The card is as tall as its texts, and the title may take two lines.
            #expect(model.fileNotice?.isWarning == true && model.emptyTitleLines == lines)
            #expect(panel.cardFrame.height == layout.frameHeight + layout.emptyHeight(titleLines: lines) + layout.noticeHeight)
            let noticeTop = panel.cardFrame.maxY - layout.padding - layout.legendHeight - layout.noticeHeight
            let clear = try #require(button())
            let textsBottom = panel.cardFrame.minY + layout.padding + layout.field + layout.listTop + layout.emptyTop
                + CGFloat(lines) * layout.emptyTitleLine + P.emptyTextGap + layout.emptyTextLine
            #expect(clear.minY >= textsBottom - 0.5, "\(clear) and \(textsBottom)")
            #expect(clear.maxY <= noticeTop, "\(clear) and \(noticeTop)")
        }
    }
}
