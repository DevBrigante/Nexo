import AppKit
import NexoCanvas
import NexoProtocol
import NexoStorage
import Synchronization

/// The projects the person opened, and which one is on the screen. Going to another stops nothing: the programs live in the
/// service, and each project keeps its own camera and places.
@MainActor
final class WorkspaceController {
    var environment: WindowEnvironment {
        get { shared.environment }
        set { shared.environment = newValue }
    }
    let updates: UpdateFlow?
    private var updatePresentation: Task<Void, Never>?
    private let canvasView: CanvasView
    private let shared: Shared
    /// For those that may still be waiting for something when the window is gone.
    private lazy var settings: () -> WindowEnvironment = { [shared] in shared.environment }
    private(set) lazy var notices = NoticeBoard(canvasView: canvasView, environment: settings)
    private(set) lazy var questions = QuestionBoard(canvasView: canvasView)
    private(set) lazy var agentConnection = AgentConnectionController(
        canvasView: canvasView, questions: questions, environment: settings
    )
    private lazy var secureInput = SecureInput(system: environment.secureInput)
    private(set) lazy var connection = ServiceConnection(
        environment: settings, theme: { [canvasView] in canvasView.theme }, notices: notices, questions: questions
    )
    /// What the agents ask for, and what the person hears of it.
    private(set) lazy var handoffs = HandoffFlow(
        connection: connection, questions: questions, notices: notices, clipboard: { [shared] in shared.environment.clipboard }
    )
    private lazy var pauses = PauseNotices(canvasView: canvasView, notices: notices)
    private(set) lazy var wires = WireFlow(
        canvasView: canvasView, connection: connection, questions: questions, notices: notices, pauses: pauses,
        environment: settings
    )
    private(set) lazy var groups = GroupFlow(
        canvasView: canvasView, connection: connection, questions: questions, notices: notices, pauses: pauses,
        environment: settings
    )
    /// What is written in the notes, and the reminders of every project.
    private(set) lazy var notes = NoteFlow(
        canvasView: canvasView, questions: questions, notices: notices, environment: settings
    )
    /// The Markdown files on the canvas of every project.
    private(set) lazy var files = MarkdownFlow(
        canvasView: canvasView, questions: questions, notices: notices, environment: settings
    )
    /// What opens in the terminals the person draws, in every project.
    private(set) lazy var opener = OpenTerminalFlow(
        canvasView: canvasView, questions: questions, notices: notices, environment: settings
    )
    /// `nil` in a version that has no chats. Everything of them in the window comes from here.
    private(set) lazy var chats: ChatFlow? = environment.channel.showsChat
        ? ChatFlow(canvasView: canvasView, connection: connection, notices: notices, environment: settings) : nil
    /// What the person tells about Nexo.
    private(set) lazy var feedback = FeedbackFlow(canvasView: canvasView, questions: questions, environment: settings)
    /// Of all the files at once, before the person is asked about them.
    private static let fileLimit = Duration.seconds(2)
    /// Of what is written in a chat. The service gets it while the person writes, and only the last words are missing.
    private static let draftLimit = Duration.seconds(1)
    private var dataAccess: FileHandle?
    private var openingData: Task<FileHandle, any Error>?
    /// Until the version is known, quitting cannot assume that the service is stopped.
    /// There is nothing to wait for until the window starts opening its data.
    private var dataCheck = DataCheck(isFinished: true)
    private var waitingToQuit = false
    private var resumeOpening: CheckedContinuation<Void, Never>?
    var isOpeningPaused: Bool { resumeOpening != nil }
    private let file: WorkspaceFile
    private(set) var list = WorkspaceList()
    /// What is in the file. `nil` while it does not have a good list.
    private var savedList: WorkspaceList?
    /// The file stays as it is: until it is read, or for the whole session.
    private var keepsListFile = true
    /// Not `nil` while macOS does not let Nexo read a list that may be good. What changed meanwhile goes on top of it.
    private var changesBeforeReading: [(inout WorkspaceList) -> Void]?
    /// Of the projects already visited by this window.
    private var canvases: [UUID: CanvasController] = [:]
    /// The results of checking layouts for the list, including the ones that could not give a count.
    private var projectContentsOnDisk: [UUID: ProjectContents] = [:]
    private var isReadingProjectContents = false
    /// The project on the screen. Until `start` reads the list, the canvas without one.
    private lazy var active = canvas(of: noProject)
    /// The canvas without a project. Never in the list: see `NoProject`.
    private var noProject: Workspace
    private let noProjectFile: NoProjectFile
    private var noProjectState = NoProjectFile.State()
    /// What is in the file.
    private var savedNoProjectState = NoProjectFile.State()
    /// There was no list on the disk, and an empty one is not worth a file: a version from before the canvas without a project
    /// only looks for what is on it while there is none.
    private var isListMissing = false
    /// The canvas without a project came because the list could not be read, and not because the person was there.
    private var lacksList = false
    /// False until the first canvas comes to the screen.
    private var isShowingProject = false
    /// Projects whose Git repository has no commits yet.
    private var noCommits: Set<UUID> = []
    /// Counts the choices, to know the last one.
    private var choice = 0
    private var isPicking = false
    /// The folder being chosen is the one of a project that moved.
    private var isPickingLocation = false
    /// The choice of that folder. While it is the last one, the folder is still being read.
    private var locatingChoice: Int?
    /// The person is showing where a project is now. The whole list of terminals waits: with it, a shell would open in whatever
    /// came to the old place of the folder. `ServiceConnection.reopen` holds it for the rest of the way.
    private var isLocating: Bool { isPickingLocation || locatingChoice == choice }
    /// The question about the damaged layout is open, and the service was not even looked for.
    private var isChoosingLayout = false
    /// Projects on the screen whose folder macOS did not let Nexo read. The person hears about each one once.
    private var saidDenied: Set<UUID> = []
    /// The same, for folders of terminals that are not the one of their project.
    private var saidDeniedFolders: Set<String> = []
    /// Projects whose folder macOS did not let Nexo read, until a complete reading proves otherwise. A quick one does not
    /// notice.
    private var deniedProjects: Set<UUID> = []
    /// What `NoticeBoard.offers` was when the person last looked for updates.
    private var searchAsked = 0
    /// Counts the readings of folders, in the order they were asked for.
    private var lastReading = 0
    /// Of each project, the last reading that told whether macOS lets Nexo in: any that was denied, or a complete one.
    private var newestReadings: [UUID: (number: Int, report: FolderReport)] = [:]
    /// Of each project, the last reading in which Git answered.
    private var newestGitReadings: [UUID: Int] = [:]
    /// The terminals whose shell did not open, and the last reading asked for before one of a project failed.
    private var failedShells: Set<TerminalID> = []
    private var lastFailures: [UUID: Int] = [:]
    /// Not `nil` while the panel is open. What one was finding out ends when it leaves, or when another takes its place.
    private var panelReading: PanelReading? { didSet { oldValue?.cancel() } }
    /// The same, of the sidebar.
    private var sidebarReading: PanelReading? { didSet { oldValue?.cancel() } }
    /// Not `nil` while a folder is being read and the person waits for it.
    private var openingTask: Task<Void, Never>?
    /// Ends the wait for what was asked of the service because of the last choice.
    private var stopWaiting: (() -> Void)?
    /// Coalesces multiple `onMapChange` notifications fired inside `syncWorkspaceUI` into a single panel update.
    private var isSyncingWorkspace = false
    private var needsPanelSync = false

    init(canvasView: CanvasView, environment: WindowEnvironment, updates: UpdateFlow? = nil) {
        self.updates = updates
        self.canvasView = canvasView
        shared = Shared(environment)
        file = WorkspaceFile(base: environment.base)
        noProjectFile = NoProjectFile(base: environment.base)
        noProject = NoProject.workspace(firstProject, home: environment.home)
        canvasView.show(tools: environment.elementTypes)
        canvasView.onThemeChange = { [weak self] _ in self?.connection.sendTheme() }
        canvasView.onTogglePanel = { [weak self] in self?.togglePanel() }
        canvasView.onChooseProject = { [weak self] in self?.choose(project: $0) }
        canvasView.onDismissPanel = { [weak self] in self?.closePanel() }
        canvasView.onStartCreating = { [weak self] in self?.leaveWelcome() }
        canvasView.onDismissWelcome = { [weak self] in self?.dismissWelcome(withKeyboard: true) }
        canvasView.onAnnounce = { [weak self] in self?.environment.announce($0) }
        canvasView.emptyCanvasView.openFolderButton.onClick = { [weak self] in Task { await self?.chooseFolder() } }
        canvasView.onToggleSidebar = { [weak self] in self?.toggleSidebar() }
        canvasView.onDismissSidebar = { [weak self] in self?.closeSidebar() }
        canvasView.onToggleWorktreePanel = { [weak self] in self?.toggleWorktreePanel() }
        canvasView.onDismissWorktreePanel = { [weak self] in self?.closeWorktreePanel() }
        canvasView.onToggleSearch = { [weak self] in self?.toggleSearchPanel() }
        canvasView.onDismissSearch = { [weak self] in self?.closeSearchPanel() }
        canvasView.onToggleMap = { [weak self] in self?.toggleMapPanel() }
        canvasView.onOpenFeedback = { [weak self] in self?.feedback.open(fromButton: $0) }
        canvasView.onDismissMap = { [weak self] in self?.closeMapPanel() }
        canvasView.onToggleAgentConnectionPanel = { [weak self] in self?.toggleAgentConnectionPanel() }
        canvasView.onDismissSidePanel = { [weak self] in
            guard let self else { return }
            if canvasView.wirePanel != nil {
                wires.dismissPanel()
            } else if canvasView.groupPanel != nil {
                groups.dismissPanel()
            } else {
                closeAgentConnectionPanel()
            }
        }
        canvasView.onSidePanelGone = { [weak self] in
            self?.wires.panelGone($0)
            self?.groups.panelGone($0)
        }
        canvasView.keptConversations = { [weak self] in self?.groups.keptConversations ?? [] }
        canvasView.onOpenConversation = { [weak self] in self?.groups.openEnded($0) }
        canvasView.onPanelGone = { [weak self] in self?.panelReading = nil }
        canvasView.onCancelReading = { [weak self] in self?.cancelReading() }
        canvasView.onInput = { [weak self] in self?.handoffs.personActed() }
        canvasView.onLeaveChat = { [weak self] in self?.chats?.leave() }
        connection.onStateChange = { [weak self] in
            self?.active.keyboardMoved()
            self?.chats?.connectionChanged()
        }
        connection.onConnect = { [weak self] in self?.connected() }
        connection.onTerminalsChange = { [weak self] in self?.terminalsChanged() }
        connection.onNotice = { [weak self] in self?.receive($0) }
        connection.onLost = { [weak self] in
            // Before the notice that says why.
            self?.stopOpeningIndicator()
            self?.active.serviceLost()
            self?.canvasView.worktreePanel?.updateMenu()
        }
        connection.onRecover = { [weak self] in
            // It stopped before the folder of the first project was read.
            guard let self, isShowingProject, !active.isSettled else { return }
            Task { await self.settle() }
        }
        connection.onWaiting = { [weak self] isWaiting in
            guard let self, isShowingProject else { return }
            if isWaiting { active.beginLoading() } else { active.finishLoading() }
        }
        connection.onReopenIdle = { [weak self] in
            self?.active.resumeMissingReopen()
            self?.questions.onAvailable?()
        }
        notices.onAction = { [weak self] in self?.act(on: $0) }
        notices.onShow = { [weak self] notice in
            if case .update(.available(let version)) = notice { self?.updates?.availabilityShown(version) }
        }
        notices.onTemporaryGone = { [weak self] notice in
            if case .update(.done) = notice { self?.updates?.updateNoticeDismissed() }
            self?.active.tellFailureLater()
        }
        handoffs.window = self
        chats?.window = self
        wires.window = self
        groups.window = self
        notes.window = self
        notes.files = files
        files.window = self
        handoffs.onRefused = { [weak self] in self?.agentConnection.record($0) }
        connection.onCodexNotice = { [weak self] notice in
            switch notice {
            case .canContinue(let terminal, let agent): self?.handoffs.offerCodex(in: terminal, from: agent)
            case .notRecognized(let terminal, let asker, let isChecked):
                self?.agentConnection.record(HandoffRefusal(terminal: terminal, from: [.codex], to: asker, reason: .unknown))
                self?.handoffs.codexNotRecognized(in: terminal, askedBy: asker, isChecked: isChecked)
            }
        }
        if let updates {
            updates.window = self
            updates.isChoosingRestore = { [weak self] in self?.active.awaitingRestoreChoice == true }
            questions.updates = updates
        }
        active.takeCanvas()
    }

    @MainActor
    private final class Shared {
        var environment: WindowEnvironment
        init(_ environment: WindowEnvironment) { self.environment = environment }
    }

    /// What the open panel is finding out. Whatever arrives for a panel that closed is not for the next one.
    @MainActor
    private final class PanelReading {
        let model: WorkspacePanelModel
        /// The first look at the folders was asked for. What happens from here on is not in it.
        var hasAsked = false
        /// Projects whose folder is being read all the way.
        var confirming: Set<UUID> = []
        private var tasks: [Task<Void, Never>] = []

