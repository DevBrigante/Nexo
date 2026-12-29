import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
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
                    let branch = items.first(where: \.isCurrent)?.branch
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
        let mainTerm = try await scene.open(at: 80, 100)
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

        // Return to main and pan left so filtrosTerm is off-screen before opening it from search.
        scene.project.choose(worktrees[0])
        scene.scroll(300, 0)
        try #require(mainTerm.isFocused && scene.project.activeAreaFolder == nil)
        try #require(!scene.canvas.camera.shows(filtrosTerm.frame, in: scene.canvas.bounds.size))
        let cameraBeforeSearch = scene.canvas.camera

        // Click the top-right magnifying glass button to open search.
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
        #expect(results.map(\.target) == [.worktree(path: "/wt/filtros"), .terminal(filtrosTerm.id.value)])
        #expect(results[0].subtitle == "Worktree  ·  1 terminal")
        #expect(results[1].title == "Codex")
        #expect(results[1].subtitleLeading == "feat/filtros")

        // Arrow down selects Codex and announces it; Return opens it and moves the camera to it.
        scene.downArrow()
        #expect(panel.model.selectedTarget == .terminal(filtrosTerm.id.value))
        #expect(scene.announcements.last?.contains("Codex") == true)
        #expect(scene.announcements.last?.contains("feat/filtros") == true)
        scene.pressReturn()
        #expect(scene.canvas.searchPanel == nil)
        #expect(filtrosTerm.isFocused)
        #expect(scene.project.activeAreaFolder == "/wt/filtros")
        #expect(scene.canvas.camera != cameraBeforeSearch)
        #expect(scene.canvas.camera.shows(filtrosTerm.frame, in: scene.canvas.bounds.size))

        // Searching a worktree that is not on canvas yet creates and focuses its area on Return.
        scene.click(scene.canvas.searchButton)
        let panel2 = try #require(scene.canvas.searchPanel)
        panel2.model.query = "timeout"
        #expect(panel2.model.results.map(\.target) == [.worktree(path: "/wt/timeout")])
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
        try #require(await waitUntil { scene.canvas.workspaceBar.projectName == "pagamentos" })
    }

    @Test func `search handles accents, Unicode forms, clean names, no results and clear button`() async throws {
        let git = MapSearchGit()
        let hostileBranch = "feat/relato\u{0301}rio\u{07}\u{1B}[31m-ac\u{0327}a\u{0303}o"
        git.set(.repository([
            Worktree(path: projectFolder, branch: "main", commit: sampleCommit, isMain: true, isCurrent: true),
            Worktree(path: "/wt/rel", branch: hostileBranch, commit: sampleCommit),
        ], .complete), for: projectFolder)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleWorktrees()

        scene.click(scene.canvas.searchButton)
        let panel = try #require(scene.canvas.searchPanel)

        // Precomposed query matches decomposed branch name and strips control characters.
        panel.model.query = "RELATÓRIO AÇÃO"
        let match = try #require(panel.model.results.first)
        #expect(match.target == .worktree(path: "/wt/rel"))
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

        // Open search, type and navigate arrows, press Esc -> camera, focus and active area stay intact, nothing typed in shell.
        scene.click(scene.canvas.searchButton)
        let p1 = try #require(scene.canvas.searchPanel)
        scene.key("x")
        p1.model.query = "filtros"
        scene.downArrow()
        scene.esc()
        #expect(scene.canvas.searchPanel == nil)
        #expect(scene.canvas.camera == savedCamera)
        #expect(scene.project.activeAreaFolder == savedArea)
        #expect(terminal.isFocused)
        #expect(scene.service.shells[0].typed.isEmpty)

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
        let scene = Scene()
        await scene.controller.start()
        let terminal = try await scene.open(at: 100, 120)

        // Enlarged terminal hides search button and zoom controls (with map button) and blocks opening both panels.
        scene.click(terminal.enlargeButton)
        try #require(scene.canvas.enlarged === terminal)
        #expect(scene.canvas.searchButton.isHidden && scene.canvas.zoomControls.isHidden)
        #expect(!scene.controller.openSearchPanel())
        #expect(!scene.controller.openMapPanel())
        scene.click(scene.canvas.exitButton)
        try #require(scene.canvas.enlarged == nil)
        #expect(!scene.canvas.searchButton.isHidden)

        // Opening a dialog closes search and prevents reopening search or map over the question.
        scene.click(scene.canvas.searchButton)
        try #require(scene.canvas.searchPanel != nil)
        scene.service.shells[0].inForeground = .program(name: "sleep", agent: nil)
        scene.click(terminal.closeButton)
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

        let tMain = try await scene.open(at: 80, 100)
        scene.project.choose(wtFiltros)
        let filtrosArea = try #require(scene.controller.document.areas.first { $0.folder == "/wt/filtros" })
        let filtrosShown = scene.canvas.shown(filtrosArea.frame)
        let tFiltros = try await scene.open(
            in: CGRect(x: filtrosShown.minX + 20, y: filtrosShown.minY + 20, width: 320, height: 220)
        )
        let beforePositions = Dictionary(uniqueKeysWithValues: scene.controller.document.nodes.map { ($0.id, $0.frame) })

        // Open map from the map icon in the zoom bar.
        scene.click(scene.canvas.zoomControls.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.branches.map(\.title) == ["feat/filtros", "fix/timeout", "main"])
        #expect(map.model.branches.first(where: \.isActive)?.title == "feat/filtros")
        #expect(map.model.terminals.count == 2)
        #expect(map.model.areas.contains(where: \.isActive))

        // Esc closes map preserving camera and focus.
        let camBeforeEsc = scene.canvas.camera
        scene.esc()
        #expect(scene.canvas.mapPanel == nil)
        #expect(scene.canvas.camera == camBeforeEsc && tFiltros.isFocused)

        // X (onClose) closes map preserving camera.
        scene.click(scene.canvas.zoomControls.mapButton)
        try #require(scene.canvas.mapPanel).model.onClose()
        #expect(scene.canvas.mapPanel == nil && scene.canvas.camera == camBeforeEsc)

        // Selecting main via arrows + Return jumps to main without moving any terminal.
        scene.click(scene.canvas.zoomControls.mapButton)
        let map2 = try #require(scene.canvas.mapPanel)
        scene.downArrow() // fix/timeout
        scene.downArrow() // main
        #expect(map2.model.selectedID == projectFolder)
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
        let first = try await scene.open(in: CGRect(x: 80, y: 120, width: 300, height: 200))

        scene.click(scene.canvas.zoomControls.mapButton)
        let map = try #require(scene.canvas.mapPanel)
        #expect(map.model.terminals.count == 1)
        let initialFrame = try #require(map.model.terminals.first).frame

        // Create a second terminal on the left side while map stays open on the bottom right.
        let second = try await scene.open(in: CGRect(x: 80, y: 420, width: 300, height: 200))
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

        emptyScene.click(emptyScene.canvas.zoomControls.mapButton)
        let emptyMap = try #require(emptyScene.canvas.mapPanel)
        emptyScene.window.layoutIfNeeded()
        #expect(emptyMap.model.branchContent == .noRepository)
        #expect(emptyMap.model.areas.isEmpty && emptyMap.model.terminals.isEmpty)
        #expect(emptyScene.canvas.bounds.contains(emptyMap.frame))
        #expect(emptyMap.frame.maxY < emptyScene.canvas.zoomControls.frame.minY)

        emptyScene.click(emptyScene.canvas.searchButton)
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

        reopened.click(reopened.canvas.zoomControls.mapButton)
        let manyMap = try #require(reopened.canvas.mapPanel)
        reopened.window.layoutIfNeeded()
        #expect(manyMap.model.branches.count == 26)
        #expect(reopened.canvas.bounds.contains(manyMap.frame))
        #expect(manyMap.frame.minY >= Metrics.MapPanel.topMargin)
        let minimapLayout = manyMap.model.layout(in: CGSize(width: 331, height: Metrics.MapPanel.mapHeight))
        #expect(minimapLayout.areas.count == 2)
        for area in minimapLayout.areas {
            #expect(area.frame.width >= Metrics.MapPanel.mapMinArea.width)
            #expect(area.frame.height >= Metrics.MapPanel.mapMinArea.height)
        }
    }
}
