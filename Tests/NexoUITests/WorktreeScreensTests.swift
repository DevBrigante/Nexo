import AppKit
import NexoCanvas
@testable import NexoProtocol
@testable import NexoService
@testable import NexoUI
import Testing

private let detachedCommit = "aef1b28" + String(repeating: "0", count: 33)
private let homePath = "/private/tmp"

private final class ScreenGit: @unchecked Sendable {
    private let lock = NSLock()
    private var _reports: [String: WorktreeReport] = [:]
    private var _folderReports: [String: FolderReport] = [:]
    private var _readings = 0
    private var _isHeld = false
    private var _branches: [String: String] = [:]

    var readings: Int { lock.withLock { _readings } }
    var isHeld: Bool {
        get { lock.withLock { _isHeld } }
        set { lock.withLock { _isHeld = newValue } }
    }

    func set(_ report: WorktreeReport, for folder: String) { lock.withLock { _reports[folder] = report } }
    func setFolder(_ report: FolderReport, for folder: String) { lock.withLock { _folderReports[folder] = report } }
    func setBranch(_ branch: String, for folder: String) { lock.withLock { _branches[folder] = branch } }

    func service() -> TestService {
        TestService(
            git: LocalGit(timeout: .seconds(30)) { [self] folder in lock.withLock { _branches[folder] } },
            inspectFolder: { [self] folder, _ in
                if let custom = lock.withLock({ _folderReports[folder] }) { return custom }
                let report = lock.withLock { _reports[folder] }
                switch report {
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
                lock.withLock { _readings += 1 }
                while isHeld { try? await Task.sleep(for: .milliseconds(10)) }
                return lock.withLock { _reports[folder] ?? .noRepository }
            }
        )
    }
}

private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

@MainActor
private extension Scene {
    var project: CanvasController { window.controller! }
    func settleReadings() async throws { try #require(await waitUntil { !self.project.worktrees.isReading }) }
    func areaView(_ id: UUID?) -> AreaView? { canvas.areaViews.first { $0.areaID == id } }
    func downArrow() { key(String(UnicodeScalar(NSDownArrowFunctionKey)!), [.function, .numericPad], code: 125) }
    func upArrow() { key(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.function, .numericPad], code: 126) }
    func pressReturn() { key("\r", code: 36) }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct WorktreeScreensTests {
    // MARK: S1 · Order, subtitles, panel switch and "Neste projeto"

    @Test func `list order, subtitles, panel switch, Neste projeto, filter and single worktree`() async throws {
        let git = ScreenGit()
        let app = Workspace(id: Scene.project, folder: homePath)
        let single = Workspace(id: UUID(), folder: "/other/single")
        let worktrees = [
            Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true),
            Worktree(path: "/wt/beta", branch: "Beta", commit: detachedCommit),
            Worktree(path: "/wt/alfa", branch: "alfa", commit: detachedCommit),
            Worktree(path: "/wt/rev-b", branch: nil, commit: detachedCommit),
            Worktree(path: "/wt/rev-a", branch: nil, commit: detachedCommit),
        ]
        git.set(.repository(worktrees, .complete), for: homePath)
        git.set(
            .repository([Worktree(path: single.folder, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true)], .complete),
            for: single.folder
        )

        let scene = Scene(service: git.service(), projects: [app, single])
        await scene.controller.start()
        try await scene.settleReadings()

        // Open Worktrees panel by clicking the bar.
        scene.click(scene.canvas.worktreeBar)
        let wtPanel = try #require(scene.canvas.worktreePanel)
        try await scene.settleReadings()

        #expect(wtPanel.model.worktrees.count == 5)
        // In the order of Git, and the main one at the end.
        #expect(wtPanel.model.worktrees.map(\.path) == ["/wt/beta", "/wt/alfa", "/wt/rev-b", "/wt/rev-a", homePath])
        #expect(wtPanel.model.selectedPath == homePath)
        #expect(wtPanel.model.worktrees.map(WorktreePresentation.title) == ["Beta", "alfa", "aef1b28", "aef1b28", "main"])
        #expect(wtPanel.model.worktrees.map { WorktreePresentation.subtitle(of: $0, isOnly: false) } == [
            "beta", "alfa", "Sem branch ativa  ·  rev-b", "Sem branch ativa  ·  rev-a", "Branch principal  ·  tmp",
        ])