        init(_ model: WorkspacePanelModel) { self.model = model }

        func run(_ work: @escaping @MainActor () async -> Void) { tasks.append(Task { await work() }) }
        func cancel() { tasks.forEach { $0.cancel() } }
    }

    private func receive(_ notice: ServiceNotice) {
        if case .event(.chatUpdate(let update)) = notice { chats?.receive(update) }
        active.receive(notice)
        // It may be of a project out of the screen, whose layout still has its place.
        if case .event(.ended(let id)) = notice {
            for canvas in canvases.values where canvas !== active { canvas.removeTerminal(id) }
        }
    }

    /// The layout of the project on the screen.
    var document: CanvasDocument { active.document }
    var hasPendingCameraSave: Bool { canvases.values.contains(where: \.hasPendingCameraSave) }
    private var activeWorkspaceID: UUID? { isShowingProject ? active.workspace.id : nil }

    /// A slow check or greeting may finish while the person decides whether to leave anyway.
    private func mayContinueOpening() async -> Bool {
        while questions.isLeaving { await withCheckedContinuation { resumeOpening = $0 } }
        return !questions.isClosed
    }

    private func openData<C: Clock>(clock: C) async -> Bool where C.Duration == Duration {
        var mayReplace = true
        var deadline: C.Instant?
        guard !questions.isClosed else { return false }
        dataCheck = DataCheck()
        while !questions.isClosed {
            let open = environment.openData, base = environment.base, version = environment.appVersion
            let checked = dataCheck
            do {
                // Only after the service and window locks are held can a copy be cancelled without asking.
                let task = Task.detached { try open(base, version) { checked.finish() } }
                openingData = task
                defer { openingData = nil }
                let result = await task.result
                guard await mayContinueOpening() else { return false }
                dataAccess = try result.get()
                checked.finish()
                return true
            } catch DataStore.Problem.serviceRunning {
                guard !questions.isClosed else { return false }
                // An exiting service may have closed its socket while it still holds the lock.
                let end = deadline ?? clock.now.advanced(by: .seconds(3))
                deadline = end
                let remaining = clock.now.duration(to: end)
                guard remaining > .zero else {
                    notices.notify(.otherVersion)
                    checked.finish()
                    return false
                }
                if mayReplace {
                    let result = await connection.replaceBeforeOpening(within: remaining) {
                        checked.finish()
                        return await self.mayContinueOpening()
                    }
                    switch result {
                    case .stopped:
                        checked.finish()
                        return false
                    case .replaced:
                        mayReplace = false
                        deadline = nil
                        continue
                    case .unavailable: break
                    }
                }
                let delay = min(Duration.milliseconds(100), clock.now.duration(to: end))
                if delay > .zero { try? await clock.sleep(for: delay) }
            } catch {
                checked.finish()
                let problem = error as? DataStore.Problem ?? .unreadable
                guard let answer = await questions.ask(.openingData(problem)) else { return false }
                if answer == 0 {
                    environment.quit()
                    return false
                }
                dataCheck = DataCheck()
                deadline = nil
                mayReplace = true
            }
        }
        return false
    }

    /// Goes to the last project used, and looks for the terminals that stayed alive.
    func start() async {
        canvasView.isOpeningData = true
        guard await openData(clock: environment.silenceClock) else { return }
        connection.openings.read()
        agentConnection.syncInstalledPluginsOnLaunch()
        wires.start()
        groups.start()
        canvasView.isOpeningData = false
        defer {
            questions.onAvailable = { [weak self] in self?.resumeOpeningOrUpdates() }
            resumeOpeningOrUpdates()
        }
        file.removeLeftovers()
        layoutFile(of: firstProject).removeLeftovers()
        let readResult = file.read()
        keepsListFile = false
        savedNoProjectState = noProjectFile.read()
        noProjectState = savedNoProjectState
        // A list that may be there says that the person is not new here.
        var isNew = false
        switch readResult {
        case .current(let saved):
            list = saved
            savedList = saved
            isNew = true
        case .recovered(previous: let previous):
            list = previous ?? list
        case .unreadable(previous: let previous):
            list = previous ?? list
            changesBeforeReading = []
            lacksList = list.workspaces.isEmpty && !noProjectState.isLastOpen
        case .newerVersion:
            keepNewerList()
        case .missing:
            isListMissing = true
            isNew = true
        }
        separateNoProject()
        notes.open()
        files.open()
        active.deactivate()
        // The list may have another folder for the one in the home folder.
        canvases = [:]
        if !noProjectState.isLastOpen, let first = list.workspaces.first {
            guard await openInitial(first) else { return }
            _ = await connection.connect()
            await settle()
            return
        }
        let hadList = !list.workspaces.isEmpty, canvas = canvas(of: noProject)
        // Before the canvas looks for what may be on it.
        isNew = isNew && !hadList && !noProjectState.isWelcomeSeen && !mayHaveItemsWithoutProject()
        guard await openInitial(noProject) else { return }
        if isNew { showWelcome(.firstLaunch) }
        let choice = choice
        _ = await connection.connect()
        // The terminals of a list that was lost bring the projects back, unless the person already went on without them.
        if !hadList, !keepsListFile, choice == self.choice, active === canvas, isNew == (canvasView.welcomeView != nil),
           !canvasView.isToolActive, canvas.document.nodes.isEmpty, !hasTerminals(noProject.id), let first = list.workspaces.first {
            canvas.deactivate()
            guard await openInitial(first) else { return }
        }
        await settle()
    }

    /// The canvas without a project has the id that the home folder had while it was the only project, and with it what was on
    /// that canvas. In the list since then, it leaves. The person may have the project of that id in another folder, and then
    /// it is as any other.
    private func separateNoProject() {
        let home = environment.home, first = list.workspaces.first?.id
        var separated = list
        guard separated.separate(firstProject, from: home) else {
            if noProject.id == firstProject {
                canvases[firstProject]?.hasProject = true
                noProject = NoProject.workspace(NoProject.otherID, home: home)
            }
            return
        }
        guard separated != list else { return }
        change { _ = $0.separate(firstProject, from: home) }
        // This alone is no reason to change the file, which a version from before still has to understand.
        _ = savedList?.separate(firstProject, from: home)
        if !savedNoProjectState.isWelcomeSeen {
            noProjectState.isWelcomeSeen = true
            if first == firstProject { noProjectState.isLastOpen = true }
        }
    }

    /// `id` is of a project in the list, or of the canvas without one.
    private func workspace(_ id: UUID) -> Workspace? { id == noProject.id ? noProject : list.workspace(id) }

    private func hasTerminals(_ id: UUID) -> Bool { connection.terminals.contains { $0.project == id } }

    private func resumeOpeningOrUpdates() {
        guard questions.canAsk, !isPicking else { return }
        if active.awaitingRestoreChoice {
            active.resumeRestoreChoice()
            return
        }
        // An agent waits for its answer, and an update does not.
        handoffs.resume()
        updates?.opened()
        resumeUpdates()
    }

    /// False when the app is leaving instead.
    private func openInitial(_ workspace: Workspace, loading: Bool = true) async -> Bool {
        isShowingProject = true
        canvasView.show(welcome: nil)
        active = canvas(of: workspace)
        active.takeCanvas()
        isChoosingLayout = connection.client == nil
        let isReady = await active.readLayout(growingWindow: true, keepingDamaged: true)
        isChoosingLayout = false
        guard isReady else {
            if workspace.id != noProject.id { await showRecentOnly() }
            return false
        }
        active.activate()
        if loading { active.beginLoading() }
        syncWorkspaceUI(syncPanels: false)
        return true
    }

    private func mayHaveItemsWithoutProject() -> Bool {
        switch layoutFile(of: noProject.id).read() {
        case .current(let document), .damaged(previous: let document?): !document.nodes.isEmpty
        case .partial, .unreadable, .newerVersion: true
        // If a terminal was left in it, the service brings it back.
        case .missing, .damaged(previous: nil): false
        }
    }

    /// The first project of the app goes through what `enter` does for the others: with a problem in its folder, nothing is
    /// put together, and the layout stays as it is.
    private func settle() async {
        let canvas = active, workspace = canvas.workspace, earlier = lastReading
        var showedTerminals = false
        if !canvas.isSettled, !canvas.awaitingRestoreChoice {
            let isAlive = hasLiveTerminals(workspace.id)
            func isWaiting() -> Bool { isShowingProject && canvas === active && !canvas.isSettled }
            // Without a project nothing depends on the folder.
            if workspace.id != noProject.id {
                guard let report = await (isAlive ? inspect(workspace, .presence) : look(at: workspace) { isWaiting() }),
                      isWaiting() else { return }
                if let problem = FolderProblem(report), !hasLiveTerminals(workspace.id) {
                    await showRecentOnly()
                    return tell(problem, about: workspace)
                }
            }
            guard connection.client != nil else { return }
            canvas.showTerminals()
            showedTerminals = true
        }
        syncWorkspaceUI(syncPanels: !showedTerminals)
        refreshGit(of: workspace.id, readAfter: earlier)
        handoffs.resume()
        resumeUpdates()
    }

    /// The window is about to close, and the terminals stay in the service. Whatever had to be saved or ended was `quit`.
    func shutDown() {
        connection.openings.leave()
        updates?.leave()
        // Whoever waits for the service hears that it is gone, and has nobody to tell.
        questions.isClosed = true
        dataCheck.finish()
        openingData?.cancel()
        defer { releaseDataAccess() }
        guard dataAccess != nil else {
            closePanel()
            closeWorktreePanel()
            closeSearchPanel()
            closeMapPanel()
            closeAgentConnectionPanel()
            closeSidebar()
            active.worktrees.leave()
            chats?.shutDown()
            connection.close()
            questions.answer(nil)
            return
        }
        startChoice()
        closePanel()
        closeWorktreePanel()
        closeSearchPanel()
        closeMapPanel()
        closeAgentConnectionPanel()
        closeSidebar()
        active.restoreGrid()
        // Without the service nobody knows yet whether the files may change, and `quit` already saved what it could.
        if connection.client != nil { canvases.values.forEach { _ = $0.saveBeforeLeaving() } }
        saveList()
        canvases.values.forEach { $0.stopSaving() }
        // The service has nothing to do with them.
        notes.save()
        notes.close()
        files.hold()
        files.save()
        files.close()
        active.finishLoading()
        active.worktrees.leave()
        chats?.shutDown()
        connection.close()
        questions.answer(nil)
    }

    /// Goes to this project. Of several choices in a row, the last one counts. With a problem in its folder, and nothing
    /// alive in it, the canvas stays as it is, with the reason on it.
    func enter(_ id: UUID) async {
        guard dataAccess != nil, !questions.isClosed else { return }
        chats?.leave()
        let choice = startChoice(changingWorkspace: true), earlier = lastReading
        defer { finishWorkspaceChange(of: choice) }
        readListAgain()
        // Without the service, the same.
        guard await connection.connect() != nil, connection.client != nil, choice == self.choice, !isShowing(id),
              let workspace = workspace(id)
        else { return }
        if id == noProject.id {
            await wakeTerminals(of: id, choice: choice)
        } else if !hasLiveTerminals(id) {
            startOpeningIndicator(for: workspace.folder, choice: choice) { $0.tell(.moved, about: workspace) }
            // Whatever comes next may be a question, and the two are never together.
            defer { stopOpeningIndicator(of: choice) }
            let answer = await wait { await self.look(at: workspace) { choice == self.choice } }
            guard let report = answer, choice == self.choice else { return }
            if let problem = FolderProblem(report), !hasLiveTerminals(id) {
                stopOpeningIndicator(of: choice)
                lookAtRecentFolders()
                return tell(problem, about: workspace)
            }
            await wakeTerminals(of: id, choice: choice)
        }
        guard dataAccess != nil, !questions.isClosed, choice == self.choice, await canvas(of: workspace).readLayout(),
              dataAccess != nil, !questions.isClosed, choice == self.choice, connection.client != nil
        else { return }
        show(id, readAfter: earlier)
    }

    /// Its layout was already read, and maybe its folder too, in a reading after this one.
    private func show(_ id: UUID, readAfter reading: Int) {
        guard let workspace = workspace(id) else { return }
        chats?.leave()
        closePanel()
        closeWorktreePanel()
        closeSearchPanel()
        closeMapPanel()
        closeAgentConnectionPanel()
        notices.leaveProject()
        canvasView.show(welcome: nil)
        isShowingProject = true
        // All in the same turn: no key and no text arrives in between.
        notices.batch {
            active.deactivate()
            active = canvas(of: workspace)
            active.activate()
            active.showTerminals()
        }
        active.worktrees.refresh()
        remember(isLastOpen: id == noProject.id)
        if id != noProject.id {
            change { $0.touch(id) }
            refreshGit(of: id, readAfter: reading)
        }
        syncWorkspaceUI(syncPanels: false)
        refreshSidebar()
        saveList()
        handoffs.resume()
        resumeUpdates()
    }

    /// Without a reading after this one, another comes later, and holds nothing.
    private func refreshGit(of id: UUID, readAfter reading: Int) {
        guard id != noProject.id else { return }
        if let newest = newestReadings[id], newest.number > reading, case .ready(_, let git) = newest.report,
           git != .notChecked { return }
        Task { await readGit(of: id) }
    }

