import AppKit
import NexoCanvas
import NexoProtocol

/// The projects the person opened, and which one is on the screen. Going to another stops nothing: the programs live in the
/// service, and each project keeps its own camera and places.
@MainActor
final class WorkspaceController {
    struct Environment {
        /// See `ServiceConnection`.
        var connect: @Sendable () async throws -> Channel
        /// Where the window keeps its files.
        var base: URL
        var home: String
        var clipboard: any Clipboard
        var folderPicker: any FolderPicker
        var revealFolder: @MainActor (String) -> Void = {
            NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: $0)])
        }
        var timeout: Duration = .seconds(5)
        var openingDelay: Duration = .milliseconds(300)
        var noticeDuration: Duration = .seconds(5)
    }

    let connection: ServiceConnection
    private let canvasView: CanvasView
    private let environment: Environment
    private let notices: NoticeBoard
    private let file: WorkspaceFile
    private(set) var list = WorkspaceList()
    /// What is in the file. `nil` while it does not have a good list.
    private var savedList: WorkspaceList?
    private var newerList = false
    /// Of the projects already visited in this connection.
    private var canvases: [UUID: CanvasController] = [:]
    /// The project on the screen. Until `start` reads the list, the one in the home folder.
    private lazy var active = canvas(of: Workspace(id: NexoApp.homeProject, folder: environment.home))
    /// False while `firstLaunch` or `recentOnly` is on the screen instead of a project canvas.
    private var isShowingProject = false
    /// Projects whose Git repository has no commits yet.
    private var noCommits: Set<UUID> = []
    /// Counts the choices, to know the last one.
    private var choice = 0
    private var isPicking = false
    /// Projects on the screen whose folder macOS did not let Nexo read. The person hears about each one once.
    private var saidDenied: Set<UUID> = []
    private var panelModel: WorkspacePanelModel?
    private var panelTask: Task<Void, Never>?
    private weak var focusedBeforePanel: TerminalFrameView?
    private var openingTask: Task<Void, Never>?

    init(canvasView: CanvasView, environment: Environment) {
        self.canvasView = canvasView
        self.environment = environment
        notices = NoticeBoard(canvasView: canvasView, temporaryDuration: environment.noticeDuration)
        file = WorkspaceFile(base: environment.base)
        connection = ServiceConnection(openChannel: environment.connect, timeout: environment.timeout) { canvasView.theme }
        canvasView.onThemeChange = { [weak connection] _ in connection?.sendTheme() }
        canvasView.onToolActivate = { [weak self] in self?.toolActivated() }
        canvasView.onTogglePanel = { [weak self] in self?.togglePanel() }
        canvasView.onDismissPanel = { [weak self] in self?.closePanel() }
        canvasView.onCancelReading = { [weak self] in self?.cancelReading() }
        connection.onConnect = { [weak self] in self?.connected() }
        connection.onTerminalsChange = { [weak self] in self?.syncWorkspaceUI() }
        connection.onNotice = { [weak self] in self?.receive($0) }
        connection.onFailure = { [notices] in notices.notify($0) }
        notices.onAction = { [weak self] in self?.act(on: $0) }
        active.takeCanvas()
    }

    /// The layout of the project on the screen.
    var document: CanvasDocument { active.document }
    private var activeWorkspaceID: UUID? { isShowingProject ? active.workspace.id : nil }

    /// Goes to the last project used, and looks for the terminals that stayed alive.
    func start() async {
        let readResult = file.read()
        switch readResult {
        case .current(let saved):
            list = saved
            savedList = saved
        case .recovered(previous: let previous?):
            list = previous
        case .newerVersion:
            newerList = true
            notices.notify(.newerList)
        case .missing, .recovered(previous: nil):
            break
        }
        // Before there was a list, this was the only project, and its layout is still under this id.
        if case .missing = readResult, hasLegacyHomeLayout() {
            list.adopt(NexoApp.homeProject, folder: environment.home)
        }
        active.deactivate()
        // The list may have another folder for the one in the home folder.
        canvases = [:]
        if let first = list.workspaces.first {
            openInitial(first)
            _ = await connection.connect()
            await settle()
        } else {
            isShowingProject = false
            showWelcome(.firstLaunch)
            _ = await connection.connect()
            if !newerList, let first = list.workspaces.first {
                openInitial(first)
                await settle()
            }
        }
    }

    private func openInitial(_ workspace: Workspace) {
        isShowingProject = true
        canvasView.show(welcome: nil)
        active = canvas(of: workspace)
        active.activate(growingWindow: true)
        syncWorkspaceUI()
    }

    private func hasLegacyHomeLayout() -> Bool {
        switch LayoutFile(base: environment.base, id: NexoApp.homeProject).read() {
        case .current(let document), .recovered(previous: let document?):
            !document.nodes.isEmpty
        case .missing, .recovered(previous: nil), .newerVersion:
            false
        }
    }

    /// The first project of the app goes through what `enter` does for the others: with a problem in its folder, nothing is
    /// put together, and the layout stays as it is.
    private func settle() async {
        let canvas = active, workspace = canvas.workspace
        if !canvas.isSettled {
            guard let report = await inspect(workspace.folder, .presence), canvas === active, !canvas.isSettled else { return }
            if let problem = FolderProblem(report), !hasTerminals(workspace.id) {
                showRecentOnly()
                return tell(problem, about: workspace)
            }
            canvas.showTerminals()
        }
        syncWorkspaceUI()
        Task { await readGit(of: workspace.id) }
    }

    /// The window is about to close. The terminals stay in the service, and nothing here holds back the exit.
    func shutDown() {
        stopOpeningIndicator()
        closePanel()
        active.restoreGrid()
        canvases.values.forEach { $0.savePending() }
        saveList()
        connection.close()
    }

    /// Goes to this project. Of several choices in a row, the last one counts. With a problem in its folder, and nothing
    /// alive in it, the canvas stays as it is, with the reason on it.
    func enter(_ id: UUID) async {
        choice += 1
        let choice = choice
        stopOpeningIndicator()
        // Without the service, the same.
        guard await connection.connect() != nil, connection.client != nil, choice == self.choice, !isShowing(id),
              let workspace = list.workspace(id)
        else { return }
        if !hasTerminals(id) {
            guard let report = await inspect(workspace.folder, .presence), choice == self.choice else { return }
            if let problem = FolderProblem(report), !hasTerminals(id) { return tell(problem, about: workspace) }
        }
        show(id)
    }

    /// `git` is what is already known of the folder. Without it, the reading comes later, and holds nothing.
    private func show(_ id: UUID, git: GitState? = nil) {
        guard let workspace = list.workspace(id) else { return }
        closePanel()
        notices.dismissTemporary()
        canvasView.show(welcome: nil)
        isShowingProject = true
        // All in the same turn: no key and no text arrives in between.
        active.deactivate()
        active = canvas(of: workspace)
        active.activate()
        active.showTerminals()
        list.touch(id)
        if let git { note(git, of: id) }
        syncWorkspaceUI()
        saveList()
        if git == nil { Task { await readGit(of: id) } }
    }

    private func isShowing(_ id: UUID) -> Bool { isShowingProject && id == active.workspace.id && active.isSettled }

    private func hasTerminals(_ id: UUID) -> Bool { connection.terminals.contains { $0.project == id } }

    // MARK: Welcome and panel

    private func showRecentOnly() {
        isShowingProject = false
        active.deactivate()
        showWelcome(.recentOnly(list.workspaces))
    }

    private func showWelcome(_ mode: WelcomeMode) {
        let model = WelcomeModel(
            mode: mode,
            theme: canvasView.theme,
            home: environment.home,
            onOpenFolder: { [weak self] in
                Task { await self?.chooseFolder() }
            },
            onSelectProject: { [weak self] id in
                Task { await self?.enter(id) }
            }
        )
        canvasView.show(welcome: WelcomeHostView(model: model))
    }

    func togglePanel() {
        if canvasView.workspacePanel != nil { closePanel() } else { openPanel() }
    }

    func openPanel() {
        guard canvasView.canSwitchProject, !list.workspaces.isEmpty else { return }
        focusedBeforePanel = canvasView.frameViews.first(where: \.isFocused)
        let model = WorkspacePanelModel(
            theme: canvasView.theme,
            list: list,
            activeID: activeWorkspaceID,
            home: environment.home,
            onSelect: { [weak self] id in
                self?.closePanel(restoreFocus: false)
                Task { await self?.enter(id) }
            },
            onOpenFolder: { [weak self] in
                self?.closePanel(restoreFocus: false)
                Task { await self?.chooseFolder() }
            },
            onClose: { [weak self] in
                self?.closePanel()
            }
        )
        panelModel = model
        syncPanelState()
        canvasView.show(panel: WorkspacePanelHostView(model: model))

        panelTask?.cancel()
        let workspaces = list.workspaces
        let activeID = activeWorkspaceID
        panelTask = Task { [weak self] in
            guard let self else { return }
            await self.connection.refreshTerminals()
            if let activeID { await self.readGit(of: activeID) }
            await withTaskGroup(of: (UUID, FolderReport?).self) { group in
                for workspace in workspaces {
                    group.addTask { [weak self] in
                        (workspace.id, await self?.inspect(workspace.folder, .presence))
                    }
                }
                for await (id, report) in group {
                    guard !Task.isCancelled, self.panelModel === model else { return }
                    if let report { model.folderBadges[id] = FolderBadge(report) }
                }
            }
        }
    }

    func closePanel(restoreFocus: Bool = true) {
        panelTask?.cancel()
        panelTask = nil
        panelModel = nil
        let previous = focusedBeforePanel
        focusedBeforePanel = nil
        guard canvasView.workspacePanel != nil else { return }
        canvasView.show(panel: nil)
        guard restoreFocus, canvasView.dialog == nil else { return }
        if let previous, previous.window != nil {
            previous.surface.takeKeyboard()
        } else {
            canvasView.window?.makeFirstResponder(canvasView)
        }
    }

    private func toolActivated() {
        guard let activeID = activeWorkspaceID else { return }
        Task { await readGit(of: activeID) }
    }

    private func syncWorkspaceUI() {
        let activeID = activeWorkspaceID
        if let activeID, let workspace = list.workspace(activeID) {
            canvasView.workspaceBar.projectName = workspace.name
            canvasView.newTerminalBranch = WorkspacePanelModel.branchLabel(of: workspace)
            let gitHint: EmptyCanvasView.GitHint
            if workspace.usesGit == false {
                gitHint = .noGit
            } else if workspace.usesGit == true, noCommits.contains(activeID) {
                gitHint = .noCommits
            } else {
                gitHint = .none
            }
            canvasView.emptyCanvasView.show(
                name: workspace.name, folder: workspace.folder, home: environment.home, gitHint: gitHint
            )
        }
        canvasView.workspaceBar.hasOtherRunning = connection.terminals.contains { terminal in
            terminal.project != activeID && terminal.program != nil
        }
        if let welcome = canvasView.welcomeView, case .recentOnly = welcome.model.mode {
            welcome.model.mode = .recentOnly(list.workspaces)
        }
        syncPanelState()
    }

    private func syncPanelState() {
        guard let panelModel else { return }
        panelModel.list = list
        panelModel.activeID = activeWorkspaceID
        var counts: [UUID: Int] = [:]
        var running: Set<UUID> = []
        for terminal in connection.terminals {
            counts[terminal.project, default: 0] += 1
            if terminal.program != nil { running.insert(terminal.project) }
        }
        panelModel.terminalCounts = counts
        panelModel.runningProjects = running
        canvasView.workspacePanel?.place(in: canvasView.bounds)
    }

    // MARK: Folders

    /// The person chooses a folder, which becomes a project. One that already is a project comes to the screen.
    func chooseFolder() async {
        guard let folder = await pick(message: "Escolha a pasta do projeto.", prompt: "Abrir"),
              let report = await read(folder, .git(knownCommit: nil))
        else { return }
        guard case .ready(let path, let git) = report else {
            let problem = report == .denied ? FolderProblem.denied : .cannotOpen
            return ask(problem, project: "", folder: folder) { await $0.chooseFolder() }
        }
        let choice = choice, known = await project(in: path)
        guard choice == self.choice, connection.client != nil else { return }
        if let known, isShowing(known.id) {
            notices.notify(.alreadyOpen(known.name))
            return
        }
        show((known ?? list.open(folder: path)).id, git: git)
    }

    /// The person gave up on the folder being read. Its answer changes nothing.
    func cancelReading() {
        choice += 1
        stopOpeningIndicator()
    }

    /// The person shows where the folder of this project is now. Until the new one proves to be the same project, nothing
    /// changes.
    func locate(_ id: UUID) async {
        guard let workspace = list.workspace(id),
              let folder = await pick(message: "Localize a pasta de \(CleanName.clean(workspace.name)).", prompt: "Localizar"),
              let report = await read(folder, .git(knownCommit: workspace.firstCommit))
        else { return }
        func refuse(_ problem: FolderProblem) {
            ask(problem, project: workspace.name, folder: folder) { await $0.locate(id) }
        }
        guard case .ready(let path, let git) = report else { return refuse(report == .denied ? .denied : .cannotOpen) }
        let choice = choice, owner = await project(in: path)
        guard choice == self.choice, connection.client != nil else { return }
        if let owner, owner.id != id { return refuse(.otherProject) }
        // Without a known commit there is nothing to compare.
        if let commit = workspace.firstCommit {
            switch git {
            case .repository(_, _, firstCommit: commit): break
            case .repository, .none: return refuse(.otherProject)
            case .unreadable, .notChecked: return refuse(.unconfirmed)
            }
        }

        list.relocate(id, to: path)
        canvases[id]?.move(to: path)
        saidDenied.remove(id)
        if isShowing(id) {
            note(git, of: id)
            syncWorkspaceUI()
            saveList()
        } else {
            show(id, git: git)
        }
        notices.notify(.folderLocated(path: path, restored: !canvasView.frameViews.isEmpty))
    }

    private func pick(message: String, prompt: String) async -> String? {
        guard !isPicking, canvasView.dialog == nil, canvasView.openingView == nil else { return nil }
        isPicking = true
        defer { isPicking = false }
        return await environment.folderPicker.pick(message: message, prompt: prompt)
    }

    /// What the service says of a folder the person has just chosen. `nil` without an answer, or if meanwhile the person
    /// chose something else.
    private func read(_ folder: String, _ check: FolderCheck) async -> FolderReport? {
        choice += 1
        let choice = choice
        startOpeningIndicator(for: folder, choice: choice)
        defer { if choice == self.choice { stopOpeningIndicator() } }
        guard await connection.connect() != nil, let report = await inspect(folder, check), choice == self.choice else { return nil }
        return report
    }

    private func startOpeningIndicator(for folder: String, choice: Int) {
        openingTask?.cancel()
        let delay = environment.openingDelay
        openingTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.choice == choice else { return }
            let model = OpeningModel(projectName: Workspace.name(of: folder), theme: self.canvasView.theme) { [weak self] in
                self?.cancelReading()
            }
            self.canvasView.show(opening: OpeningHostView(model: model))
        }
    }

    private func stopOpeningIndicator() {
        openingTask?.cancel()
        openingTask = nil
        canvasView.show(opening: nil)
    }

    /// `nil` when the service is gone, and then the canvas already says so.
    private func inspect(_ folder: String, _ check: FolderCheck) async -> FolderReport? {
        guard let client = connection.client else { return nil }
        let report = try? await client.request(.inspectFolder(folder, check), as: FolderReport.self)
        return connection.client === client ? report : nil
    }

    /// `path` is as on the disk. The list may have the same folder in another way: only the case of a name changed, or it
    /// came through a link. The last name is the same then, and only the service can tell the rest.
    private func project(in path: String) async -> Workspace? {
        if let exact = list.workspace(at: path) { return exact }
        let name = Workspace.name(of: path)
        for candidate in list.workspaces where candidate.name.caseInsensitiveCompare(name) == .orderedSame {
            let report = await inspect(candidate.folder, .git(knownCommit: candidate.firstCommit))
            if case .ready(path, _) = report { return candidate }
        }
        return nil
    }

    /// Reads again the repository of a project that is open.
    private func readGit(of id: UUID) async {
        guard let workspace = list.workspace(id),
              let report = await inspect(workspace.folder, .git(knownCommit: workspace.firstCommit)),
              // The person may have shown another folder meanwhile.
              list.workspace(id)?.folder == workspace.folder
        else { return }
        switch report {
        case .ready(_, let git):
            note(git, of: id)
            // The branch waits for the next change in the list. What identifies the project does not.
            if list.workspace(id)?.firstCommit != workspace.firstCommit { saveList() }
        case .denied:
            note(.unreadable, of: id)
            guard isShowing(id), !hasTerminals(id), canvasView.dialog == nil, saidDenied.insert(id).inserted else { return }
            tell(.denied, about: workspace)
        case .missing, .volumeMissing, .notResponding:
            break
        }
    }

    private func note(_ git: GitState, of id: UUID) {
        switch git {
        case .notChecked: break
        case .none:
            noCommits.remove(id)
            list.update(id, usesGit: false, branch: nil, firstCommit: nil)
        case .unreadable:
            noCommits.remove(id)
            list.update(id, usesGit: nil, branch: nil, firstCommit: nil)
        case .repository(let branch, let hasCommits, let firstCommit):
            if hasCommits { noCommits.remove(id) } else { noCommits.insert(id) }
            list.update(id, usesGit: true, branch: branch, firstCommit: firstCommit)
        }
        syncWorkspaceUI()
    }

    /// The shell did not open in a project. If its folder is why, says so.
    private func openFailed(in id: UUID) async {
        guard let workspace = list.workspace(id) else { return notices.notify(.shellFailedToOpen) }
        guard let report = await inspect(workspace.folder, .git(knownCommit: workspace.firstCommit)) else { return }
        guard let problem = FolderProblem(report) else { return notices.notify(.shellFailedToOpen) }
        if id == active.workspace.id { tell(report == .missing ? .gone : problem, about: workspace) }
    }

    /// The folder of a project has a problem, and the person can show where it is.
    private func tell(_ problem: FolderProblem, about workspace: Workspace) {
        ask(problem, project: workspace.name, folder: workspace.folder) { await $0.locate(workspace.id) }
    }

    private func ask(
        _ problem: FolderProblem, project: String, folder: String, then next: @escaping (WorkspaceController) async -> Void
    ) {
        active.ask(problem.dialog(project: project, folder: folder, home: environment.home)) { [weak self] in
            Task { if let self { await next(self) } }
        }
    }

    /// ⌘W. Without an enlarged or a focused terminal, does nothing.
    func closeFocused() { active.closeFocused() }

    private func canvas(of workspace: Workspace) -> CanvasController {
        if let canvas = canvases[workspace.id] { return canvas }
        let canvas = CanvasController(
            workspace: workspace, canvasView: canvasView, connection: connection, notices: notices,
            layoutFile: LayoutFile(base: environment.base, id: workspace.id), home: environment.home,
            clipboard: environment.clipboard
        )
        canvas.onOpenFailed = { [weak self] in await self?.openFailed(in: workspace.id) }
        canvases[workspace.id] = canvas
        return canvas
    }

    // MARK: Service

    private func connected() {
        // No live terminal stays out of reach, even if the list was lost.
        for terminal in connection.terminals { list.adopt(terminal.project, folder: terminal.folder) }
        saveList()
        // Otherwise the folder comes first. See `settle`.
        if isShowingProject, active.isSettled || hasTerminals(active.workspace.id) { active.showTerminals() }
        syncWorkspaceUI()
    }

    private func receive(_ notice: ServiceNotice) {
        active.receive(notice)
        guard case .disconnected = notice else { return }
        // The terminals of the other projects are gone too, and the files still have their places.
        for canvas in canvases.values where canvas !== active { canvas.dropPending() }
        canvases = [active.workspace.id: active]
        notices.notify(.serviceStopped)
    }

    // MARK: List and notices

    private func saveList() {
        guard !newerList else { return }
        guard list != savedList else { return notices.dismiss(.listNotSaved) }
        do {
            try file.write(list)
            savedList = list
            notices.dismiss(.listNotSaved)
        } catch StoredFileError.newerVersion {
            newerList = true
            notices.dismiss(.listNotSaved)
            notices.notify(.newerList)
        } catch {
            notices.notify(.listNotSaved)
        }
    }

    private func act(on notice: CanvasNotice) {
        switch notice {
        case .noService:
            notices.dismiss(notice)
            Task {
                await connection.retry()
                if isShowingProject { await settle() }
            }
        case .layoutNotSaved: active.savePending()
        case .otherLayoutNotSaved(let project): canvases[project.id]?.savePending()
        case .listNotSaved: saveList()
        case .alreadyOpen:
            notices.dismiss(notice)
            openPanel()
        case .folderLocated(let path, _):
            notices.dismiss(notice)
            environment.revealFolder(path)
        case .shellFailedToOpen, .serviceStopped, .newerLayout, .newerList, .otherVersion: notices.dismiss(notice)
        }
    }
}