        // Alone, the main one says it with fewer words.
        #expect(WorktreePresentation.subtitle(of: worktrees[0], isOnly: true) == "Principal  ·  tmp")

        // Opening projects panel closes Worktrees panel and shows "Neste projeto" with the same rows, without the main one.
        scene.click(scene.canvas.workspaceBar)
        #expect(scene.canvas.worktreePanel == nil)
        let wsPanel = try #require(scene.canvas.workspacePanel)
        #expect(wsPanel.model.showsWorktrees)
        #expect(wsPanel.model.worktrees.map(\.path) == ["/wt/beta", "/wt/alfa", "/wt/rev-b", "/wt/rev-a"])

        // Arrow down moves past both projects into "Neste projeto".
        #expect(wsPanel.model.selectedID == app.id)
        scene.downArrow()
        #expect(wsPanel.model.selectedID == single.id)
        scene.downArrow()
        #expect(wsPanel.model.selectedID == nil && wsPanel.model.selectedWorktreePath == "/wt/beta")
        scene.downArrow()
        #expect(wsPanel.model.selectedWorktreePath == "/wt/alfa")

        // Typing a filter hides "Neste projeto".
        wsPanel.model.query = "tmp"
        #expect(!wsPanel.model.showsWorktrees)
        wsPanel.model.clearFilter()
        #expect(wsPanel.model.showsWorktrees)

        // Pressing Return on a worktree in "Neste projeto" closes the panel and goes to its area.
        for _ in 0..<3 { scene.downArrow() }
        #expect(wsPanel.model.selectedWorktreePath == "/wt/alfa")
        scene.pressReturn()
        #expect(scene.canvas.workspacePanel == nil)
        #expect(scene.controller.document.areas.map(\.folder) == ["/wt/alfa"])
        #expect(scene.project.activeAreaFolder == "/wt/alfa")
        #expect(scene.canvas.worktreeBar.label == "alfa")

        // The panel of the projects says the branch of the area in use, and of the project when it is the one in use.
        try #require(await waitUntil { scene.controller.list.workspace(app.id)?.branch == "main" })
        func subtitle() throws -> String {
            scene.click(scene.canvas.workspaceBar)
            defer { scene.esc() }
            let model = try #require(scene.canvas.workspacePanel).model
            return model.subtitle(of: try #require(model.list.workspace(app.id)))
        }
        #expect(try subtitle().hasPrefix("alfa  ·  "))
        for (folder, label) in [("/wt/rev-a", WorkspacePanelModel.detachedHead), (homePath, "main")] {
            let worktree = try #require(worktrees.first { $0.path == folder })
            scene.click(scene.canvas.workspaceBar)
            try #require(scene.canvas.workspacePanel).model.onSelectWorktree(worktree)
            #expect(try subtitle().hasPrefix("\(label)  ·  "))
        }

        // Switching to a project with nothing but its main worktree hides "Neste projeto".
        await scene.controller.enter(single.id)
        try await scene.settleReadings()
        scene.click(scene.canvas.workspaceBar)
        let singlePanel = try #require(scene.canvas.workspacePanel)
        #expect(!singlePanel.model.showsWorktrees)
    }