    private func isShowing(_ id: UUID) -> Bool { isShowingProject && id == active.workspace.id && active.isSettled }

    /// One without its folder only has the text of before, and comes back when the person shows where the folder is.
    private func hasLiveTerminals(_ id: UUID) -> Bool {
        connection.terminals.contains { $0.project == id && $0.situation == .live }
    }

    /// A folder may be back in its place, and the terminals that waited for it get a shell. Every way into a project comes
    /// through here.
    private func wakeTerminals(of id: UUID, choice: Int) async {
        guard !isLocating, connection.terminals.contains(where: { $0.project == id && $0.situation == .folderMissing }) else { return }
        await wait { await self.connection.refreshTerminals { choice == self.choice && !self.isLocating } }
    }

    // MARK: Welcome and panel

    /// No project could open by itself: the canvas without one comes, and the person chooses on a card over it.
    private func showRecentOnly() async {
        handoffs.projectWillChange()
        closeAllPanels()
        chats?.leave()
        isShowingProject = false
        active.deactivate()
        guard await openInitial(noProject, loading: false) else { return }
        if connection.client != nil { active.showTerminals() }
        showWelcome(list.workspaces.isEmpty ? nil : .recentOnly(list.workspaces))
        syncWorkspaceUI()
    }

    /// What the person did with the canvas without a project. The disk may refuse it, and then the welcome only comes again.
    private func remember(isLastOpen: Bool) {
        lacksList = false
        noProjectState = NoProjectFile.State(isWelcomeSeen: true, isLastOpen: isLastOpen)
        guard noProjectState != savedNoProjectState, noProjectFile.write(noProjectState) else { return }
        savedNoProjectState = noProjectState
    }

    /// The person went on with the canvas without a project, whatever they did to say so.
    private func leaveWelcome() {
        guard canvasView.welcomeView != nil else { return }
        remember(isLastOpen: true)
        showWelcome(nil)
        handoffs.resume()
        resumeUpdates()
    }

    private func dismissWelcome(withKeyboard: Bool) {
        guard canvasView.welcomeView != nil else { return }
        leaveWelcome()
        environment.announce("Canvas sem projeto")
        canvasView.focusCreateButton(withRing: withKeyboard)
    }

    /// The state of each folder, on the card with the recent projects. Only a quick look: nobody asked for any of them yet.
    private func lookAtRecentFolders() {
        guard connection.client != nil, let welcome = canvasView.welcomeView else { return }
        for workspace in welcome.model.recentProjects {
            Task { [weak self, weak welcome] in
                guard let self, let report = await inspect(workspace, .presence), let welcome,
                      canvasView.welcomeView === welcome else { return }
                welcome.model.folderBadges[workspace.id] = badge(report, of: workspace.id)
            }
        }
    }

    /// What was on the canvas came after the card, which is only for one with nothing on it.
    private func syncWelcome() {
        guard let welcome = canvasView.welcomeView else { return }
        switch welcome.model.mode {
        case .firstLaunch: if !canvasView.elementViews.isEmpty { leaveWelcome() }
        case .recentOnly(let shown):
            guard shown != list.workspaces else { return }
            if list.workspaces.isEmpty {
                showWelcome(nil)
                resumeUpdates()
                return
            }
            welcome.model.mode = .recentOnly(list.workspaces)
            canvasView.placePanelAndNotice()
        }
    }

    private func showWelcome(_ mode: WelcomeMode?) {
        guard let mode else { return canvasView.show(welcome: nil) }
        let model = WelcomeModel(
            mode: mode,
            theme: canvasView.theme,
            home: environment.home,
            onOpenFolder: { [weak self] in
                Task { await self?.chooseFolder() }
            },
            onSelectProject: { [weak self] id in
                Task.immediate { await self?.enter(id) }
            },
            onDismiss: { [weak self] in self?.dismissWelcome(withKeyboard: $0) }
        )
        model.onAnnounce = { [weak self] in self?.environment.announce($0) }
        for id in deniedProjects { model.folderBadges[id] = .denied }
        canvasView.show(welcome: WelcomeHostView(model: model))
        lookAtRecentFolders()
    }

    /// As in the panel of the projects, from the top of the window.
    private func choose(project id: UUID) {
        guard canvasView.canSwitchProject else { return }
        if canvasView.dialog?.allowsProjectSwitch == true { questions.answer(nil) }
        closePanel()
        closeWorktreePanel()
        closeSearchPanel()
        closeMapPanel()
        closeAgentConnectionPanel()
        Task.immediate { [weak self] in await self?.enter(id) }
    }

    func togglePanel() {
        if canvasView.workspacePanel != nil { closePanel() } else { openPanel() }
    }

    /// Returns whether it opened. It does not while there is a question or a folder being read, or without projects.
    @discardableResult
    func openPanel() -> Bool {
        guard canvasView.canSwitchProject else { return false }
        if canvasView.dialog?.allowsProjectSwitch == true { questions.answer(nil) }
        // The same list is already there.
        if let sidebar = canvasView.sidebar, canvasView.isSidebarShown {
            closeAllPanels()
            sidebar.focusFilter()
            return true
        }
        closeWorktreePanel()
        closeSearchPanel()
        closeMapPanel()
        closeAgentConnectionPanel()
        let model = WorkspacePanelModel(
            theme: canvasView.theme,
            list: list,
            activeID: activeWorkspaceID,
            home: environment.home,
            onSelect: { [weak self] id in
                // The switch may not happen, and the terminal in use has the keyboard until it does.
                self?.closePanel()
                Task.immediate { await self?.enter(id) }
            },
            onOpenFolder: { [weak self] in
                self?.closePanel()
                // Start picking before the uncovered canvas can bring its question back.
                Task.immediate { await self?.chooseFolder() }
            },
            onClose: { [weak self] in
                self?.closePanel()
            },
            onSelectWorktree: { [weak self] worktree in
                self?.closePanel()
                self?.active.choose(worktree)
            },
            noProject: noProject.id
        )
        connect(model)
        let reading = PanelReading(model)
        panelReading = reading
        syncPanelState()
        let panel = WorkspacePanelHostView(model: model)
        panel.clipboard = environment.clipboard
        canvasView.show(panel: panel)

        if isShowingProject { active.worktrees.refresh() }
        look(atFoldersFor: reading)
        return true
    }

    /// What the panel and the sidebar have in common. A form or a question takes the place of the panel, and the keyboard.
    private func connect(_ model: WorkspacePanelModel) {
        model.onEdit = { [weak questions] in questions?.edited() }
        model.onAnnounce = { [weak self] in self?.environment.announce($0) }
        model.onNewWorkspace = { [weak self] in self?.newWorkspace() }
        model.actions = WorkspacePanelModel.Actions(
            edit: { [weak self] in self?.editWorkspace($0) },
            reveal: { [weak self] id in
                guard let self, let folder = list.workspace(id)?.folder else { return }
                environment.revealFolder(folder)
            },
            remove: { [weak self] in self?.askRemoval(of: $0) },
            whyStays: { [weak self] in self?.whyStays($0) }
        )
        for id in deniedProjects { model.folderBadges[id] = .denied }
        model.unconfirmed = projectsWithoutShell().filter { !isGitConfirmed($0) }
        model.projectContents = projectContentsOnDisk
        for (id, canvas) in canvases where canvas.isLayoutRead { model.projectContents[id] = canvas.projectContents }
    }

    private func look(atFoldersFor reading: PanelReading) {
        let model = reading.model, workspaces = list.workspaces
        let activeID = activeWorkspaceID
        reading.run { [weak self] in
            guard let self else { return }
            if !self.isLocating { await self.connection.refreshTerminals { !self.isLocating } }
            guard !Task.isCancelled else { return }
            let suspects = self.projectsWithoutShell()
            model.unconfirmed = suspects.filter { !self.isGitConfirmed($0) }
            let complete = self.deniedProjects.union(suspects).union(activeID.map { [$0] } ?? [])
            reading.hasAsked = true
            await withTaskGroup(of: Void.self) { group in
                for workspace in workspaces {
                    let isComplete = complete.contains(workspace.id)
                    group.addTask { [weak self] in
                        if isComplete {
                            await self?.confirm(workspace.id, for: reading)
                        } else {
                            await self?.glance(at: workspace, for: reading)
                        }
                    }
                }
            }
        }
    }

    /// Of the panel and of the sidebar, what is on the screen.
    private var readings: [PanelReading] { [panelReading, sidebarReading].compactMap(\.self) }
    private func isWanted(_ reading: PanelReading) -> Bool { readings.contains { $0 === reading } }

    // MARK: Sidebar

    func toggleSidebar() {
        if canvasView.sidebar != nil { closeSidebar() } else { openSidebar() }
    }

    /// The projects beside the desk, until the person closes it. A narrow window has the panel in its place.
    func openSidebar() {
        guard isShowingProject, canvasView.canSwitchProject, !canvasView.isNarrow, canvasView.sidebar == nil else { return }
        if canvasView.dialog?.allowsProjectSwitch == true { questions.answer(nil) }
        closeAllPanels()
        let model = WorkspacePanelModel(
            theme: canvasView.theme, list: list, activeID: activeWorkspaceID, home: environment.home,
            onSelect: { [weak self] id in
                self?.canvasView.leaveSidebar()
                self?.choose(project: id)
            },
            onOpenFolder: {}, onClose: { [weak self] in self?.closeSidebar() }, style: .sidebar, noProject: noProject.id
        )
        connect(model)
        let reading = PanelReading(model)
        sidebarReading = reading
        syncPanelState()
        let sidebar = WorkspaceSidebarHostView(model: model)
        sidebar.clipboard = environment.clipboard
        canvasView.show(sidebar: sidebar)
        sidebar.focusFilter()
        look(atFoldersFor: reading)
    }

    func closeSidebar() {
        sidebarReading = nil
        canvasView.show(sidebar: nil)
    }

    /// Another project is on the screen. The folders may be others since it opened: another disk is there, or the person gave
    /// access to one.
    private func refreshSidebar() {
        guard let model = sidebarReading?.model else { return }
        // It was for finding the project that is now on the screen.
        if !model.query.isEmpty { model.clearFilter() }
        let reading = PanelReading(model)
        sidebarReading = reading
        look(atFoldersFor: reading)
    }

    private func closeAllPanels() {
        closePanel()
        closeWorktreePanel()
        closeSearchPanel()
        closeMapPanel()
        closeAgentConnectionPanel()
    }

    private func glance(at workspace: Workspace, for reading: PanelReading) async {
        guard let report = await inspect(workspace, .presence), isWanted(reading) else { return }
        show(report, of: workspace.id, in: reading.model)
    }

    /// Reads the folder all the way, and once more if a shell failed after that reading began.
    private func confirm(_ id: UUID, for reading: PanelReading) async {
        guard reading.confirming.insert(id).inserted else { return }
        defer { reading.confirming.remove(id) }
        while true {
            let before = lastReading
            guard let report = await readGit(of: id), isWanted(reading) else { return }
            show(report, of: id, in: reading.model)
            guard case .ready = report, lastFailures[id, default: 0] > before else { return }
        }
    }

    private func show(_ report: FolderReport, of id: UUID, in model: WorkspacePanelModel) {
        model.folderBadges[id] = badge(report, of: id)
        // A quick look does not tell why a shell did not open.
        if isGitConfirmed(id) || !projectsWithoutShell().contains(id) { model.unconfirmed.remove(id) }
    }

    /// A folder that opened before says nothing about a shell that failed later. With the panel open, the row of the project
    /// waits for another reading.
    private func terminalsChanged() {
        active.updateRecoveryNotice()
        handoffs.terminalsChanged()
        let failed = Set(connection.terminals.filter { $0.situation == .shellFailed }.map(\.id))
        let new = failed.subtracting(failedShells)
        failedShells = failed
        for id in projectsWithoutShell(among: new) {
            lastFailures[id] = lastReading
            for reading in readings {
                reading.model.unconfirmed.insert(id)
                if reading.hasAsked { reading.run { [weak self] in await self?.confirm(id, for: reading) } }
            }
        }
        syncWorkspaceUI(syncPanels: false)
    }

    /// Projects with a shell that did not open in their folder. macOS may not let Nexo in there, which a quick look does not
    /// show. The other folders are not read all the way: that alone could make macOS ask the person about each of them. So a
    /// shell counts only for its own project, and not for one whose folder has that project inside.
    private func projectsWithoutShell(among terminals: Set<TerminalID>? = nil) -> Set<UUID> {
        let failed = connection.terminals.filter { $0.situation == .shellFailed && terminals?.contains($0.id) != false }
        return Set(list.workspaces.filter { workspace in
            failed.contains { $0.project == workspace.id && $0.isInFolder(of: workspace) }
        }.map(\.id))
    }

    /// Since the last time a shell of the project failed. A folder may open without a word from Git.
    private func isGitConfirmed(_ id: UUID) -> Bool {
        newestGitReadings[id, default: 0] > lastFailures[id, default: 0]
    }

    /// What is wrong now or, when nothing seems to be, that macOS did not let Nexo in.
    private func badge(_ report: FolderReport, of id: UUID) -> FolderBadge? {
        FolderBadge(report) ?? (deniedProjects.contains(id) ? .denied : nil)
    }

    func closePanel() { canvasView.show(panel: nil) }

    func toggleWorktreePanel() {
        if canvasView.worktreePanel != nil { closeWorktreePanel() } else { openWorktreePanel() }
    }

    /// Returns whether it opened.
    @discardableResult
    func openWorktreePanel() -> Bool {
        guard isShowingProject, canvasView.canOpenWorktreePanel else { return false }
        closePanel()
        closeSearchPanel()
        closeMapPanel()
        closeAgentConnectionPanel()
        let model = WorktreePanelModel(
            theme: canvasView.theme,
            report: active.worktrees.report,
            isReading: active.isReadingWorktrees,
            activeFolder: active.activeAreaFolder,
            onCanvasFolders: active.onCanvasAreaFolders,
            onSelect: { [weak self] worktree in
                self?.closeWorktreePanel()
                self?.active.choose(worktree)
            },
            onRetry: { [weak self] in
                self?.active.worktrees.refresh()
            },
            onClose: { [weak self] in
                self?.closeWorktreePanel()
            }
        )
        model.onAnnounce = { [weak self] in self?.environment.announce($0) }
        model.summaries = active.worktreeSummaries
        model.isOnlyWorktreeClean = active.isOnlyWorktreeClean
        model.canCreate = active.canCreateWorktree
        model.canCompareWorktree = { [weak self] worktree in
            self?.active.canCompare(worktree) ?? false
        }
        model.compareTarget = { [weak self] in self?.active.compareTarget(for: $0) }
        model.removal = active.remover.state
        model.canRemoveWorktree = { [weak self] in self?.active.canRemove($0) ?? false }
        model.onRemove = { [weak self] in self?.active.remover.inspect($0) }
        model.onLeaveRemoval = { [weak self] in self?.active.remover.cancel() }
        model.onCreate = { [weak self] in
            self?.closeWorktreePanel()
            self?.active.creator.open()
        }
        model.onCompare = { [weak self] worktree, target in
            guard let self else { return }
            self.closeWorktreePanel()
            self.active.comparer.open(for: worktree, targetBranch: target)
        }
        canvasView.show(worktreePanel: WorktreePanelHostView(model: model))
        active.worktrees.refresh()
        return true
    }

    func closeWorktreePanel() {
        canvasView.show(worktreePanel: nil)
    }

    func toggleSearchPanel() {
        if canvasView.searchPanel != nil { closeSearchPanel() } else { openSearchPanel() }
    }

    /// Returns whether the search modal opened. Blocked over modal cards, loading, opening or enlarged terminal.
    @discardableResult
    func openSearchPanel() -> Bool {
        guard isShowingProject, canvasView.canOpenSearchPanel else { return false }
        closePanel()
        closeWorktreePanel()
        closeMapPanel()
        closeAgentConnectionPanel()
        let (items, recent) = buildSearchItems()
        let model = SearchPanelModel(
            theme: canvasView.theme,
            projectName: active.workspace.name,
            items: items,
            recentItems: recent,
            onOpen: { [weak self] action in
                self?.closeSearchPanel()
                self?.openSearchResult(action)
            },
            onClose: { [weak self] in
                self?.closeSearchPanel()
            }
        )
        model.onEdit = { [weak questions] in questions?.edited() }
        model.onAnnounce = { [weak self] in self?.environment.announce($0) }
        model.fileScope = fileSearchScope
        let panel = SearchPanelHostView(model: model)
        panel.clipboard = environment.clipboard
        canvasView.show(searchPanel: panel)
        active.worktrees.refresh()
        return true
    }

    func closeSearchPanel() {
        canvasView.show(searchPanel: nil)
    }

    private func openSearchResult(_ action: SearchItem.Action) {
        switch action {
        case .worktree, .area, .terminal, .element: chats?.leave()
        // One of them only shows a file in the Finder, and the other leaves by itself.
        case .project, .file: break
        }
        switch action {
        case .worktree(let worktree):
            active.choose(worktree)
        case .area(let id):
            active.chooseArea(id)
        case .terminal(let id):
            active.openElementFromSearch(id.value)
        case .element(let id):
            active.openElementFromSearch(id)
        case .project(let id):
            Task.immediate { await self.enter(id) }
        case .file(let path):
            // Route Markdown here when the canvas can open a file as a note.
            environment.revealFile(path)
        }
    }

    /// `nil` without a project: going through the home folder could make macOS ask the person about each folder in it.
    private var fileSearchScope: ProjectFileSearch.Scope? {
        guard active.workspace.id != noProject.id else { return nil }
        let report = active.worktrees.report
        return ProjectFileSearch.Scope(
            folder: active.workspace.folder, name: active.workspace.name,
            report: report == nil && active.worktrees.isReading ? nil : report ?? .unreadable,
            readFailed: active.lastWorktreeReadFailed && report != .unreadable
        )
    }

    private func buildSearchItems() -> (all: [SearchItem], recent: [SearchItem]) {
        let worktrees = active.searchWorktreeItems()
        let elements = active.searchElementItems()
        let projects = searchProjectItems()
        return (all: worktrees + elements + projects, recent: elements + projects)
    }

    /// Without a project, the search is only of what is on the canvas.
    private func searchProjectItems() -> [SearchItem] {
        let activeID = activeWorkspaceID
        guard activeID != noProject.id else { return [] }
        let duplicateNames = Set(
            Dictionary(grouping: list.workspaces, by: \.name).filter { $0.value.count > 1 }.keys
        )
        return list.workspaces.compactMap { workspace in
            guard workspace.id != activeID else { return nil }
            let name = CleanName.clean(workspace.name)
            let branch = WorkspacePanelModel.branchLabel(of: workspace)
            let folder = CleanName.withoutControls(TerminalFrameView.abbreviate(workspace.folder, home: environment.home))
            let trailing = duplicateNames.contains(workspace.name) ? folder : (branch ?? folder)
            let context = [branch, folder].compactMap { $0 }.joined(separator: " ")
            return SearchItem(
                target: .project(workspace.id),
                kind: .project,
                icon: .symbol(.folder),
                title: name,
                subtitleLeading: "Projeto",
                subtitleTrailing: trailing,
                searchableContext: context.isEmpty ? nil : context,
                path: folder,
                action: .project(workspace.id)
            )
        }
    }

    func toggleMapPanel() {
        if canvasView.mapPanel != nil { closeMapPanel() } else { openMapPanel() }
    }

    /// Returns whether the project map panel opened.
    @discardableResult
    func openMapPanel() -> Bool {
        guard isShowingProject, canvasView.canOpenMapPanel else { return false }
        closePanel()
        closeWorktreePanel()
        closeSearchPanel()
        closeAgentConnectionPanel()
        let snapshot = active.mapSnapshot()
        let model = MapPanelModel(
            theme: canvasView.theme,
            areas: snapshot.areas,
            terminals: snapshot.terminals,
            branchContent: snapshot.branchContent,
            readFailed: snapshot.readFailed,
            onSelectArea: { [weak self] areaID in
                guard let self else { return }
                self.closeMapPanel()
                self.active.chooseArea(areaID)
                self.environment.announce(self.active.areaName(for: areaID))
            },
            onSelectBranch: { [weak self] action in
                guard let self else { return }
                self.closeMapPanel()
                switch action {
                case .worktree(let worktree):
                    self.active.choose(worktree)
                    self.environment.announce(WorktreePresentation.title(of: worktree))
                case .area(let id):
                    self.active.chooseArea(id)
                    self.environment.announce(self.active.areaName(for: id))
                }
            },
            onRetry: { [weak self] in
                self?.active.worktrees.refresh()
            },
            onClose: { [weak self] in
                self?.closeMapPanel()
            }
        )
        model.onAnnounce = { [weak self] in self?.environment.announce($0) }
        canvasView.show(mapPanel: MapPanelHostView(model: model))
        active.worktrees.refresh()
        return true
    }

    func closeMapPanel() {
        canvasView.show(mapPanel: nil)
    }

    func toggleAgentConnectionPanel() {
        if canvasView.agentConnectionPanel != nil {
            closeAgentConnectionPanel()
        } else {
            openAgentConnectionPanel()
        }
    }

    @discardableResult
    func openAgentConnectionPanel() -> Bool {
        guard isShowingProject, canvasView.canOpenAgentConnectionPanel else { return false }
        closePanel()
        closeWorktreePanel()
        closeSearchPanel()
        closeMapPanel()
        return agentConnection.open()
    }

    /// Or the one of a wire or of a group, which goes in the same place.
    func closeAgentConnectionPanel() {
        agentConnection.close()
    }

    private func syncSearchPanel() {
        guard isShowingProject, let panel = canvasView.searchPanel else { return }
        let (items, recent) = buildSearchItems()
        if panel.model.projectName != active.workspace.name { panel.model.projectName = active.workspace.name }
        if panel.model.items != items { panel.model.items = items }
        if panel.model.recentItems != recent { panel.model.recentItems = recent }
        panel.model.fileScope = fileSearchScope
    }

    private func syncMapPanel() {
        guard isShowingProject, let panel = canvasView.mapPanel else { return }
        let snapshot = active.mapSnapshot()
        let heightChanged = panel.model.branchContent != snapshot.branchContent
            || panel.model.readFailed != snapshot.readFailed
        if panel.model.areas != snapshot.areas { panel.model.areas = snapshot.areas }
        if panel.model.terminals != snapshot.terminals { panel.model.terminals = snapshot.terminals }
        if panel.model.branchContent != snapshot.branchContent { panel.model.branchContent = snapshot.branchContent }
        if panel.model.readFailed != snapshot.readFailed { panel.model.readFailed = snapshot.readFailed }
        if heightChanged { canvasView.placePanelAndNotice() }
    }