    @Test func `a new reading keeps the row the arrows chose, and Return goes to it`() async throws {
        let git = ScreenGit()
        git.set(.repository([
            Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true),
            Worktree(path: "/wt/busca", branch: "feat/busca", commit: detachedCommit),
            Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: detachedCommit),
        ], .complete), for: homePath)
        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleReadings()
        let terminal = try await scene.open(at: 100, 100)
        try #require(terminal.isFocused)

        git.isHeld = true
        scene.click(scene.canvas.worktreeBar)
        let model = try #require(scene.canvas.worktreePanel?.model)
        try #require(scene.project.worktrees.isReading && model.selectedPath == homePath)
        scene.upArrow()
        scene.upArrow()
        #expect(model.selectedPath == "/wt/busca")
        git.isHeld = false
        try await scene.settleReadings()
        #expect(model.selectedPath == "/wt/busca")
        scene.pressReturn()
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.worktreeBar.label == "feat/busca")
        #expect(scene.controller.document.areas.map(\.folder) == ["/wt/busca"])
        #expect(scene.project.activeAreaFolder == "/wt/busca" && !terminal.isFocused)
        // The name alone does not tell two worktrees with the same start of a commit apart.
        #expect(scene.announcements == ["feat/exportar, exportar", "feat/busca, busca"])
        scene.click(scene.canvas.workspaceBar)
        scene.downArrow()
        #expect(scene.announcements.last == "feat/busca, busca")
    }

    @Test func `a canvas that gave its place to another one leaves the memory`() async throws {
        let scene = Scene()
        weak var before = scene.window.controller
        try #require(before != nil)
        // The list of projects says which one comes first, and a canvas is made for it.
        await scene.controller.start()
        #expect(scene.window.controller != nil && before == nil)
    }

    @Test func `Return goes only to a row in view, and skips what cannot be chosen`() {
        let main = Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true)
        let gone = Worktree(path: "/wt/a", branch: "a", commit: detachedCommit, folder: .missing)
        let other = Worktree(path: "/wt/b", branch: "b", commit: detachedCommit)
        var chosen: [String] = []
        let model = WorktreePanelModel(
            theme: .light, report: .repository([main, other, gone], .complete), isReading: false, activeFolder: nil,
            onCanvasFolders: [], onSelect: { chosen.append($0.path) }, onRetry: {}, onClose: {}
        )
        #expect(model.selectedPath == homePath)
        model.moveSelection(delta: -1)
        #expect(model.selectedPath == other.path)
        // The list went away from it. The first Return brings it back, and the second one goes to it.
        model.rowMoved(other.path, isInView: false)
        let scroll = model.scroll
        model.confirmSelection()
        #expect(chosen.isEmpty && model.scroll != scroll && model.scroll.path == other.path)
        model.confirmSelection()
        #expect(chosen == [other.path])
        // The chosen row is gone, and the selection goes back to the one in use.
        model.report = .repository([main, gone], .complete)
        #expect(model.selectedPath == homePath)
    }

    @Test func `in a low window the rows are smaller, the list ends in half of one, and "Nova worktree" stays below it`() {
        let main = Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true)
        func model(_ count: Int) -> WorktreePanelModel {
            let others = (0..<count).map { Worktree(path: "/wt/\($0)", branch: "b\($0)", commit: detachedCommit) }
            let model = WorktreePanelModel(
                theme: .light, report: .repository(others + [main], .complete), isReading: false, activeFolder: nil,
                onCanvasFolders: [], onSelect: { _ in }, onRetry: {}, onClose: {}
            )
            model.canCreate = true
            return model
        }
        // What is above the rows, the line, `Nova worktree` and what is below it.
        let few = model(2), around: CGFloat = 10 + 17 + 48 + 10
        #expect(few.height(in: 1000, isCompact: true) == around + 48 * 3)
        #expect(few.height(in: 1000, isCompact: false) == few.desiredHeight(isCompact: false))
        #expect(!few.hasFixedCreate)
        few.isCompact = true
        #expect(few.hasFixedCreate && few.desiredHeight == around + 48 * 3)
        let many = model(20)
        for room in stride(from: around + 80, through: around + 48 * 21 - 1, by: 7) {
            let height = many.height(in: room, isCompact: true), rows = (height - around) / 48
            #expect(height <= room && room - height < 48 && rows - rows.rounded(.down) == 0.5, "\(room)")
        }
        // Without one the last row goes up to the end.
        many.canCreate = false
        #expect(many.height(in: 10 + 48 * 4, isCompact: true) == 10 + 48 * 3.5)
        #expect(many.height(in: 300, isCompact: false) == 300)
        #expect([0, 20].map { ListMove.height(in: $0, rows: 4, of: 48) } == [0, 20])
    }

    @Test func `the X of the list comes with the keyboard, and without Git it is always there`() {
        let other = Worktree(path: "/wt/b", branch: "b", commit: detachedCommit)
        func model(_ report: WorktreeReport?, isReading: Bool = false) -> WorktreePanelModel {
            WorktreePanelModel(
                theme: .light, report: report, isReading: isReading, activeFolder: nil, onCanvasFolders: [],
                onSelect: { _ in }, onRetry: {}, onClose: {}
            )
        }
        for model in [model(.repository([other], .complete)), model(.unreadable), model(nil, isReading: true)] {
            #expect(!model.showsClose && model.focusOrder.last == .close)
            model.moveFocus(step: -1)
            #expect(model.focus == .close && model.showsClose && model.showsFocusRing)
            // A click takes the ring away, and not what it may be on.
            model.hideFocusRing()
            #expect(model.showsClose)
            model.moveFocus(step: 1)
            #expect(model.showsClose == (model.focusOrder == [.close]))
        }
        #expect(model(.noRepository).showsClose)
    }

    @Test func `the arrows leave the chosen row out of what fades at the end of a list`() {
        let rows = ["a", "b", "c", "d"]
        #expect(ListMove.target(from: "a", to: "b", in: rows) == "c" && ListMove.target(from: "c", to: "d", in: rows) == "d")
        #expect(ListMove.target(from: "d", to: "c", in: rows) == "c" && ListMove.target(from: "a", to: "a", in: rows) == "a")
        #expect(ListMove.target(from: nil, to: "b", in: rows) == "b" && ListMove.target(from: "a", to: "z", in: rows) == "z")
    }

    @Test func `the last row makes another worktree, and the panel has room for it`() {
        let main = Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true)
        let other = Worktree(path: "/wt/b", branch: "b", commit: detachedCommit)
        var created = 0, chosen: [String] = []
        func model(_ worktrees: [Worktree]) -> WorktreePanelModel {
            let model = WorktreePanelModel(
                theme: .light, report: .repository(worktrees, .complete), isReading: false, activeFolder: nil,
                onCanvasFolders: [], onSelect: { chosen.append($0.path) }, onRetry: {}, onClose: {}
            )
            model.onCreate = { created += 1 }
            return model
        }
        for (worktrees, height) in [([main], 60), ([main, other], 77)] as [([Worktree], CGFloat)] {
            let model = model(worktrees), before = model.desiredHeight
            model.canCreate = true
            #expect(model.desiredHeight == before + height)
        }

        let model = model([main, other])
        model.canCreate = true
        #expect(model.selectedPath == homePath)
        model.moveSelection(delta: 5)
        #expect(model.selectedPath == WorktreePanelModel.createRow)
        model.rowMoved(WorktreePanelModel.createRow, isInView: false)
        model.confirmSelection()
        #expect(created == 0)
        model.confirmSelection()
        #expect(created == 1 && chosen.isEmpty)
        // The service went away, and the row with it.
        model.canCreate = false
        #expect(model.selectedPath == homePath && !model.showsCreate)
        model.canCreate = true
        model.report = .noRepository
        #expect(!model.showsCreate)
    }

    @Test(arguments: [(.underway, "Preparando…"), (.unfinished, "Criação interrompida")] as [(Worktree.Creation, String)])
    func `a worktree that is not whole says so, and leads nowhere`(creation: Worktree.Creation, text: String) {
        let worktree = Worktree(
            path: "/wt/exportar", branch: nil, commit: detachedCommit, folder: .missing, creation: creation
        )
        #expect(WorktreePresentation.subtitle(of: worktree, isOnly: false) == text + "  ·  exportar")
        #expect(!WorktreePresentation.isEnabled(worktree, onCanvas: ["/wt/exportar"]))
    }

    @Test(arguments: [
        (.missing, "Pasta movida"), (.volumeMissing, "Disco desconectado"), (.denied, "Sem acesso"),
        (.notResponding, "Pasta indisponível"),
    ] as [(Worktree.Folder, String)])
    func `a row says what is wrong with its folder`(folder: Worktree.Folder, text: String) {
        var worktree = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: detachedCommit, folder: folder)
        #expect(WorktreePresentation.subtitle(of: worktree, isOnly: false) == text + "  ·  exportar")
        #expect(!WorktreePresentation.isEnabled(worktree, onCanvas: []))
        #expect(WorktreePresentation.isEnabled(worktree, onCanvas: ["/wt/exportar"]))
        worktree.branch = nil
        #expect(WorktreePresentation.subtitle(of: worktree, isOnly: false) == text + "  ·  Sem branch ativa  ·  exportar")
    }

    // MARK: S2 · Truncation, hostile names and missing worktree rows

    @Test func `truncated notice, 255-char clean titles, and missing worktree rows disabled until on canvas`() async throws {
        let git = ScreenGit()
        let hostileBranch = "a\u{1B}[31m\u{07}" + String(repeating: "x", count: 300)
        let missing = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: detachedCommit, folder: .missing)
        let normal = Worktree(path: "/wt/long", branch: hostileBranch, commit: detachedCommit)
        let main = Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true)

        var many = [main, normal, missing]
        for i in 3..<200 {
            many.append(Worktree(path: "/wt/w\(i)", branch: "b\(i)", commit: detachedCommit))
        }
        git.set(.repository(many, .truncated), for: homePath)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleReadings()

        scene.click(scene.canvas.worktreeBar)
        let panel = try #require(scene.canvas.worktreePanel)
        #expect(panel.model.worktrees.count == 200)
        #expect(panel.model.content == .list(panel.model.worktrees, truncated: true))
        #expect(WorktreePresentation.truncatedNotice(count: panel.model.worktrees.count) == "Mostrando 200 worktrees.")

        // Control characters stripped and capped at 255 characters.
        let cleanTitle = WorktreePresentation.title(of: normal)
        #expect(!cleanTitle.unicodeScalars.contains { $0.properties.generalCategory == .control })
        #expect(cleanTitle.count == 255)

        // The row of a worktree without its folder and without an area is disabled, and a click does nothing.
        #expect(!panel.model.isEnabled(missing))
        panel.model.select(missing)
        #expect(scene.canvas.worktreePanel != nil)
        #expect(scene.controller.document.areas.isEmpty)

        // Once its area is already on the canvas, the same missing worktree row becomes enabled and navigates to it.
        scene.esc()
        let area = CanvasArea(folder: missing.path, branch: "feat/exportar", frame: rect(800, 100, 560, 334))
        let reopened = try await scene.reopen(with: CanvasDocument(id: Scene.project, areas: [area]))
        try await reopened.settleReadings()
        reopened.click(reopened.canvas.worktreeBar)
        let panelWithArea = try #require(reopened.canvas.worktreePanel)
        #expect(panelWithArea.model.isEnabled(missing))
        panelWithArea.model.select(missing)
        #expect(reopened.canvas.worktreePanel == nil)
        #expect(reopened.controller.document.activeArea == area.id)
    }

    // MARK: S4 · No Git, zero commits, loading, unreadable and retry

    @Test func `no git, no commits, loading, unreadable with retry and preserving previous list`() async throws {
        let git = ScreenGit()
        let plain = Workspace(id: UUID(), folder: "/plain/projeto")
        let emptyRepo = Workspace(id: UUID(), folder: "/empty/repo")
        let broken = Workspace(id: UUID(), folder: "/broken/pasta-projeto")
        let withHistory: Workspace = {
            var workspace = Workspace(id: UUID(), folder: "/broken/com-branch")
            workspace.usesGit = true
            workspace.branch = "feat/salva"
            return workspace
        }()

        git.set(.noRepository, for: plain.folder)
        git.set(
            .repository([Worktree(path: emptyRepo.folder, branch: "main", commit: String(repeating: "0", count: 40), isMain: true, isCurrent: true)], .complete),
            for: emptyRepo.folder
        )
        git.setFolder(.ready(path: emptyRepo.folder, git: .repository(branch: "main", hasCommits: false, firstCommit: nil)), for: emptyRepo.folder)
        git.set(.unreadable, for: broken.folder)
        git.set(.unreadable, for: withHistory.folder)

        let scene = Scene(service: git.service(), projects: [plain, emptyRepo, broken, withHistory])
        await scene.controller.start()
        try await scene.settleReadings()

        // (a) No Git
        #expect(scene.canvas.worktreeBar.label == "Sem Git")
        scene.click(scene.canvas.worktreeBar)
        #expect(scene.canvas.worktreePanel?.model.content == .noRepository)
        #expect(scene.canvas.worktreePanel?.frame == rect(724, 62, 380, 98))
        scene.esc()

        // (b) Zero commits
        await scene.controller.enter(emptyRepo.id)
        try await scene.settleReadings()
        #expect(scene.canvas.worktreeBar.label == "main")
        #expect(await waitUntil { scene.canvas.emptyCanvasView.footnote.text == "Faça o primeiro commit para criar uma worktree." })
        scene.click(scene.canvas.worktreeBar)
        #expect(scene.canvas.worktreePanel?.model.worktrees.map(\.branch) == ["main"])
        scene.esc()

        // (c) First reading in progress
        git.isHeld = true
        await scene.controller.enter(broken.id)
        scene.click(scene.canvas.worktreeBar)
        #expect(scene.canvas.worktreePanel?.model.content == .loading)

        // (d) Unreadable without previous list -> shows folder name (never "Sem Git"), retry works once Git recovers
        git.isHeld = false
        try await scene.settleReadings()
        #expect(scene.canvas.worktreePanel?.model.content == .unreadable)
        #expect(scene.canvas.worktreeBar.label == "pasta-projeto")

        let recovered = [
            Worktree(path: broken.folder, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true),
            Worktree(path: "/wt/a", branch: "feat/a", commit: detachedCommit),
            Worktree(path: "/wt/b", branch: "feat/b", commit: detachedCommit),
        ]
        git.set(.repository(recovered, .complete), for: broken.folder)
        scene.canvas.worktreePanel?.model.onRetry()
        try await scene.settleReadings()
        #expect(scene.canvas.worktreePanel?.model.worktrees.count == 3)
        #expect(scene.canvas.worktreeBar.label == "main")
        #expect(scene.project.onCanvasAreaFolders.isEmpty)

        // (e) Unreadable after a good list keeps the 3 rows.
        git.set(.unreadable, for: broken.folder)
        scene.esc()
        scene.click(scene.canvas.worktreeBar)
        try await scene.settleReadings()
        #expect(scene.canvas.worktreePanel?.model.worktrees.count == 3)
        scene.esc()

        // Unreadable with a previously known branch keeps that branch in the bar (never "Sem Git").
        await scene.controller.enter(withHistory.id)
        try await scene.settleReadings()
        #expect(scene.canvas.worktreeBar.label == "feat/salva")
    }

    // MARK: S6, S7, S9 · Empty area, stroke highlight, bounds tracking and "Mostrar os N itens"

    @Test func `empty area visuals, stroke highlight, bounds follow move resize close, and Show N items counts empty areas`() async throws {
        let git = ScreenGit()
        let main = Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true)
        let exportar = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: detachedCommit)
        git.set(.repository([main, exportar], .complete), for: homePath)
        git.setBranch("main", for: homePath)
        git.setBranch("feat/exportar", for: exportar.path)

        let scene = Scene(service: git.service())
        await scene.controller.start()
        try await scene.settleReadings()

        #expect(!scene.canvas.emptyCanvasView.isHidden && scene.canvas.areaViews.isEmpty)
        #expect(scene.canvas.worktreeBar.label == "main")

        // Choose feat/exportar -> its empty area takes the place of the hint of an empty canvas.
        scene.click(scene.canvas.worktreeBar)
        try await scene.settleReadings()
        scene.canvas.worktreePanel?.model.select(exportar)
        let areaID = try #require(scene.controller.document.areas.first?.id)
        let emptyAreaView = try #require(scene.areaView(areaID))
        #expect(scene.canvas.emptyCanvasView.isHidden)
        #expect(emptyAreaView.isEmpty && !emptyAreaView.pathLabel.isHidden)
        #expect(emptyAreaView.isHighlighted && emptyAreaView.titleLabel.text == "feat/exportar")
        #expect(scene.canvas.worktreeBar.label == "feat/exportar")

        // No project label while project area has no terminals.
        #expect(scene.areaView(nil) == nil)

        // Activating the terminal tool hides the path inside the empty area.
        scene.pickTool()
        #expect(emptyAreaView.pathLabel.isHidden && emptyAreaView.isEmpty)
        scene.esc()
        #expect(!emptyAreaView.pathLabel.isHidden)

        // Draw a terminal inside feat/exportar -> the box disappears, bounds match terminal.
        let areaOrigin = emptyAreaView.areaFrame.origin
        let firstRect = rect(areaOrigin.x + 20, areaOrigin.y + 20, 300, 200)
        scene.drawArea(firstRect)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        let updatedView = try #require(scene.areaView(areaID))
        #expect(!updatedView.isEmpty && updatedView.pathLabel.isHidden)
        #expect(updatedView.areaFrame == firstRect)

        // Draw a second terminal inside feat/exportar -> bounds become the union.
        let secondRect = rect(areaOrigin.x + 360, areaOrigin.y + 80, 300, 200)
        scene.drawArea(secondRect)
        try #require(await waitUntil { scene.canvas.frameViews.count == 2 })
        #expect(scene.areaView(areaID)?.areaFrame == firstRect.union(secondRect))

        // Close first terminal -> bounds shrink to second.
        let first = scene.canvas.frameViews[0], second = scene.canvas.frameViews[1]
        scene.click(first.closeButton)
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        #expect(scene.areaView(areaID)?.areaFrame == secondRect)

        // Close last terminal -> area returns empty (560x334) at the last terminal's origin.
        scene.click(second.closeButton)
        try #require(await waitUntil { scene.canvas.frameViews.isEmpty })
        let backEmpty = try #require(scene.areaView(areaID))
        #expect(backEmpty.isEmpty && backEmpty.areaFrame == rect(secondRect.minX, secondRect.minY, 560, 334))

        // Open a project terminal, then scroll far away: "Mostrar os 2 itens do canvas" counts empty area + terminal.
        scene.project.choose(main)
        scene.drawArea(rect(100, 100, 300, 200))
        try #require(await waitUntil { scene.canvas.frameViews.count == 1 })
        // The area of the project now has a terminal -> its label appears and is blue (active).
        let projectLabel = try #require(scene.areaView(nil))
        #expect(projectLabel.isHighlighted && !backEmpty.isHighlighted)

        // Starting a stroke over the inactive empty area turns its label blue too, without changing the bar.
        scene.canvas.request(.fitAll)
        let emptyPoint = scene.canvas.shown(backEmpty.areaFrame).origin
        scene.pickTool()
        scene.mouse(.leftMouseDown, emptyPoint.x + 20, emptyPoint.y + 20)
        #expect(scene.areaView(areaID)?.isHighlighted == true && scene.areaView(nil)?.isHighlighted == true)
        #expect(scene.canvas.worktreeBar.label == "main")
        // Click without dragging resets the highlight back to active area.
        scene.mouse(.leftMouseUp, emptyPoint.x + 20, emptyPoint.y + 20)
        #expect(scene.areaView(nil)?.isHighlighted == true && scene.areaView(areaID)?.isHighlighted == false)
        scene.esc()

        // Pan away so both the terminal and the empty area are out of view.
        scene.scroll(-5000, -5000)
        try #require(await waitUntil { scene.canvas.showItems != nil })
        #expect(scene.canvas.showItems?.label.text == "Mostrar os 2 itens do canvas")
    }

    // MARK: S11 · Themes, minimum window, long label truncation, zoom, enlargement and accessibility

    @Test(arguments: Theme.allCases)
    func `bar, panel, labels, themes, minimum window, zoom, enlargement and accessibility`(theme: Theme) async throws {
        let git = ScreenGit()
        let longBranch = "feature/" + String(repeating: "nome-muito-longo-", count: 7)
        try #require(longBranch.count > 120)
        let main = Worktree(path: homePath, branch: "main", commit: detachedCommit, isMain: true, isCurrent: true)
        let exportar = Worktree(path: "/wt/exportar", branch: "feat/exportar", commit: detachedCommit)
        let longWT = Worktree(path: "/wt/longo", branch: longBranch, commit: detachedCommit)
        var list = [main, exportar, longWT]
        for i in 1...27 { list.append(Worktree(path: "/wt/extra-\(i)", branch: "feat/extra-\(i)", commit: detachedCommit)) }
        git.set(.repository(list, .complete), for: homePath)

        let scene = Scene(service: git.service())
        scene.window.appearance = NSAppearance(named: theme == .light ? .aqua : .darkAqua)
        await scene.controller.start()
        try await scene.settleReadings()

        // One terminal in the area of the project, and feat/exportar is the active one.
        _ = try await scene.open(at: 100, 120)
        scene.project.choose(longWT)
        scene.project.choose(exportar)
        #expect(scene.controller.document.areas.map(\.folder) == [longWT.path, exportar.path])

        let tokens = Tokens.of(theme)
        let exportingID = try #require(scene.controller.document.areas.first { $0.folder == exportar.path }?.id)
        let longID = try #require(scene.controller.document.areas.first { $0.folder == longWT.path }?.id)

        // Check bar and panel geometry in both 1120×780 and 640×480.
        for size in [Metrics.window, Metrics.minWindow] {
            scene.window.setContentSize(size)
            scene.window.layoutIfNeeded()
            let bar = scene.canvas.worktreeBar
            // What it shows ends 22 points before the window, or 18 in a narrow one, and it takes clicks 12 points around it.
            let isNarrow = size == Metrics.minWindow
            #expect(bar.frame.maxX == size.width - (isNarrow ? 6 : 10) && bar.frame.minY == (isNarrow ? 7 : 11))
            #expect(bar.frame.height == 46)
            #expect(scene.canvas.workspaceStrip.frame.maxX < bar.frame.minX)

            scene.click(bar)
            scene.window.layoutIfNeeded()
            let panel = try #require(scene.canvas.worktreePanel)
            #expect(scene.canvas.bounds.contains(panel.frame))
            #expect(panel.frame.minY > bar.frame.maxY && panel.frame.maxX == size.width - 16)
            scene.esc()
        }

        // Dismiss by X, Esc and click outside without changing active area. SwiftUI does not take clicks in a window that
        // never appeared: `PanelAccessibilityTests` presses the X.
        scene.click(scene.canvas.worktreeBar)
        scene.canvas.worktreePanel?.model.onClose()
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.worktreeBar.label == "feat/exportar")

        scene.click(scene.canvas.worktreeBar)
        scene.esc()
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.worktreeBar.label == "feat/exportar")

        scene.click(scene.canvas.worktreeBar)
        scene.click(at: CGPoint(x: 120, y: scene.canvas.bounds.midY))
        #expect(scene.canvas.worktreePanel == nil && scene.canvas.worktreeBar.label == "feat/exportar")

        // Active label is blue, others are gray (including main).
        let activeArea = try #require(scene.areaView(exportingID))
        let projectArea = try #require(scene.areaView(nil))
        let longArea = try #require(scene.areaView(longID))
        #expect(activeArea.titleLabel.color == tokens.blue.ns)
        #expect(projectArea.titleLabel.color == tokens.secondary.ns)
        #expect(longArea.titleLabel.color == tokens.secondary.ns)

        // Long branch name truncated in the middle within area width; full text kept for accessibility.
        longArea.layoutSubtreeIfNeeded()
        #expect(longArea.titleLabel.text.contains("…"))
        #expect(longArea.titleLabel.naturalWidth <= longArea.titleLabel.frame.width)
        #expect(longArea.titleLabel.accessibleText == longBranch)

        // Clicking a label does not change the active area.
        scene.window.setContentSize(Metrics.window)
        scene.canvas.request(.fitAll)
        scene.window.layoutIfNeeded()
        let projectLabelPoint = scene.canvas.convert(CGPoint(x: 40, y: 10), from: projectArea)
        try #require(scene.canvas.desk.contains(projectLabelPoint))
        scene.click(at: projectLabelPoint)
        #expect(scene.controller.document.activeArea == exportingID)

        // Labels scale with zoom (42%).
        scene.pinch(to: 0.42, at: CGPoint(x: 500, y: 400))
        scene.window.layoutIfNeeded()
        let label = scene.canvas.convert(activeArea.titleLabel.bounds, from: activeArea.titleLabel)
        #expect(abs(label.height - activeArea.titleLabel.bounds.height * 0.42) < 1)

        // Accessibility on bar reports the branch.
        #expect(scene.canvas.worktreeBar.accessibilityLabel() == "feat/exportar")

        // Enlarging hides the worktree bar.
        scene.canvas.request(.actualSize)
        scene.project.choose(main)
        scene.window.layoutIfNeeded()
        let frameView = try #require(scene.canvas.frameViews.first)
        scene.click(frameView.enlargeButton)
        #expect(scene.canvas.enlarged === frameView && scene.canvas.worktreeBar.isHidden)
        scene.click(scene.canvas.exitButton)
        #expect(scene.canvas.enlarged == nil && !scene.canvas.worktreeBar.isHidden)

        // Welcome screen hides the worktree bar.
        let emptyScene = Scene(service: git.service(), projects: nil)
        await emptyScene.controller.start()
        #expect(emptyScene.canvas.welcomeView != nil && emptyScene.canvas.worktreeBar.isHidden)
    }
}