    private func syncWorkspaceUI(syncPanels: Bool = true) {
        isSyncingWorkspace = true
        needsPanelSync = false
        defer { isSyncingWorkspace = false }
        canvasView.hasProjects = true
        let activeID = activeWorkspaceID
        canvasView.hasWorktrees = activeID != noProject.id
        if activeID == noProject.id {
            canvasView.workspaceStrip.show(list.workspaces, open: activeID, last: noProject)
            canvasView.emptyCanvasView.showWithoutProject()
        } else if let activeID, let workspace = list.workspace(activeID) {
            canvasView.workspaceStrip.show(list.workspaces, open: activeID, last: noProject)
            active.syncWorkspace(workspace)
            active.gitLabel = WorkspacePanelModel.branchLabel(of: workspace)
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
        syncWorktreeUI()
        let lists: [WorkspaceListHostView?] = [canvasView.workspacePanel, canvasView.sidebar]
        lists.forEach { $0?.updateMenu() }
        if syncPanels || needsPanelSync {
            needsPanelSync = false
            syncSearchPanel()
            syncMapPanel()
        }
        wires.refresh()
        groups.refresh()
        chats?.projectsChanged()
    }

    private func syncWorktreeUI() {
        syncWelcome()
        if isShowingProject {
            canvasView.worktreeBar.label = active.worktreeBarLabel
            if let panel = canvasView.worktreePanel {
                panel.model.report = active.worktrees.report
                panel.model.isReading = active.isReadingWorktrees
                panel.model.activeFolder = active.activeAreaFolder
                panel.model.onCanvasFolders = active.onCanvasAreaFolders
                panel.model.summaries = active.worktreeSummaries
                panel.model.isOnlyWorktreeClean = active.isOnlyWorktreeClean
                panel.model.canCreate = active.canCreateWorktree
                panel.model.removal = active.remover.state
                panel.updateMenu()
                // It is as tall as its list.
                canvasView.placePanelAndNotice()
            }
        }
        syncPanelState()
    }

    private func syncPanelState() {
        for reading in readings { sync(reading.model) }
        if panelReading != nil { canvasView.placePanelAndNotice() }
        readProjectContents()
    }

    /// At most one layout at a time, outside the main actor. Reopening the list reuses the results.
    private func readProjectContents() {
        guard !readings.isEmpty, !isReadingProjectContents else { return }
        let ids = (list.workspaces.map(\.id) + [noProject.id]).filter { projectContentsOnDisk[$0] == nil && canvases[$0]?.isLayoutRead != true }
        guard !ids.isEmpty else { return }
        let files = ids.map { ($0, layoutFile(of: $0)) }
        let kinds = Set(environment.elementTypes.map(\.element.kind))
        isReadingProjectContents = true
        Task(priority: .utility) { [weak self] in
            for (id, file) in files {
                guard let self else { return }
                guard canvases[id]?.isLayoutRead != true else { continue }
                let contents = await Task.detached(priority: .utility) { ProjectContents(file.read(), showing: kinds) }.value
                projectContentsOnDisk[id] = contents
                syncProjectContents(of: id)
            }
            self?.isReadingProjectContents = false
            self?.readProjectContents()
        }
    }

    private func syncProjectContents(of id: UUID) {
        guard !readings.isEmpty else { return }
        // The project may have been opened while the list was reading its layout.
        let contents: ProjectContents? = if let canvas = canvases[id], canvas.isLayoutRead {
            canvas.projectContents
        } else {
            projectContentsOnDisk[id]
        }
        for reading in readings where reading.model.projectContents[id] != contents {
            reading.model.projectContents[id] = contents
        }
    }

    private func sync(_ panelModel: WorkspacePanelModel) {
        panelModel.list = list
        panelModel.activeID = activeWorkspaceID
        var counts: [UUID: Int] = [:]
        var running: Set<UUID> = []
        for terminal in connection.terminals {
            counts[terminal.project, default: 0] += 1
            if terminal.program != nil { running.insert(terminal.project) }
        }
        panelModel.terminalCounts = counts
        panelModel.knowsTerminals = connection.client != nil
        panelModel.mayMissTerminals = connection.keepsPlaces || connection.keepsLayoutFiles
        panelModel.runningProjects = running
        if isShowingProject, case .repository(let items, let extent)? = active.worktrees.report {
            panelModel.worktrees = WorktreePresentation.beyondMain(items)
            panelModel.worktreesTruncated = extent == .truncated
        } else {
            panelModel.worktrees = []
            panelModel.worktreesTruncated = false
        }
        panelModel.activeAreaLabel = isShowingProject ? active.activeWorktreeLabel : nil
        panelModel.onCanvasFolders = isShowingProject ? active.onCanvasAreaFolders : []
    }

    // MARK: Folders

    /// The person chooses a folder, which becomes a project. One that already is a project comes to the screen.
    func chooseFolder() async {
        guard dataAccess != nil, !questions.isClosed else { return }
        guard let folder = await pick(message: "Escolha a pasta do projeto.", prompt: "Abrir") else { return }
        await open(folder) { await $0.chooseFolder() }
    }

    /// `look` is for a project that is not in the list yet. `again` is for when the person wants another folder.
    private func open(
        _ folder: String, look: WorkspaceLook? = nil, again: @escaping @MainActor (WorkspaceController) async -> Void
    ) async {
        guard dataAccess != nil, !questions.isClosed else { return }
        chats?.leave()
        let choice = startChoice(changingWorkspace: true), asked = notices.offers
        defer { finishWorkspaceChange(of: choice) }
        // The project of this folder may be in the list that could not be read.
        readListAgain()
        let earlier = lastReading, reading = nextReading()
        let answer = await read(folder, .git(knownCommit: nil), reading, choice) {
            $0.ask(.cannotOpen, project: "", folder: folder, then: again)
        }
        guard let report = answer else { return }
        guard dataAccess != nil, !questions.isClosed else {
            stopOpeningIndicator(of: choice)
            return
        }
        func refuse(_ report: FolderReport) {
            stopOpeningIndicator(of: choice)
            ask(report == .denied ? .denied : .cannotOpen, project: "", folder: folder, then: again)
        }
        guard case .ready(let path, _) = report else { return refuse(report) }
        let client = connection.client
        let (known, removed) = await wait { () -> (Workspace?, Workspace?) in
            if let known = await self.project(in: path, choice) { return (known, nil) }
            guard choice == self.choice else { return (nil, nil) }
            return (nil, await self.removedProject(in: path, choice))
        }
        guard dataAccess != nil, !questions.isClosed else {
            stopOpeningIndicator(of: choice)
            return
        }
        if let known, choice == self.choice { await wakeTerminals(of: known.id, choice: choice) }
        stopOpeningIndicator(of: choice)
        // Without the answers of the same service, one that is in the list could pass for new.
        guard dataAccess != nil, !questions.isClosed, choice == self.choice, let client, connection.client === client
        else { return }
        // Before anything changes, as in `locate`: its areas go along to the folder, and the person may give up.
        if let removed, removed.folder != path {
            guard await canvas(of: removed).readLayout(), dataAccess != nil, !questions.isClosed, choice == self.choice,
                  connection.client === client
            else { return }
        }
        guard let workspace = known ?? removed.flatMap({ bringBack($0, in: path) }) ?? add(path) else {
            return notices.notify(.listFull, asked: asked)
        }
        // One that the person took away from the list keeps the look it had, unless they gave it another now.
        if known == nil, let look, !look.isPlain(for: workspace) { change { $0.setLook(look, of: workspace.id) } }
        // Something else may have looked at the folder of this project later, and then that is what counts.
        let current = know(report, from: reading, of: workspace.id)
        guard case .ready = current else { return refuse(current) }
        if isShowing(workspace.id) { return notices.notifyForAMoment(.alreadyOpen(workspace.name)) }
        guard await canvas(of: workspace).readLayout(), dataAccess != nil, !questions.isClosed,
              choice == self.choice, connection.client != nil
        else { return }
        show(workspace.id, readAfter: earlier)
    }

    // MARK: The look of a project

    /// The person makes a project: its folder, its name and what tells it from the others.
    func newWorkspace(_ draft: WorkspaceDialog.Draft = WorkspaceDialog.Draft()) {
        guard canShowForm else { return }
        let dialog = form(.new, draft) { [weak self] draft in
            guard let self, let folder = draft.folder else { return }
            await open(folder, look: draft.look) { $0.newWorkspace(draft) }
        }
        dialog.chooseFolder = { [weak self] in await self?.pickForForm() }
        dialog.checkFolder = { [weak self] in await self?.problem(ofNew: $0) }
        questions.show(dialog) {}
    }

    func editWorkspace(_ id: UUID) {
        guard canShowForm, let workspace = list.workspace(id) else { return }
        var look = workspace.look
        look.displayName = CleanName.clean(workspace.name)
        let draft = WorkspaceDialog.Draft(folder: workspace.folder, look: look)
        questions.show(form(.edit, draft) { [weak self] in self?.setLook($0.look, of: id) }) {}
    }

    private var canShowForm: Bool {
        dataAccess != nil && questions.canAsk && !isPicking && canvasView.modal == nil && canvasView.loading?.isHidden != false
            && canvasView.openingView == nil && canvasView.window?.attachedSheet == nil
    }

    private func form(
        _ kind: WorkspaceDialog.Kind, _ draft: WorkspaceDialog.Draft,
        onConfirm: @escaping @MainActor (WorkspaceDialog.Draft) async -> Void
    ) -> WorkspaceDialog {
        weak var shown: WorkspaceDialog?
        let home = environment.home
        let form = WorkspaceDialog(
            kind, draft: draft, clipboard: environment.clipboard, theme: canvasView.theme,
            describe: { CleanName.withoutControls(TerminalFrameView.abbreviate($0, home: home)) }
        ) { [weak self] answer in
            self?.questions.answer(0, from: shown)
            if let answer { Task.immediate { await onConfirm(answer) } }
        }
        form.announce = { [weak self] in self?.environment.announce($0) }
        shown = form
        return form
    }

    /// As `pick`, over the form.
    private func pickForForm() async -> String? {
        guard !isPicking else { return nil }
        isPicking = true
        defer {
            isPicking = false
            active.tellFailureLater()
        }
        return await environment.folderPicker.pick(message: "Escolha a pasta do projeto.", prompt: "Escolher")
    }

    /// Only a quick look, so that the person knows before they go on. `open` reads the folder all the way.
    private func problem(ofNew folder: String) async -> String? {
        func isKnown(_ path: String) -> String? {
            list.workspace(at: path).map { "Esta pasta já é do projeto “\(CleanName.clean($0.name))”." }
        }
        // The folder may come with a slash at the end.
        if let known = isKnown(URL(filePath: folder).path) { return known }
        let answer: FolderReport?? = await ServiceConnection.race(environment.silenceLimit, environment.silenceClock) {
            [weak self] in await self?.inspect(folder, .presence)
        }
        // Whatever is wrong with the service shows when the person goes on.
        guard case let report?? = answer else { return nil }
        switch report {
        case .ready(let path, _): return isKnown(path)
        case .denied: return "O macOS não permitiu ler esta pasta."
        case .missing, .volumeMissing, .notResponding: return "A pasta mudou de lugar ou está indisponível."
        }
    }

    private func setLook(_ look: WorkspaceLook, of id: UUID) {
        change { $0.setLook(look, of: id) }
        if let workspace = list.workspace(id) { canvases[id]?.syncWorkspace(workspace) }
        syncWorkspaceUI()
        saveList()
    }

    /// The one on the screen has nowhere to go, and nobody would see the terminals of another.
    private func whyStays(_ id: UUID) -> String? {
        if id == activeWorkspaceID { return "Este projeto está aberto. Vá para outro antes de remover." }
        // Without the service the list of terminals is empty, and not because there are none.
        guard connection.client != nil else { return "Espere o serviço do Nexo voltar para remover este projeto." }
        let isBusy = canvases[id].map { $0.isOpeningTerminal || $0.creator.isMaking || $0.remover.isRemoving } ?? false
        guard isBusy || connection.terminals.contains(where: { $0.project == id }) else { return nil }
        return "Este projeto tem terminais. Encerre-os antes de remover."
    }

    private func askRemoval(of id: UUID) {
        guard canShowForm, whyStays(id) == nil, let workspace = list.workspace(id) else { return }
        questions.show(.workspaceRemoval(CleanName.clean(workspace.name))) { [weak self] answer in
            // Something may have opened in it meanwhile.
            guard answer == 1, let self, whyStays(id) == nil else { return }
            _ = canvases[id]?.saveBeforeLeaving()
            change { $0.remove(id) }
            syncWorkspaceUI()
            saveList()
        }
    }

    /// The person gave up on the folder being read. Its answer changes nothing.
    func cancelReading() { startChoice() }

    /// From here on, whatever the person was waiting for changes nothing. Returns the number of the new choice.
    @discardableResult
    private func startChoice(changingWorkspace: Bool = false) -> Int {
        choice += 1
        stopWaiting?()
        stopWaiting = nil
        canvasView.isChangingWorkspace = changingWorkspace
        handoffs.projectWillChange()
        stopOpeningIndicator()
        if !changingWorkspace { active.resumeMissingReopen() }
        return choice
    }

    /// For what the last choice needs from the service. Another choice, or giving up on this one, also ends the wait: a
    /// service that stopped answering would hold one more each time.
    private func wait<R: Sendable>(_ work: @escaping @MainActor () async -> R) async -> R {
        let task = Task.immediate { await work() }
        stopWaiting = { task.cancel() }
        return await task.value
    }

    private func finishWorkspaceChange(of choice: Int) {
        guard choice == self.choice else { return }
        canvasView.isChangingWorkspace = false
        active.resumeRestoreChoice()
        active.resumeMissingReopen()
    }

    /// The person shows where the folder of this project is now. Until the new one proves to be the same project, nothing
    /// changes.
    func locate(_ id: UUID) async {
        // What identifies the project may be only in the list that could not be read, and without it no folder is accepted.
        guard readListAgain() else { return notices.notify(.listNotSaved, asked: notices.offers) }
        guard let workspace = list.workspace(id) else { return }
        let folder = await pick(
            message: "Localize a pasta de \(CleanName.clean(workspace.name)).", prompt: "Localizar", isLocation: true
        )
        guard let folder else {
            if isShowing(id) { await active.reopenShells(backIn: workspace.folder) }
            active.resumeMissingReopen()
            return
        }
        canvases[id]?.choseAnother(for: workspace.folder)
        let choice = startChoice(changingWorkspace: true)
        locatingChoice = choice
        defer {
            if locatingChoice == choice { locatingChoice = nil }
            finishWorkspaceChange(of: choice)
            active.resumeMissingReopen()
        }
        let earlier = lastReading, reading = nextReading()
        // With a known commit, Git is what decides.
        let check = FolderCheck.git(knownCommit: workspace.firstCommit, waitsForGit: workspace.firstCommit != nil)
        let answer = await read(folder, check, reading, choice) {
            $0.ask(.cannotOpen, project: workspace.name, folder: folder) { await $0.locate(id) }
        }
        guard let report = answer else { return }
        func refuse(_ problem: FolderProblem) {
            stopOpeningIndicator(of: choice)
            ask(problem, project: workspace.name, folder: folder) { await $0.locate(id) }
        }
        guard case .ready(let path, let git) = report else { return refuse(report == .denied ? .denied : .cannotOpen) }
        let client = connection.client, owner = await wait { await self.project(in: path, choice) }
        stopOpeningIndicator(of: choice)
        guard choice == self.choice, let client, connection.client === client else { return }
        if let owner, owner.id != id { return refuse(.otherProject) }
        // Without a known commit there is nothing to compare.
        if let commit = workspace.firstCommit {
            switch git {
            case .repository(_, _, firstCommit: commit): break
            case .repository, .none: return refuse(.otherProject)
            case .unreadable, .notChecked: return refuse(.unconfirmed)
            }
        }

        // Before anything changes: the person may give up when the layout is damaged.
        guard await canvas(of: workspace).readLayout(), choice == self.choice, connection.client != nil else { return }
        // Something else may have looked at the same folder later, and then that is what counts.
        if path == workspace.folder {
            let current = know(report, from: reading, of: id)
            guard case .ready = current else { return refuse(current == .denied ? .denied : .cannotOpen) }
        }
        change { $0.relocate(id, to: path) }
        canvases[id]?.move(to: path, takingAreas: true)
        files.projectMoved(id)
        saidDenied.remove(id)
        if path != workspace.folder {
            forgetReadings(of: id)
            know(report, from: reading, of: id)
        }
        if isShowing(id) {
            syncWorkspaceUI()
            saveList()
            active.worktrees.refresh()
        } else {
            show(id, readAfter: earlier)
        }
        finishWorkspaceChange(of: choice)
        notices.notifyForAMoment(.folderLocated(path: path, restored: !canvasView.elementViews.isEmpty))
        // Only these, each one in its own folder. The whole list would also look at the old one, where there may be another.
        await active.reopenShells(movedFrom: workspace.folder, to: path)
    }

    /// As with a folder the person shows, the known commit tells whether it is the same project: to the service any repository
    /// there would do.
    private func isInPlace(_ workspace: Workspace) async -> Bool {
        let check = FolderCheck.git(knownCommit: workspace.firstCommit, waitsForGit: workspace.firstCommit != nil)
        guard case .ready(_, let git)? = await inspect(workspace.folder, check) else { return false }
        guard let commit = workspace.firstCommit else { return true }
        return if case .repository(_, _, firstCommit: commit) = git { true } else { false }
    }

    private func pick(message: String, prompt: String, isLocation: Bool = false) async -> String? {
        guard !isPicking, canvasView.modal == nil, canvasView.loading?.isHidden != false, canvasView.openingView == nil else { return nil }
        isPicking = true
        isPickingLocation = isLocation
        if isLocation {
            connection.cancelAutomaticReopen()
            active.holdFoldersGivenUp()
        }
        defer {
            isPicking = false
            isPickingLocation = false
            active.tellFailureLater()
        }
        return await environment.folderPicker.pick(message: message, prompt: prompt)
    }

    /// What the service says of a folder the person has just chosen. `nil` without an answer, or if meanwhile the person
    /// chose something else. With one, the card stays until `stopOpeningIndicator`: there may be more to wait for.
    private func read(
        _ folder: String, _ check: FolderCheck, _ reading: Int, _ choice: Int,
        onSilence: @escaping @MainActor (WorkspaceController) -> Void
    ) async -> FolderReport? {
        guard await connection.connect() != nil, choice == self.choice else { return nil }
        startOpeningIndicator(for: folder, choice: choice, onSilence: onSilence)
        let answer = await wait { await self.inspect(folder, check) }
        guard let report = answer, choice == self.choice else {
            stopOpeningIndicator(of: choice)
            return nil
        }
        // The folder may come with a slash at the end.
        if report == .denied, let known = list.workspace(at: URL(filePath: folder).path) {
            know(report, from: reading, of: known.id)
        }
        return report
    }

    /// Says which folder is being read, once that takes a while. `onSilence` is for a service that stopped answering anything,
    /// and by then the choice was given up.
    private func startOpeningIndicator(
        for folder: String, choice: Int, onSilence: @escaping @MainActor (WorkspaceController) -> Void
    ) {
        openingTask?.cancel()
        let delay = environment.openingDelay
        openingTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.choice == choice else { return }
            let model = OpeningModel(projectName: Workspace.name(of: folder), theme: self.canvasView.theme) { [weak self] in
                self?.cancelReading()
            }
            self.canvasView.show(opening: OpeningHostView(model: model))
            guard await self.isServiceSilent(), !Task.isCancelled, self.choice == choice else { return }
            self.startChoice()
            onSilence(self)
        }
    }

    /// Only comes back when it is, or when nobody waits for the folder any more. A slow disk, a slow Git and the question of
    /// macOS about the folder do not count: the service answers this from another place, and at once.
    private func isServiceSilent() async -> Bool {
        while let client = connection.client {
            let clock = environment.silenceClock
            try? await clock.sleep(for: environment.silenceCheck)
            guard !Task.isCancelled else { return false }
            let answer = await ServiceConnection.race(environment.silenceLimit, clock) {
                _ = try? await client.request(.clock, as: Int.self, isCancellable: true)
                return true
            }
            if answer == nil { return !Task.isCancelled }
        }
        return false
    }

    /// Another choice may already have its own.
    private func stopOpeningIndicator(of choice: Int) {
        if choice == self.choice { stopOpeningIndicator() }
    }

    private func stopOpeningIndicator() {
        openingTask?.cancel()
        openingTask = nil
        canvasView.show(opening: nil)
    }

    /// `nil` when the service is gone, and then the canvas already says so, or when nobody waits for the answer any more.
    private func inspect(_ folder: String, _ check: FolderCheck) async -> FolderReport? {
        guard let client = connection.client else { return nil }
        let report = try? await client.request(.inspectFolder(folder, check), as: FolderReport.self, isCancellable: true)
        // The answer may arrive just before whoever asked gives up, and then it changes nothing either.
        return connection.client === client && !Task.isCancelled ? report : nil
    }

    /// Every reading of the folder of a project comes through here, to know whether macOS lets Nexo in.
    private func inspect(_ workspace: Workspace, _ check: FolderCheck) async -> FolderReport? {
        let reading = nextReading()
        guard let report = await inspect(workspace.folder, check) else { return nil }
        // The person may have shown another folder meanwhile.
        guard list.workspace(workspace.id)?.folder == workspace.folder else { return report }
        if case .git = check { return know(report, from: reading, of: workspace.id) }
        // Being denied is as certain in a quick one, and what began before it no longer gives the access back.
        if report == .denied { return know(report, from: reading, of: workspace.id) }
        // Otherwise it says little, and nothing when one that began later has already answered.
        if let newest = newestReadings[workspace.id], newest.number > reading { return newest.report }
        return report
    }

    private func nextReading() -> Int {
        lastReading += 1
        return lastReading
    }

    /// Returns what counts from here on. On a busy Mac the answers come out of order, and one that began before the last
    /// one known is already old. What it says of Git goes to the list here and nowhere else, so the panel never takes for
    /// certain something that the list does not have.
    @discardableResult
    private func know(_ report: FolderReport, from reading: Int, of id: UUID) -> FolderReport {
        let git: GitState = switch report {
        case .ready(_, let git): git
        case .denied: .unreadable
        case .missing, .volumeMissing, .notResponding: .notChecked
        }
        let hasGit = report != .denied && git != .notChecked
        if let newest = newestReadings[id], newest.number > reading {
            // The newer one may have only opened the folder, and then this is the last that Git said.
            guard hasGit, case .ready(_, git: .notChecked) = newest.report, reading > newestGitReadings[id, default: 0]
            else { return newest.report }
            newestGitReadings[id] = reading
            note(git, of: id)
            return report
        }
        if hasGit { newestGitReadings[id] = reading }
        newestReadings[id] = (reading, report)
        note(git, of: id)
        switch report {
        case .denied: deniedProjects.insert(id)
        case .ready:
            // Its shells failed because of that, even if the project never came to the screen.
            if deniedProjects.remove(id) != nil, let workspace = list.workspace(id) { canvas(of: workspace).folderIsBack() }
        case .missing, .volumeMissing, .notResponding: break
        }
        return report
    }

    /// What the folder of a project has to say before anything on the canvas changes for it. Only a complete reading tells
    /// that macOS does not let Nexo in, and while macOS asks the person about it there is no answer. A Git that takes too long
    /// does not keep the project from opening: the service then answers without it. Once nobody waits, nothing else is read,
    /// or macOS could ask about a project the person gave up on.
    private func look(at workspace: Workspace, while isWanted: () -> Bool) async -> FolderReport? {
        guard let presence = await inspect(workspace, .presence), isWanted() else { return nil }
        guard FolderProblem(presence) == nil else { return presence }
        let complete = await inspect(workspace, .git(knownCommit: workspace.firstCommit))
        return isWanted() ? complete : nil
    }

    /// `path` is as on the disk, and was just opened. The list may have the same folder in another way: only the case of a
    /// name changed, or it came through a link. The last name is the same then, and only the service can tell the rest.
    private func project(in path: String, _ choice: Int) async -> Workspace? {
        if let exact = list.workspace(at: path) { return exact }
        let name = Workspace.name(of: path)
        for candidate in list.workspaces where candidate.folderName.caseInsensitiveCompare(name) == .orderedSame {
            let report = await inspect(candidate, .git(knownCommit: candidate.firstCommit))
            guard choice == self.choice else { return nil }
            if case .ready(path, _) = report { return candidate }
        }
        return nil
    }

    /// The same, among the ones the person took away from the list. They did not choose the folders of those, so none is
    /// opened: see `FolderIdentity`. A link may have any name.
    private func removedProject(in path: String, _ choice: Int) async -> Workspace? {
        let exact = list.removedWorkspaces(at: path)
        if let found = await proven(exact, in: path, choice) { return found }
        let others = (list.removed ?? []).filter { other in !exact.contains { $0.id == other.id } }
        guard choice == self.choice, !others.isEmpty else { return nil }
        let places = await ServiceConnection.race(environment.silenceLimit, environment.silenceClock) {
            await FolderIdentity.places(of: path, in: others.map(\.folder))
        }
        return await proven((places ?? []).map { others[$0] }, in: path, choice)
    }

    /// The first of these that is the project in this folder. Another one may have taken its place, or a link may lead somewhere
    /// else now. So with a known commit Git has to say that it is there, as in `locate`. Only the folder the person chose is read.
    private func proven(_ candidates: [Workspace], in path: String, _ choice: Int) async -> Workspace? {
        for candidate in candidates {
            guard choice == self.choice else { return nil }
            // Without one there is nothing to compare.
            guard let commit = candidate.firstCommit else { return candidate }
            let report = await inspect(path, .git(knownCommit: commit, waitsForGit: true))
            guard case .ready(_, let git)? = report, case .repository(_, _, firstCommit: commit) = git else { continue }
            return candidate
        }
        return nil
    }

    /// What was known is of another folder.
    private func forgetReadings(of id: UUID) {
        deniedProjects.remove(id)
        newestReadings[id] = nil
        newestGitReadings[id] = nil
    }

    /// Reads the folder of a project all the way, with its repository. Nothing waits for this, and Git may take long.
    @discardableResult
    private func readGit(of id: UUID) async -> FolderReport? {
        guard let workspace = list.workspace(id),
              let report = await inspect(workspace, .git(knownCommit: workspace.firstCommit, waitsForGit: true)),
              // The person may have shown another folder meanwhile.
              list.workspace(id)?.folder == workspace.folder
        else { return nil }
        // While another folder is being read, it waits for the next time.
        if report == .denied, isShowing(id), !hasLiveTerminals(id), canvasView.modal == nil, openingTask == nil,
           saidDenied.insert(id).inserted { tell(.denied, about: workspace) }
        return report
    }

    /// Only for `know`.
    private func note(_ git: GitState, of id: UUID) {
        let commit = list.workspace(id)?.firstCommit
        switch git {
        case .notChecked: return
        case .none:
            noCommits.remove(id)
            change { $0.update(id, usesGit: false, branch: nil, firstCommit: nil) }
        case .unreadable:
            noCommits.remove(id)
            change { $0.update(id, usesGit: nil, branch: nil, firstCommit: nil) }
        case .repository(let branch, let hasCommits, let firstCommit):
            if hasCommits { noCommits.remove(id) } else { noCommits.insert(id) }
            change { $0.update(id, usesGit: true, branch: branch, firstCommit: firstCommit) }
        }
        syncWorkspaceUI()
        // The branch waits for the next change in the list. What identifies the project does not.
        if list.workspace(id)?.firstCommit != commit { saveList() }
    }

    /// The shell did not open in a project. If its folder is why, says so. See `NoticeBoard.notifyInTurn` for `asked`.
    private func openFailed(in id: UUID, asked: Int) async {
        guard let workspace = list.workspace(id) else { return notices.notify(.shellFailedToOpen, asked: asked) }
        guard let report = await inspect(workspace, .git(knownCommit: workspace.firstCommit)) else { return }
        guard let problem = FolderProblem(report) else { return notices.notify(.shellFailedToOpen, asked: asked) }
        if id == active.workspace.id { tell(report == .missing ? .gone : problem, about: workspace) }
    }

    /// What the folder of a terminal without a shell says. A question on the screen, or a folder being read, comes first, and
    /// then this waits for the next time.
    private func checkFolder(_ folder: String, ofTerminalIn id: UUID) async -> FolderReport? {
        guard let workspace = list.workspace(id) else {
            return await inspect(folder, id == noProject.id ? .presence : .git(knownCommit: nil))
        }
        let isOfProject = folder == workspace.folder
        let report = await (
            isOfProject ? inspect(workspace, .git(knownCommit: workspace.firstCommit)) : inspect(folder, .git(knownCommit: nil))
        )
        guard report == .denied, isShowing(id) else { return report }
        guard isOfProject ? !saidDenied.contains(id) : !saidDeniedFolders.contains(folder) else { return report }
        guard canvasView.modal == nil, openingTask == nil else { return nil }
        if isOfProject { saidDenied.insert(id) } else { saidDeniedFolders.insert(folder) }
        ask(.denied, project: workspace.name, folder: folder) { await $0.canvas(of: workspace).locate(folder) }
        return report
    }

    /// The folder of a project has a problem, and the person can show where it is.
    private func tell(_ problem: FolderProblem, about workspace: Workspace) {
        ask(problem, project: workspace.name, folder: workspace.folder) { await $0.locate(workspace.id) }
    }

    private func ask(
        _ problem: FolderProblem, project: String, folder: String, then next: @escaping (WorkspaceController) async -> Void
    ) {
        questions.show(problem.dialog(project: project, folder: folder, home: environment.home)) { [weak self] answer in
            guard answer == 1 else { return }
            Task { if let self { await next(self) } }
        }
    }

    /// ⌘W. See `CanvasController.closeFocused`.
    func closeFocused() { active.closeFocused() }

    private func canvas(of workspace: Workspace) -> CanvasController {
        if let canvas = canvases[workspace.id] { return canvas }
        let canvas = CanvasController(
            workspace: workspace, hasProject: workspace.id != noProject.id, canvasView: canvasView, connection: connection, notices: notices, questions: questions,
            opener: opener, secureInput: secureInput, layoutFile: layoutFile(of: workspace.id), environment: settings
        )
        canvas.onOpenFailed = { [weak self] in await self?.openFailed(in: workspace.id, asked: $0) }
        canvas.onShellFailed = { [weak self] in await self?.checkFolder($0, ofTerminalIn: workspace.id) }
        canvas.onLocateProject = { [weak self] in await self?.locate(workspace.id) }
        canvas.onToolActivate = { [weak self] in
            guard let self, isShowingProject else { return }
            Task { await self.readGit(of: workspace.id) }
        }
        // Weak, or the canvas would keep itself alive.
        canvas.onWorktreesChange = { [weak self, weak canvas] in
            guard let self, active === canvas else { return }
            syncWorktreeUI()
        }
        canvas.onProjectContentsChange = { [weak self] in self?.syncProjectContents(of: workspace.id) }
        canvas.onMapChange = { [weak self, weak canvas] in
            guard let self, active === canvas else { return }
            if isSyncingWorkspace {
                needsPanelSync = true
                return
            }
            syncMapPanel()
            syncSearchPanel()
            wires.refresh()
            groups.refresh()
        }
        canvas.onShowElement = { [weak self] in
            self?.notes.show($0, of: workspace.id)
            self?.files.show($0, of: workspace.id)
        }
        canvas.onDeleteNotes = { [weak self] in self?.notes.delete($0, of: workspace.id) }
        canvas.lostElements = { [weak self] in
            guard let self else { return [] }
            return notes.lost(of: workspace.id, placed: $0) + files.lost(of: workspace.id, placed: $0)
        }
        canvas.onEnter = { [weak self] in
            self?.notes.projectCame(workspace.id)
            self?.files.projectCame(workspace.id)
        }
        canvas.onLeave = { [weak self] in
            self?.notes.projectLeaves()
            self?.files.projectLeaves(workspace.id)
        }
        canvas.onGroup = { [weak self] in self?.groups.propose($0) }
        canvas.onGroupGone = { [weak self, weak canvas] in
            if let self, active === canvas { groups.gone($0) }
        }
        canvas.lostInWires = { [weak self] in self?.wires.lost(closing: $0) }
        canvas.keepsConversation = { [weak self] in self?.groups.keepsConversation($0) == true }
        canvas.onShowWorktrees = { [weak self] in self?.openWorktreePanel() }
        canvas.projectFolders = { [weak self] in self?.list.workspaces.map(\.folder) ?? [] }
        canvas.isProjectLocating = { [weak self] in self?.isLocating == true }
        canvas.isProjectInPlace = { [weak self] in
            guard let self else { return false }
            // There is no project that could be another one now.
            if workspace.id == noProject.id {
                if case .ready? = await inspect(workspace.folder, .presence) { return true }
                return false
            }
            guard let current = list.workspace(workspace.id) else { return false }
            return await isInPlace(current)
        }
        canvases[workspace.id] = canvas
        return canvas
    }

    private func layoutFile(of id: UUID) -> LayoutFile { LayoutFile(base: environment.base, id: id) }

    // MARK: Quit

    /// The disk task can signal a capture even while the main actor is handling the timeout.
    private final class DataCheck: Sendable {
        private struct State {
            var finished = false
            var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        }
        private let state: Mutex<State>
        var isFinished: Bool { state.withLock { $0.finished } }

        init(isFinished: Bool = false) { state = Mutex(State(finished: isFinished)) }

        func finish() {
            let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
                state.finished = true
                let pending = Array(state.waiters.values)
                state.waiters.removeAll()
                return pending
            }
            for waiter in waiters { waiter.resume() }
        }

        func wait() async {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let done = state.withLock { state -> Bool in
                        if state.finished || Task.isCancelled { return true }
                        state.waiters[id] = continuation
                        return false
                    }
                    if done { continuation.resume() }
                }
            } onCancel: {
                let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
                waiter?.resume()
            }
        }
    }

    private func waitForDataCheck() async {
        // The timeout cancels only this wait. The check still belongs to the window if the person stays.
        let check = dataCheck
        _ = await ServiceConnection.race(environment.timeout, environment.silenceClock) { await check.wait() }
    }

    private func releaseDataAccess() {
        if let dataAccess { try? dataAccess.close() }
        dataAccess = nil
    }

    private func quitOnSystemExit<C: Clock>(clock: C) async -> Bool where C.Duration == Duration {
        let deadline = clock.now.advanced(by: environment.systemExitLimit)
        connection.openings.leave()
        updates?.leave()
        if let save = updates?.pendingSave {
            // It may have begun before the last thing that the person wrote, and may not end in time.
            if dataAccess != nil {
                notes.hold()
                notes.save()
                files.hold()
                files.save()
            }
            let remaining = clock.now.duration(to: deadline)
            let completed: Void? = remaining > .zero
                ? await ServiceConnection.race(remaining, clock) { await save.value }
                : nil
            if completed == nil {
                questions.isClosed = true
                questions.answer(nil)
                return true
            }
        }
        if updates?.state == .finished { return true }
        // What is on the canvas is what goes to the disk, and a gesture halfway through is not in the document.
        canvasView.cancelArranging()
        if dataAccess != nil && (connection.isOfOtherVersion || isChoosingLayout) {
            updates?.leave()
            questions.isClosed = true
            // The files of the notes are not of the service, and nothing covers what was just written in them.
            notes.hold()
            notes.save()
            files.hold()
            questions.answer(nil)
            let remaining = clock.now.duration(to: deadline)
            if remaining > .zero { _ = await files.save(within: remaining, clock) }
            return true
        }
        questions.isClosed = true
        questions.answer(nil)
        _ = saveEverything()
        notes.hold()
        notes.save()
        // All of it is in drafts from here on, and the files get it while the service ends.
        files.hold()
        files.save()
        let beforeDraft = clock.now.duration(to: deadline)
        if beforeDraft > .zero { await chats?.saveDraft(within: min(beforeDraft, Self.draftLimit)) }
        // Nobody can give up on this one, so it may also arrive late.
        let remaining = clock.now.duration(to: deadline)
        if remaining > .zero {
            _ = await connection.end(within: remaining, clock: clock) { client, _ in
                try await client.request(.systemExit, as: QuitResult.self)
            }
        }
        let rest = clock.now.duration(to: deadline)
        if rest > .zero { _ = await files.save(within: rest, clock) }
        return true
    }

    /// True when the app may go. `systemExit` is when the Mac shuts down, restarts or logs out: nothing is asked, and it
    /// does not wait for long.
    func quit(systemExit: Bool = false) async -> Bool {
        if updates?.state == .finished { return true }
        if !systemExit, updates?.isEnding == true { return false }
        // Before anything is on its way out: what they wrote is only here.
        if !systemExit {
            guard await feedback.mayLeave(show: { bringForward() }) else { return false }
        }
        if dataAccess == nil {
            if systemExit {
                updates?.leave()
            } else {
                guard !waitingToQuit, !questions.isLeaving else { return false }
                if !dataCheck.isFinished {
                    waitingToQuit = true
                    await waitForDataCheck()
                    waitingToQuit = false
                }
                guard !questions.isClosed else { return false }
            }
            // A data question can already be on screen even when the timer woke us first.
            if dataAccess == nil, systemExit || (dataCheck.isFinished && !notices.has(.otherVersion)) {
                updates?.leave()
                openingData?.cancel()
                dataCheck.finish()
                questions.isClosed = true
                questions.answer(nil)
                return true
            }
        }
        if systemExit { return await quitOnSystemExit(clock: environment.systemExitClock) }
        if updates?.isEnding == true { return false }
        if updates?.state == .finished { return true }
        // What is on the canvas is what goes to the disk, and a gesture halfway through is not in the document.
        canvasView.cancelArranging()
        if dataAccess != nil && (connection.isOfOtherVersion || isChoosingLayout) {
            updates?.leave()
            questions.isClosed = true
            // The files of the notes are not of the service, and nothing covers what was just written in them.
            notes.hold()
            notes.save()
            files.hold()
            _ = await files.save(within: Self.fileLimit)
            return true
        }
        guard !questions.isLeaving else { return false }
        questions.isLeaving = true
        defer {
            questions.isLeaving = false
            resumeOpening?.resume()
            resumeOpening = nil
        }
        // Nothing the person was waiting for comes over the question, nor takes it away.
        startChoice()
        questions.answer(nil)
        let flow = QuitFlow(
            saveLayout: { self.dataAccess == nil || self.saveEverything() },
            end: { confirmed, saving in
                guard self.dataAccess != nil else { return .silent }
                return await self.connection.end(within: self.environment.timeout) { client, deadline in
                    try await client.quit(confirmed: confirmed.terminals, chats: confirmed.chats, saving: saving, before: deadline)
                }
            },
            ask: { question in
                self.bringForward()
                let answer = await self.questions.askAboutLeaving(.question(question, home: self.environment.home))
                return answer.map { question.answers[$0] } ?? .cancel
            },
            saveNotes: {
                self.notes.hold()
                return self.dataAccess == nil || self.notes.save()
            },
            saveFiles: { isInsisting in
                self.files.hold()
                guard self.dataAccess != nil else { return .none }
                let chatSaved = await self.chats?.saveDraft(within: Self.draftLimit) ?? true
                let filesResult = await self.files.save(within: isInsisting ? self.environment.timeout : Self.fileLimit)
                guard chatSaved else { return .chatNotSaved }
                return filesResult
            }
        )
        guard await flow.run() else {
            questions.isLeaving = false
            notes.release()
            files.release()
            // What went wrong meanwhile was waiting for this.
            active.tellFailure()
            return false
        }
        updates?.leave()
        finishSaving()
        return true
    }

    private func finishSaving() {
        connection.openings.leave()
        // The app is going, and whatever still arrives has nobody to be told to.
        questions.isClosed = true
        openingData?.cancel()
        dataCheck.finish()
        // Saved, or left as it was because the person said so.
        canvases.values.forEach { $0.stopSaving() }
        // `hold` came before the last answer about them. With something still to save, the person gave up on it.
        notes.save()
        notes.close()
        files.close()
        keepsListFile = true
    }

    /// The Dock can also ask the app to quit, with the window out of sight or behind another app. macOS may refuse to make
    /// this the app in use, and even then the window has to be on top.
    private func bringForward() {
        if NSApplication.shared.isHidden { NSApplication.shared.unhide(nil) }
        environment.activate()
        guard let window = canvasView.window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    /// The places of the terminals in every project, also in the ones out of view, and the list. False when something could
    /// not be saved.
    private func saveEverything() -> Bool {
        let layouts = canvases.values.map { $0.saveBeforeLeaving() }
        return saveList() && !layouts.contains(false)
    }

    // MARK: Service

    private func connected() {
        // No live terminal stays out of reach, even if the list was lost.
        for terminal in connection.terminals where terminal.project != noProject.id {
            change { $0.adopt(terminal.project, folder: terminal.folder) }
        }
        saveList()
        // Otherwise the folder comes first. See `settle`.
        var showedTerminals = false
        if isShowingProject, active.isSettled || hasLiveTerminals(active.workspace.id) {
            let isBack = active.isSettled
            active.showTerminals()
            showedTerminals = true
            // On the way in `showTerminals` asks.
            if isBack { active.worktrees.refresh() }
        }
        canvases.values.forEach { $0.remover.serviceIsBack() }
        syncWorkspaceUI(syncPanels: !showedTerminals)
        lookAtRecentFolders()
    }

    // MARK: List and notices

    private func change(_ change: @escaping (inout WorkspaceList) -> Void) {
        change(&list)
        changesBeforeReading?.append(change)
    }

    /// One that was taken away, as it was, in the folder as it is on the disk: the link it had may lead to another one later.
    /// `nil` when no other fits in the list.
    private func bringBack(_ removed: Workspace, in folder: String) -> Workspace? {
        guard !list.isFull else { return nil }
        let id = removed.id
        change { $0.bringBack(id, in: folder) }
        if removed.folder != folder {
            canvases[id]?.move(to: folder, takingAreas: true)
            saidDenied.remove(id)
            forgetReadings(of: id)
        }
        return list.workspace(id)
    }

    /// `nil` when no other fits in the list.
    private func add(_ folder: String) -> Workspace? {
        guard !list.isFull else { return nil }
        let workspace = list.open(folder: folder)
        // In the list still to be read this folder may be of another project, and both stay.
        changesBeforeReading?.append {
            $0.adopt(workspace.id, folder: folder)
            $0.touch(workspace.id)
        }
        return workspace
    }

    /// True when the file is known, now or before. Until then nothing may take its place.
    @discardableResult
    private func readListAgain() -> Bool {
        guard let changes = changesBeforeReading else { return true }
        let result = file.read()
        if case .unreadable = result { return false }
        changesBeforeReading = nil
        switch result {
        case .current(let saved):
            savedList = saved
            list = changes.reduce(into: saved) { $1(&$0) }
        case .recovered(previous: let previous?):
            list = changes.reduce(into: previous) { $1(&$0) }
        case .newerVersion:
            keepNewerList()
        case .missing, .recovered(previous: nil), .unreadable:
            break
        }
        separateNoProject()
        // The previous copy may have had an older folder.
        for (id, canvas) in canvases {
            if let folder = list.workspace(id)?.folder, folder != canvas.workspace.folder { canvas.move(to: folder) }
        }
        if lacksList, !list.workspaces.isEmpty {
            lacksList = false
            // Nobody asked for the canvas without a project, and there is nothing on it to go on with.
            if activeWorkspaceID == noProject.id, active.document.nodes.isEmpty { showWelcome(.recentOnly(list.workspaces)) }
        }
        syncWorkspaceUI()
        return true
    }

    private func keepNewerList() {
        keepsListFile = true
        notices.dismiss(.listNotSaved)
        notices.notify(.newerList)
        notes.projectsMayNotLast()
        files.projectsMayNotLast()
    }

    /// False when it could not be saved.
    @discardableResult
    private func saveList() -> Bool {
        guard !keepsListFile else { return true }
        guard readListAgain() else {
            notices.notify(.listNotSaved)
            return false
        }
        guard !keepsListFile else { return true }
        if isListMissing, list == WorkspaceList() { return true }
        let list = list.fitting(besides: savedList)
        guard list != savedList else {
            notices.dismiss(.listNotSaved)
            return true
        }
        do {
            try file.write(list)
            savedList = list
            isListMissing = false
            notices.dismiss(.listNotSaved)
        } catch .newerVersion {
            keepNewerList()
        } catch {
            notices.notify(.listNotSaved)
            return false
        }
        return true
    }

    private func act(on notice: CanvasNotice) {
        guard !questions.isClosed else { return }
        switch notice {
        case .update:
            guard dataAccess != nil else { return }
            updates?.runMenu()
        case .noService, .otherVersion:
            notices.dismiss(notice)
            Task {
                guard dataAccess != nil else {
                    connection.retryOpening()
                    dataCheck = DataCheck()
                    await start()
                    return
                }
                await connection.retry()
                if isShowingProject { await settle() }
            }
        case .withoutTerminals: active.retryRestore()
        case .layoutNotSaved: active.savePending()
        case .otherLayoutNotSaved(let project): canvases[project.id]?.savePending()
        case .listNotSaved: saveList()
        case .folderMissing(let folder): Task { await active.locate(folder) }
        case .shellFailedToReopen: Task { await active.reopenFailedShells() }
        case .layout(.done), .layout(.redone): active.undoLayout()
        case .layout(.undone): active.redoLayout()
        case .layout(.resizeCancelled): break
        case .alreadyOpen:
            if openPanel() { notices.dismiss(notice) }
        case .folderLocated(let path, _):
            notices.dismiss(notice)
            environment.revealFolder(path)
        case .areaRemoved(let branch):
            notices.dismiss(notice)
            chats?.leave()
            active.creator.openList(selecting: branch)
        case .removalStopped(let stranded):
            connection.dismiss(stranded)
            if stranded.state == .waiting, let place = stranded.place { environment.revealFolder(place) }
        case .merged(let request):
            notices.dismiss(notice)
            chats?.leave()
            active.comparer.open(request)
        case .handoffWaiting(let question, _): Task.immediate { await self.handoffs.review(question) }
        case .handoffRefused: handoffs.dismiss(notice)
        case .codexCanContinue, .codexUnknown: Task.immediate { await self.handoffs.explain(notice) }
        case .opensAlways, .stillOpens: opener.askAgain()
        case _ where notice.isAboutWire: wires.act(on: notice)
        case _ where notice.isAboutGroup: groups.act(on: notice)
        case .notes(let notice): notes.act(on: notice)
        case .markdown(let notice): files.act(on: notice)
        default: notices.dismiss(notice)
        }
    }
}

extension WorkspaceController: WireWindow {
    var canvasOnScreen: CanvasController? { isShowingProject && active.isOnScreen ? active : nil }

    func explainCodexConnection() { handoffs.show(.connect) }
}

extension WorkspaceController: NoteWindow {
    var projectsWithNotes: [UUID] { list.workspaces.map(\.id) + [noProject.id] }

    /// The ones opened while the list is of a newer version get another id each time.
    func isLasting(_ project: UUID) -> Bool {
        !keepsListFile || project == noProject.id || savedList?.workspace(project) != nil
    }

    func placeName(ofNote id: UUID, in project: UUID) -> String? { canvases[project]?.placeName(ofElement: id) }
}

extension WorkspaceController: MarkdownWindow {
    func canvas(ofProject id: UUID) -> CanvasController? { canvases[id] }
    func folder(ofProject id: UUID) -> String? { workspace(id)?.folder }
    func isWithoutProject(_ project: UUID) -> Bool { project == noProject.id }

    var folderInUse: String? {
        guard let project = activeWorkspaceID, let folder = folder(ofProject: project) else { return nil }
        // Empty for an area whose worktree is not there.
        return active.activeAreaFolder.flatMap { $0.isEmpty ? nil : $0 } ?? folder
    }

    var canAskByItself: Bool { canAskAboutHandoff(isExpected: false) && !questions.isWriting }
}

extension TerminalState {
    /// In the folder of this project, or below it. By bytes: an accent after the slash joins it in one character.
    func isInFolder(of workspace: Workspace) -> Bool {
        folder == workspace.folder || folder.utf8.starts(with: (workspace.folder + "/").utf8)
    }
}

extension WorkspaceController: HandoffWindow {
    var projectOnScreen: UUID? { activeWorkspaceID }

    func name(ofProject id: UUID) -> String? { workspace(id)?.name }

    var terminalInFocus: TerminalID? { canvasView.frameViews.first(where: \.isFocused)?.id }

    var canTellAboutHandoff: Bool { canAskAboutHandoff(isExpected: false) && !canvasView.isCovered }

    func canAskAboutHandoff(isExpected: Bool) -> Bool {
        guard dataAccess != nil, isShowingProject, !canvasView.isOpeningData, active.isOnScreen, !active.isLoading,
              !active.awaitingRestoreChoice, questions.canAsk, !isPicking, !isChoosingLayout, canvasView.modal == nil,
              canvasView.welcomeView == nil, canvasView.loading == nil, canvasView.openingView == nil,
              canvasView.window?.attachedSheet == nil
        else { return false }
        return isExpected ? !canvasView.isChangingWorkspace : !canvasView.isBusy
    }

    func bringToFocus(_ terminal: TerminalID) -> Bool {
        guard connection.client != nil, active.isOnScreen, canvasView.frameView(terminal) != nil else { return false }
        // Under one of these no terminal gets the keyboard.
        closePanel()
        closeWorktreePanel()
        closeSearchPanel()
        closeAgentConnectionPanel()
        chats?.leave()
        active.bringIntoUse(terminal.value)
        return terminalInFocus == terminal
    }
}

extension WorkspaceController: ChatWindow {
    var projectsWithChats: [UUID] { list.workspaces.map(\.id) }

    func branch(ofProject id: UUID) -> String? {
        guard let workspace = list.workspace(id), workspace.usesGit == true else { return nil }
        return WorkspacePanelModel.branchLabel(of: workspace)
    }

    var canShowChat: Bool {
        dataAccess != nil && isShowingProject && questions.canAsk && !isPicking && canvasView.canShowChat
    }

    func chatWillShow() {
        closeAllPanels()
        // A chat comes back to the whole canvas.
        if canvasView.enlarged != nil { canvasView.onLeaveEnlarged?() }
    }

    func showCanvas(ofProject id: UUID) { Task.immediate { [weak self] in await self?.enter(id) } }
}

extension WorkspaceController: UpdateWindow {
    private var projectsAreIdle: Bool {
        !connection.isReopening && !canvases.values.contains {
            $0.isOpeningTerminal || $0.creator.isMaking || $0.remover.isRemoving || $0.comparer.isUnanswered
        }
    }

    var canReviewUpdate: Bool {
        guard dataAccess != nil, !canvasView.isOpeningData, !active.awaitingRestoreChoice,
              questions.canAsk, !isPicking, !isChoosingLayout, !canvasView.isBusy, projectsAreIdle,
              canvasView.window?.attachedSheet == nil,
              canvasView.loading == nil, canvasView.openingView == nil,
              canvasView.workspacePanel == nil, canvasView.worktreePanel == nil, canvasView.searchPanel == nil,
              canvasView.sidePanel == nil
        else { return false }
        // Keep the resolution alive underneath an update question. All other questions go first.
        guard let modal = canvasView.modal else { return true }
        guard let resolver = active.comparer.resolver else { return false }
        return modal === resolver.view && !resolver.view.state.isIntegrating
    }

    func updateChanged() {
        guard dataAccess != nil, let updates else { return }
        // The person asked just now.
        if case .searching(automatic: false) = updates.state { searchAsked = notices.offers }
        notices.showUpdate(updates.state.notice)
        presentUpdateIfPossible()
    }

    func updateResult(_ result: UpdateNotice) {
        guard dataAccess != nil else { return }
        // Of an update that is done, nobody asked.
        let asked: Int? = if case .done = result { nil } else { searchAsked }
        notices.notifyInTurn(.update(result), asked: asked)
    }

    private func resumeUpdates() {
        guard let updates, canReviewUpdate else { return }
        if isShowingProject, active.isOnScreen, canvasView.welcomeView == nil, canvasView.modal == nil { updates.projectOpened() }
        updates.resume()
        presentUpdateIfPossible()
    }

    private func presentUpdateIfPossible() {
        guard let updates, canReviewUpdate else { return }
        switch updates.state {
        case .found:
            guard updatePresentation == nil else { return }
            updatePresentation = Task { [weak self] in
                guard let self else { return }
                let running = await connection.inspectRunningForUpdate(within: environment.timeout)
                updatePresentation = nil
                guard case .found = updates.state, canReviewUpdate else { return }
                showUpdateDialog(busy: running?.isEmpty == false)
            }
        case .ask:
            if canvasView.modal == nil, canvasView.welcomeView == nil { showUpdateDialog() }
        case .confirm, .details, .notSaved, .chatNotSaved: showUpdateDialog()
        default: break
        }
    }

    private func stepAsideForUpdate() {
        guard let resolver = active.comparer.resolver, resolver.isShown else { return }
        resolver.view.keepKeyboard()
        resolver.stepAside()
    }

    private func showUpdateDialog(busy: Bool = false) {
        guard let updates, let dialog = DialogContent.update(
            updates.state, current: updates.current, folder: updates.folder, home: environment.home, busy: busy
        ) else { return }
        stepAsideForUpdate()
        questions.show(dialog) { [weak updates] answer in
            guard let answer else { return }
            updates?.answer(answer == 1)
        }
    }

    private func conflictsForUpdate() -> [UpdateLoss.Conflict] {
        canvases.compactMap { id, canvas in
            guard let state = canvas.comparer.resolver?.view.state, !state.choices.isEmpty else { return nil }
            return UpdateLoss.Conflict(project: id, branch: state.sourceBranch, choices: state.choices)
        }.sorted { $0.project.uuidString < $1.project.uuidString }
    }

    func inspectUpdateLoss() async -> UpdateLoss? {
        guard dataAccess != nil else { return nil }
        guard var loss = await connection.inspectRunningForUpdate(within: environment.timeout) else { return nil }
        loss.conflicts = conflictsForUpdate()
        return loss
    }

    var dataVolumeIsLow: Bool {
        // One atomic write of a layout or workspace list can require up to 8 MiB.
        guard let bytes = environment.availableBytes(environment.base) else { return false }
        return bytes < 8 * 1024 * 1024
    }

    func saveForUpdate(_ approved: UpdateLoss) async -> UpdateFlow.SaveResult {
        guard dataAccess != nil else { return .failed }
        guard projectsAreIdle else { return .waiting }
        questions.isLeaving = true
        stepAsideForUpdate()
        startChoice()
        active.finishLoading()
        let saving = LoadingView.savingUpdate(theme: canvasView.theme)
        canvasView.show(loading: saving)
        environment.announce(saving.title.text + ". " + saving.subtitle.text)
        defer {
            if !questions.isClosed {
                questions.isLeaving = false
                notes.release()
                files.release()
                if canvasView.loading === saving { canvasView.show(loading: nil) }
                active.tellFailureLater()
            }
        }
        notes.hold()
        let areNotesSaved = notes.save()
        files.hold()
        _ = await files.save(within: Self.fileLimit)
        guard await chats?.saveDraft(within: Self.fileLimit) ?? true else { return .chatNotSaved }
        // One that the person has to decide about waits in its draft, and shows again after the update.
        guard saveEverything(), areNotesSaved, files.areDraftsSafe else { return .failed }
        // The opening record is best effort, just as on a normal exit.
        connection.openings.stable()
        let result = await connection.endForUpdate(
            approved, within: environment.timeout, canEnd: { self.projectsAreIdle && self.updates?.state != .leaving }
        ) { self.conflictsForUpdate() }
        if result == .ended {
            finishSaving()
            active.worktrees.leave()
            releaseDataAccess()
        }
        return result
    }

    func finishUpdate() { environment.quit() }
}
