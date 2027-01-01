import AppKit
import NexoCanvas
import NexoProtocol

/// The canvas of one project: connects its layout file, its terminals in the service and, while it is on the screen,
/// `CanvasView`.
///
/// The service says which terminals exist. The layout says where they go. A frame appears only after the service confirms.
/// Of the other elements the layout says everything, and the service hears nothing.
@MainActor
final class CanvasController {
    private(set) var workspace: Workspace
    /// A terminal did not open, and the reason may be the folder.
    /// With what `NoticeBoard.offers` was when the person drew.
    var onOpenFailed: ((Int) async -> Void)?
    /// The shell of a terminal did not come back, and this looks at its folder. When macOS does not let Nexo in, whoever
    /// answers tells the person. `nil` when there is nothing to say yet.
    var onShellFailed: ((_ folder: String) async -> FolderReport?)?
    /// The person wants to show where the folder of the project is now.
    var onLocateProject: (() async -> Void)?
    /// The tool is on, and the next terminal is about to start in the folder of the project.
    var onToolActivate: (() -> Void)?
    /// The worktrees, active area or area set of this project changed.
    var onWorktreesChange: (() -> Void)?
    /// What the person loses in the wires of this terminal when it closes.
    var lostInWires: ((TerminalID) -> String?)?
    /// Something was said in this group, and it stays when the group ends because a terminal closed.
    var keepsConversation: ((UUID) -> Bool)?
    /// This group left the canvas with a terminal, because only one would be in it.
    var onGroupGone: ((CanvasGroup) -> Void)?
    /// The person wants to put these terminals together.
    var onGroup: (([UUID]) -> Void)?
    /// The canvas items or areas changed while the map or search panel may be open.
    var onMapChange: (() -> Void)?
    var onProjectContentsChange: (() -> Void)?
    /// The person asked for the panel of the worktrees.
    var onShowWorktrees: (() -> Void)?
    /// One that is not a terminal came to the screen, with nothing in it yet.
    var onShowElement: ((ElementFrameView) -> Void)?
    /// Delete these notes together so Undo restores all of them.
    var onDeleteNotes: (([UUID]) -> Void)?
    /// What there is of this project that has no place among these, as when the layout was lost.
    var lostElements: ((_ placed: Set<UUID>) -> [LostElement])?
    /// The project came to the screen, and is about to leave it.
    var onEnter: (() -> Void)?
    var onLeave: (() -> Void)?
    /// The folders of all the projects of the window, which a worktree may not take along.
    var projectFolders: () -> [String] = { [] }
    /// True while the person is locating a project folder, so automatic shell recovery waits.
    var isProjectLocating: (() -> Bool)?
    /// Whether what is in the folder of the project is still the project.
    var isProjectInPlace: (() async -> Bool)?
    /// What Git says of the folder of the project, as the preview shows it. `nil` while it says nothing. The name of the
    /// branch may be newer in a reading of the preview.
    var gitLabel: String? {
        didSet {
            guard isActive, gitLabel != oldValue else { return }
            showDestination()
            showAreas()
            onWorktreesChange?()
        }
    }

    private let canvasView: CanvasView
    private let connection: ServiceConnection
    private let notices: NoticeBoard
    private let questions: QuestionBoard
    private let opener: OpenTerminalFlow
    /// Of the window, whatever the project.
    private let secureInput: SecureInput
    private let layoutFile: LayoutFile
    private let environment: () -> WindowEnvironment
    private let model: CanvasModel
    /// What it shows besides the terminals.
    private let elementTypes: [ElementType]
    private(set) lazy var worktrees = WorktreeController(
        connection: connection, interval: { [environment] in environment().creationCheck }
    ) { [weak self] in
        self.flatMap { $0.isOnScreen && $0.hasProject ? $0.workspace.folder : nil }
    }
    private(set) lazy var creator: WorktreeCreator = {
        let creator = WorktreeCreator(
            canvasView: canvasView, connection: connection, questions: questions, environment: environment
        )
        creator.canvas = self
        return creator
    }()
    private(set) lazy var comparer: WorktreeCompareController = {
        let comparer = WorktreeCompareController(
            canvasView: canvasView, connection: connection, notices: notices, questions: questions, environment: environment
        )
        comparer.canvas = self
        return comparer
    }()

    private(set) lazy var remover: WorktreeRemover = {
        let remover = WorktreeRemover(
            canvasView: canvasView, connection: connection, notices: notices, questions: questions, environment: environment
        )
        remover.canvas = self
        return remover
    }()

    /// Whether this project is the one on the screen.
    private var isActive = false
    private(set) var awaitingRestoreChoice = false
    private var openings: OpeningHistory { connection.openings }
    private var kept: Set<TerminalID> { openings.kept(workspace.id) ?? [] }
    private var retryPending: Set<TerminalID> = []
    private var visibleTerminals: [TerminalState] {
        let hidden = kept
        return connection.terminals.filter { $0.project == workspace.id && !hidden.contains($0.id) }
    }
    /// The layout was put together with the terminals of the service. Until then the file stays as it is: the folder may
    /// have a problem, and the places in it are all there is to come back to.
    private(set) var isSettled = false
    /// On the screen, with its terminals.
    var isOnScreen: Bool { isActive && isSettled }
    /// Chosen before that, it waits.
    private var pendingChoice: Worktree?
    /// Drawn before that, in this order. They wait here even while the person is in another project.
    private var pendingElements: [PendingElement] = []
    private(set) var isLayoutRead = false
    private var hasCompleteLayout = false
    /// The file on the disk stays as it is in this session.
    private var keepsLayoutFile = false
    private var isLayoutNewer = false
    private var isLayoutUnreadable = false
    /// What is on the canvas is not on the disk yet.
    private var layoutPending = false
    /// The last try to save it failed, and the person knows.
    private var saveFailed = false
    /// Something the layout lost, to be told when there are terminals to look for.
    private var layoutNotice: CanvasNotice?
    /// The camera in the layout file.
    private var savedCamera: SavedCamera?
    private var cameraSave: Task<Void, Never>?
    var hasPendingCameraSave: Bool { cameraSave != nil }
    private var isChoosingFolder = false
    /// The ones the person gave up showing, until their shells are tried again.
    private var foldersGivenUp: Set<String> = []
    private var givenUpReopen: Task<Void, Never>?
    /// What is wrong with the folders whose terminals have no shell because of them.
    private var badFolders: [String: FolderProblem] = [:]
    private var folderCheck: Task<Void, Never>?
    private var missingReopen: Task<Void, Never>?
    private var needsMissingReopen = false
    /// How many times the person went to show where a folder is. An answer about the project from before one no longer counts.
    private var folderSearches = 0
    private struct LoadingState {
        var expected: Int
        var received = 0
        var connected = false
        var pending: Set<TerminalID> = []
        var delayTask: Task<Void, Never>?
        var limitTask: Task<Void, Never>?
        var isShown = false

        var progress: Double {
            let total = 2 + max(expected, 1)
            let done = 1 + (connected ? 1 : 0) + received
            return min(Double(done) / Double(total), 1)
        }
    }

    private var loading: LoadingState?

    /// Where a terminal opens. Without an area, it is in the one of the project.
    private struct Destination {
        var area: UUID?
        var folder: String
        /// Of the worktree of the area.
        var identity: String?
    }

    /// What goes into a new terminal, while its shell starts.
    private struct FirstLine {
        /// The line, and behind it what the person has typed since.
        var text: Data
        let client: NexoClient
        /// Types it even if the shell writes nothing.
        let limit: Task<Void, Never>
    }

    private var firstLines: [TerminalID: FirstLine] = [:]

    /// What the service said when the stroke began.
    enum StrokeBranch {
        /// `nil` outside Git, and also when nobody could tell: then the preview does not tell either.
        case known(String?)
        /// The service was gone before it answered. The next one would open the terminal without anybody checking the branch.
        case lost
    }

    /// One that is not a terminal, and is not on the canvas yet.
    private struct PendingElement {
        let element: CanvasElement
        let frame: CGRect
        let area: UUID?
        /// `keyboardChoice` at the end of the stroke. While it is the same, the person did nothing else.
        let choice: Int
    }

    /// Of the drawing going on, from its start to its end.
    private var drawing: Destination?
    /// Which look at the folder of a destination counts, for the dashed preview.
    private var inspectGeneration = 0
    /// The branch when the stroke began, which may still be on its way when it ends.
    private(set) var strokeBranch: Task<StrokeBranch, Never>?
    /// The drawing ended, and the person is saying what goes in it. Until then its preview and its destination stay.
    private var isAskingWhatToOpen = false
    /// What the last look said.
    private var inspected: (folder: String, info: FolderInfo)?
    /// Terminals that already received a live `.changed` event; a late `attach` response must not overwrite it.
    private var receivedChange: Set<TerminalID> = []
    /// Asked for, and not answered yet. The service may tell about one before that, and it still has no place.
    private var opening: [TerminalID: Destination] = [:]
    var isOpeningTerminal: Bool { !opening.isEmpty }
    /// The last branch of each terminal, and in which folder.
    private var lastBranches: [TerminalID: (folder: String, branch: String)] = [:]
    /// The first terminals of each visit may ask for another camera, and the one in front gets the keyboard. Later ones find
    /// the canvas as it is.
    private var isVisitSettled = false
    /// The element the person is using. It gets the keyboard back when the frames are replaced or whatever covered them
    /// leaves. If it did not come back, no other takes its place: what the person goes on typing was not meant for that one.
    private var inUse: UUID?
    /// Counts what the person did to say where the keyboard goes: clicking an element or the empty canvas, typing in an
    /// element, selecting, drawing, or going to another project. A terminal that takes time to open gets the keyboard only if
    /// nothing came after its drawing. `inUse` cannot tell: it also changes without a click, and a click on the terminal
    /// already in use does not change it.
    private var keyboardChoice = 0
    private var isGivingKeyboard = false
    /// The one that made the active area what it is. A terminal drawn before it does not change the area when it opens.
    private var areaChoice = 0
    /// The worktree the service is making. Its place on the canvas comes first, and the area only when it is ready.
    private struct Making {
        let id = UUID()
        let plan: WorktreePlan
        let place: CGRect
        /// `areaChoice` at the start. While it is the same, the person went to no other area.
        let choice: Int
    }

    private var making: Making?
    private var isMakingInUse: Bool { making?.choice == areaChoice }
    /// Where the branches of the areas made here started, when not a branch (e.g. a commit hash). Only in memory.
    private var origins: [UUID: String] = [:]
    /// Identifies a cached worktree diff summary so stale results leave immediately when identity, branch, or target changes.
    struct WorktreeSummaryKey: Hashable {
        let path: String
        let identity: String?
        let branch: String
        let target: String
    }

    /// Lightweight diff summaries keyed by worktree path for the current reported worktrees only.
    private(set) var worktreeSummaries: [String: WorktreeDiffSummary] = [:]
    private var summariesByKey: [WorktreeSummaryKey: WorktreeDiffSummary] = [:]
    /// Cached clean status for a single-worktree repository (`treesSingle`), evicted on any mismatch.
    private var singleCleanKey: WorktreeSummaryKey?
    private var summaryTask: Task<Void, Never>?
    private static let maxSummaryWorktrees = 20

    var isOnlyWorktreeClean: Bool {
        guard reported.count == 1, let only = reported.first, let key = singleStatusKey(for: only) else { return false }
        return singleCleanKey == key
    }
    /// The element that had the keyboard when the dialog opened. `nil` when the canvas had it.
    private weak var inUseBeforeDialog: ElementFrameView?
    /// What was selected then.
    private var selectionBeforeDialog: Set<UUID> = []
    /// The empty worktree area selected on the canvas (for example, to remove with Delete).
    private(set) var selectedArea: UUID?
    /// The empty worktree area that was selected when a dialog opened.
    private var areaBeforeDialog: UUID?
    /// The node that the keys were for.
    private var groupBeforeDialog: UUID?
    /// As in the design, the element in use stays outlined under the dialog. Without one, it is the one in question.
    private weak var outlinedUnderDialog: ElementFrameView? {
        didSet {
            oldValue?.keepsOutline = false
            outlinedUnderDialog?.keepsOutline = true
        }
    }

    /// The last known branch of the project, kept when Git becomes unreadable so the bar does not lose it.
    private var lastKnownProjectBranch: String?
    /// True when the most recent Git worktree reading failed (even if a prior list was preserved).
    private(set) var lastWorktreeReadFailed = false

    /// The canvas without a project has nothing of Git: its folder is the home one, and nobody looks for a repository there.
    var hasProject: Bool

    init(
        workspace: Workspace, hasProject: Bool = true, canvasView: CanvasView, connection: ServiceConnection, notices: NoticeBoard,
        questions: QuestionBoard, opener: OpenTerminalFlow, secureInput: SecureInput, layoutFile: LayoutFile,
        environment: @escaping () -> WindowEnvironment
    ) {
        self.workspace = workspace
        self.hasProject = hasProject
        self.canvasView = canvasView
        self.connection = connection
        self.notices = notices
        self.questions = questions
        self.opener = opener
        self.secureInput = secureInput
        self.layoutFile = layoutFile
        self.environment = environment
        lastKnownProjectBranch = workspace.branch
        elementTypes = environment().elementTypes
        model = CanvasModel(document: CanvasDocument(id: workspace.id), elements: elementTypes.map(\.element))
        worktrees.onAnswer = { [weak self] in self?.worktreesRead($0) }
        worktrees.onChange = { [weak self] in self?.worktreesChanged() }
    }

    var document: CanvasDocument { model.document }
    var projectContents: ProjectContents {
        guard hasCompleteLayout else { return .unknown }
        return ProjectContents(nodes: document.nodes, showing: Set(elementTypes.map(\.element.kind)))
    }
    /// Also while the folder of the project is still opening, which comes first.
    var isReadingWorktrees: Bool { worktrees.isReading || (!isSettled && connection.client != nil) }
    // For the panels, which have the folders of now. Another worktree may be in the one of an area.
    /// Empty for a worktree that is not in the list, and `nil` for the one of the project.
    var activeAreaFolder: String? {
        model.area(model.activeArea).map { area in
            reported.first { model.area(of: $0.path, identity: $0.identity)?.id == area.id }?.path ?? ""
        }
    }
    var onCanvasAreaFolders: Set<String> {
        Set(reported.filter { model.area(of: $0.path, identity: $0.identity) != nil }.map(\.path))
    }
    /// The worktrees of the last good list.
    private var reported: [Worktree] {
        if case .repository(let items, _)? = worktrees.report { items } else { [] }
    }

    /// Where the repository is, also when it cannot be read anymore.
    var mainFolder: String? { reported.first(where: \.isMain)?.path }

    /// The innermost one that has this folder.
    private func worktree(around folder: String) -> Worktree? {
        reported.filter { FolderPath.rest(of: folder, in: $0.path) != nil }.max { $0.path.utf8.count < $1.path.utf8.count }
    }

    /// Keeps Git metadata and the look from `WorkspaceController` in sync with this canvas.
    func syncWorkspace(_ updated: Workspace) {
        guard updated.id == workspace.id else { return }
        let changed = workspace.usesGit != updated.usesGit || workspace.branch != updated.branch
            || workspace.firstCommit != updated.firstCommit || workspace.look != updated.look
        workspace.usesGit = updated.usesGit
        workspace.branch = updated.branch
        workspace.firstCommit = updated.firstCommit
        workspace.look = updated.look
        if updated.usesGit == false {
            lastKnownProjectBranch = nil
        } else if let branch = updated.branch, !branch.isEmpty {
            lastKnownProjectBranch = branch
        }
        if changed, isActive { showAreas() }
    }

    /// What the panel of the projects shows for the active area. `nil` for the one of the project.
    var activeWorktreeLabel: String? {
        if isMakingInUse { return worktreeBarLabel }
        guard let area = model.area(model.activeArea) else { return nil }
        return isDetached(area) ? WorkspacePanelModel.detachedHead : worktreeBarLabel
    }

    /// By the title too: another worktree may be in this folder now.
    private func isDetached(_ area: CanvasArea) -> Bool {
        reported.contains { $0.branch == nil && $0.path == area.folder && $0.title == area.branch }
    }

    /// What the bottom-left bar shows for the active area.
    var worktreeBarLabel: String {
        if isMakingInUse, let making { return WorktreePresentation.cleanBranch(making.plan.branch) }
        if let area = model.area(model.activeArea) {
            return area.branch.map(WorktreePresentation.cleanBranch) ?? ProgramList.name(ofFolder: area.folder, home: "")
        }
        switch worktrees.report {
        case .noRepository: return WorkspacePanelModel.noGit
        case .repository(let items, _):
            if let current = items.first(where: \.isCurrent) { return WorktreePresentation.title(of: current) }
        case .unreadable: break
        case nil:
            if workspace.usesGit == false { return WorkspacePanelModel.noGit }
        }
        return projectFallbackLabel
    }

    private var projectFallbackLabel: String {
        if let branch = lastKnownProjectBranch, !branch.isEmpty {
            return WorktreePresentation.cleanBranch(branch)
        }
        return CleanName.clean(workspace.name)
    }

    // MARK: On the screen

    /// Reads the file the first time. A damaged one asks the person before its copy takes its place. False when they gave
    /// up, and the next time asks again. With `keepingDamaged`, giving up is going on without the file, which stays as it is.
    func readLayout(growingWindow: Bool = false, keepingDamaged: Bool = false) async -> Bool {
        guard !isLayoutRead else { return true }
        switch layoutFile.read() {
        case .missing: hasCompleteLayout = true
        case .current(let document):
            load(document, growingWindow)
            hasCompleteLayout = true
        case .partial(let document, let lost):
            load(document, growingWindow)
            layoutNotice = .placesLost(lost)
            layoutPending = true
        case .damaged(previous: let copy?):
            let answer = await questions.ask(.damagedLayout)
            if isLayoutRead { return true }
            switch answer {
            case nil: return false
            case 1:
                load(copy, growingWindow)
                // Only after the service answers: a session of a newer version leaves the layout as it is.
                layoutPending = true
            default:
                guard keepingDamaged else { return false }
                keepsLayoutFile = true
            }
        case .damaged(previous: nil): layoutNotice = .damagedLayout
        case .unreadable:
            // It may be good, and the next window tries again.
            keepsLayoutFile = true
            isLayoutUnreadable = true
        case .newerVersion:
            keepsLayoutFile = true
            isLayoutNewer = true
        }
        isLayoutRead = true
        onProjectContentsChange?()
        return true
    }

    private func load(_ document: CanvasDocument, _ growingWindow: Bool) {
        if growingWindow, let saved = document.camera { (canvasView.window as? CanvasWindow)?.grow(toShow: saved.viewport) }
        // After the window: its new size must not take the place of the saved one.
        model.load(document)
        savedCamera = document.camera
    }

    /// Shows this project, with the camera it had. The terminals come with `showTerminals`.
    func activate() {
        takeCanvas()
        isVisitSettled = false
        // Even if it did not change here: the canvas shows the camera of another project.
        canvasView.show(model.camera)
        showAreas()
        onWorktreesChange?()
        if isLayoutNewer { notices.notify(.newerLayout) }
        if isLayoutUnreadable { notices.notify(.damagedLayout) }
        if saveFailed { showSaveFailure() }
        onEnter?()
    }

    /// From here on, what the person does on the canvas is about this project.
    func takeCanvas() {
        isActive = true
        questions.canvas = self
        (canvasView.window as? CanvasWindow)?.controller = self
        canvasView.onDrawArea = { [weak self] element, frame, withOption in
            guard let self else { return }
            let destination = self.drawing ?? self.destination(in: self.model.activeArea)
            let branch = self.strokeBranch
            self.strokeBranch = nil
            guard element == .terminal else { return self.addElement(element, at: frame, in: destination.area) }
            self.askWhatToOpen(at: frame, in: destination, expecting: branch, asking: withOption)
        }
        canvasView.onToolChange = { [weak self] in self?.toolChanged($0) }
        canvasView.canCreate = { [weak self] choice in
            switch choice {
            case .element, .search, .map, .feedback: true
            case .wire: self?.canConnectTerminal == true
            case .worktree: self?.canCreateWorktree == true
            }
        }
        canvasView.onCreate = { [weak self] choice in
            switch choice {
            case .element, .search, .map, .feedback: break
            case .wire: self?.connectTerminal()
            case .worktree: self?.creator.open()
            }
        }
        canvasView.onStartDrawing = { [weak self] in self?.startDrawing(at: $0) }
        canvasView.onCancelDrawing = { [weak self] in self?.cancelDrawing() }
        canvasView.onFramesPlaced = { [weak self] in self?.showAreas() }
        canvasView.onEmptyClick = { [weak self] in
            self?.keyboardChoice += 1
            self?.inUse = nil
            self?.canvasView.focusedGroup = nil
            self?.clearSelectedArea()
        }
        canvasView.onAreaClick = { [weak self] in self?.selectArea($0) }
        canvasView.onUncover = { [weak self] in
            if self?.canvasView.mapPanel == nil { self?.giveKeyboardBack() }
            self?.tellFailureLater()
        }
        canvasView.onWorktreePanelGone = { [weak self] in self?.remover.cancel() }
        canvasView.onIdle = { [weak self] in self?.tellFailureLater() }
        canvasView.onCamera = { [weak self] in self?.moveCamera($0) }
        canvasView.onResize = { [weak self] in self?.windowResized() }
        canvasView.onLeaveEnlarged = { [weak self] in self?.leaveEnlarged() }
        canvasView.onGesture = { [weak self] in self?.notices.dropMessage() }
        canvasView.onCancelResize = { [weak self] in self?.notices.tell(.resizeCancelled) }
        canvasView.onKey = { [weak self] in self?.handle($0) }
        canvasView.wiring.onConsider = { [weak self] target, wire in
            guard let self else { return }
            let display = canvasView.wireViews.first { $0.display.wire.id == wire }?.display
            present(target, note: wire == nil ? nil : display?.look == .idle ? "cabo sem permissão" : "já conectado")
        }
        canvasView.wiring.onConsiderGroup = { [weak self] target, isConnected in
            self?.present(group: target, note: isConnected ? "já conectado" : nil)
        }
        canvasView.grouping.onMove = { [weak self] in self?.move(group: $0, to: $1) }
        canvasView.arrange.bar.group.onClick = { [weak self] in self?.groupSelection() }
        canvasView.arrange.onArrange = { [weak self] in self?.arrange($0, $1) }
        canvasView.arrange.onSelect = { [weak self] in self?.pick($0) }
        canvasView.arrange.bar.align.onClick = { [weak self] in self?.arrangeSelection(.alignTop) }
        canvasView.arrange.bar.distribute.onClick = { [weak self] in self?.arrangeSelection(.distribute) }
        canvasView.arrange.bar.undo.onClick = { [weak self] in self?.undoLayout() }
        showDestination()
    }

    /// The folder of the project is another one from here on. The terminals already open do not move. With `takingAreas`, it
    /// is the same folder in a new place, with the worktrees that were inside it.
    func move(to folder: String, takingAreas: Bool = false) {
        let old = workspace.folder
        // The notice names the project, which takes its name from the folder.
        if saveFailed { dismissSaveFailure() }
        workspace.folder = folder
        if saveFailed { showSaveFailure() }
        if folder != old {
            forgetFoldersGivenUp()
            lastKnownProjectBranch = nil
            lastWorktreeReadFailed = false
            stopSummaries(clearing: true)
            worktrees.forget()
        }
        // Before the list of projects goes to the disk: with only one of the two there, showing the folder again works.
        if takingAreas, model.moveAreas(from: old, to: folder) {
            if isSettled { save() } else { layoutPending = true }
        }
        if isActive {
            showDestination()
            showAreas()
            onWorktreesChange?()
        }
    }

    /// Leaves the canvas to another project. The programs go on, and the service stops sending their text.
    func deactivate() {
        if isActive {
            openings.leave()
            onLeave?()
        }
        awaitingRestoreChoice = false
        retryPending = []
        notices.showRecovery(running: nil)
        keyboardChoice += 1
        questions.answer(nil)
        comparer.leaveProject()
        finishLoading()
        restoreGrid()
        if isSettled { savePending() } else { cameraSave?.cancel() }
        if let client = connection.client {
            canvasView.frameViews.forEach { client.post(.detach($0.id)) }
        }
        inUse = nil
        selectedArea = nil
        areaBeforeDialog = nil
        stopCheckingFolders()
        notices.dropMessage()
        model.select([])
        canvasView.clear()
        updateSecureInput()
        isActive = false
        pendingChoice = nil
        lastWorktreeReadFailed = false
        stopSummaries(clearing: false)
        worktrees.leave()
        // The ones about the terminals and the layout of this project come back with it, and so does the one of a removal that
        // goes on. The one of a result does not.
        notices.dismiss {
            switch $0 {
            case .newerLayout, .damagedLayout, .placesLost, .folderMissing, .shellFailedToReopen, .destinationChanged,
                 .removing, .areaRemoved, .merged: true
            default: $0.isAboutWire || $0.isAboutGroup
            }
        }
        if saveFailed {
            notices.dismiss(.layoutNotSaved)
            showSaveFailure()
        }
    }

    /// The enlarged element is about to leave the screen, and the program of a terminal goes on with the grid of the frame.
    func restoreGrid() {
        guard let frameView = canvasView.enlarged else { return }
        canvasView.show(enlarged: nil)
        fitGrid(of: frameView)
    }

    // MARK: Repeated crashes

    /// The question may have stepped aside for quitting or for the project picker.
    func resumeRestoreChoice() {
        guard awaitingRestoreChoice, questions.canAsk, isActive, connection.client != nil,
              !canvasView.isCovered, !canvasView.isChangingWorkspace, let crashes = openings.question(workspace.id)
        else { return }
        let running = connection.terminals.contains { $0.project == workspace.id && $0.program != nil }
        questions.show(.repeatedCrash(crashes, project: workspace.name, running: running)) { [weak self] answer in
            guard let self, let answer, isActive, awaitingRestoreChoice else { return }
            awaitingRestoreChoice = false
            let saved = model.savedDocument.nodes.filter(\.isTerminal).map { TerminalID($0.id) }
            let ids = Set(connection.terminals.filter { $0.project == workspace.id }.map(\.id) + saved)
            if answer == 0 {
                openings.keep(ids, in: workspace.id)
                showTerminals()
            } else {
                retryRestore(ids)
            }
        }
    }

    func updateRecoveryNotice() {
        guard isActive, isSettled, connection.client != nil, let ids = openings.kept(workspace.id) else { return }
        notices.showRecovery(running: connection.terminals.contains {
            $0.project == workspace.id && ids.contains($0.id) && $0.program != nil
        })
    }

    func retryRestore(_ ids: Set<TerminalID>? = nil) {
        guard isActive, questions.canAsk, connection.client != nil, let ids = ids ?? openings.kept(workspace.id) else { return }
        openings.retry(workspace.id, including: ids)
        notices.showRecovery(running: nil)
        beginLoading(retrying: true)
        Task { [weak self, connection] in
            guard await connection.restoreKept(), let self, isActive, openings.retrying == workspace.id,
                  !questions.isClosed else { return }
            isVisitSettled = false
            showTerminals()
        }
    }

    /// Shows again what was left open, where it was. Also after another service brought the terminals back.
    func showTerminals() {
        guard let client = connection.client, !questions.isClosed else { return }
        openings.begin(workspace.id)
        if openings.question(workspace.id) != nil {
            awaitingRestoreChoice = true
            finishLoading()
            resumeRestoreChoice()
            return
        }
        let isEntering = !isSettled
        isSettled = true
        canvasView.layoutSubtreeIfNeeded()
        // The ones of the terminals are about to be replaced, and the canvas shows them all again.
        if canvasView.enlarged is TerminalFrameView { canvasView.show(enlarged: nil) }
        let alive = visibleTerminals.filter { opening[$0.id] == nil }
        let styles = Dictionary(uniqueKeysWithValues: model.savedDocument.nodes.compactMap { node in
            node.terminalAppearance.map { (node.id, $0) }
        })
        let placed = Set(model.savedDocument.nodes.map(\.id))
        let changed = model.reconcile(
            alive: alive.map { ($0.id.value, TerminalFrameView.size(for: $0.grid, styles[$0.id.value])) },
            visibleArea: canvasView.visibleArea,
            folders: Dictionary(uniqueKeysWithValues: alive.map { ($0.id.value, $0.folder) }), project: workspace.folder,
            keepingPlaces: connection.keepsPlaces, settingAside: Set(kept.map(\.value))
        )
        let hasPending = addPendingElements(), hasNewElements = addLostElements() || hasPending
        let frames = Dictionary(uniqueKeysWithValues: model.document.nodes.map { ($0.id, $0.frame) })
        canvasView.frameViews = []
        if openings.retrying == workspace.id { retryPending = Set(alive.map(\.id)) }
        loadingAfterList(alive.map(\.id))
        for state in alive {
            guard let frame = frames[state.id.value] else { continue }
            // The last window may have gone with this terminal enlarged. One without a saved place keeps the grid it has.
            let needsGrid = placed.contains(state.id.value)
                && state.grid != TerminalFrameView.grid(for: frame.size, styles[state.id.value])
            showFrameView(state, client, at: frame, fittingGrid: needsGrid)
        }
        model.document.nodes.forEach(showElement)
        reorder()
        showAreas()
        showSelection()
        if !isVisitSettled {
            isVisitSettled = true
            setCamera(model.reopeningCamera(in: canvasView.bounds.size, from: canvasView.openDeskStart))
            // What is typed is for the area in use, and an empty one takes no keys.
            inUse = model.frontElement(in: model.activeArea)
            if inUse == nil, let active = model.activeArea, isRemovableEmptyArea(active) {
                if canvasView.modal == nil {
                    selectedArea = active
                    showAreas()
                } else {
                    areaBeforeDialog = active
                }
            }
        }
        onWorktreesChange?()
        if changed || hasNewElements || layoutPending { save() }
        if canvasView.modal == nil {
            giveKeyboardBack()
        } else {
            // It waits for the end of the question.
            inUseBeforeDialog = inUse.flatMap(canvasView.elementView)
            outlinedUnderDialog = canvasView.dialog?.terminal == nil ? inUseBeforeDialog : nil
        }
        remover.showProgress()
        if let layoutNotice, !alive.isEmpty {
            self.layoutNotice = nil
            notices.notify(layoutNotice)
        }
        showSituations(checkingAgain: true)
        updateRecoveryNotice()
        if retryPending.isEmpty { openings.shown(workspace.id) }
        updateSecureInput()
        tellFailureLater()
        guard isEntering else { return }
        worktrees.refresh()
        if let choice = pendingChoice {
            pendingChoice = nil
            choose(choice)
        }
    }

    /// Only for the project on the screen. What is about the others finds nothing here. Of those only the end of a terminal
    /// matters, and it goes to `removeTerminal`.
    func receive(_ notice: ServiceNotice) {
        switch notice {
        case .snapshot(let id, let bytes):
            if let surface = attachedSurface(id) {
                surface.show(snapshot: bytes)
                // It wrote its prompt before this window was listening.
                if surface.screen.hasOutput { typeFirstLine(in: id) }
                if retryPending.remove(id) != nil, retryPending.isEmpty { openings.shown(workspace.id) }
            }
            snapshotArrived(id)
        case .output(let id, let bytes):
            attachedSurface(id)?.show(output: bytes)
            if !bytes.isEmpty { typeFirstLine(in: id) }
        case .event(.changed(let state)):
            if state.situation != .live { forgetFirstLine(of: state.id) }
            receivedChange.insert(state.id)
            let frameView = canvasView.frameView(state.id)
            frameView?.update(state)
            noteBranch(state)
            showSituations()
            updateSecureInput()
            if frameView != nil { onMapChange?() }
        case .event(.ended(let id)): removeTerminal(id)
        case .event(.storage), .event(.textRemoval), .event(.replacementRefused), .event(.handoffAsked),
             .event(.handoffSettled), .event(.handoffRefused), .event(.codex), .event(.wire), .event(.wireEnded), .event(.wireQuestion),
             .event(.group), .event(.groupEnded), .event(.groupErased), .event(.groupQuestion), .event(.chatUpdate), .disconnected: break
        }
    }

    /// The terminal has the same id in every visit, and what the service sent for the last one may still be on its way. The
    /// text of this one comes after the answer to its `attach`.
    private func attachedSurface(_ id: TerminalID) -> TerminalSurface? {
        canvasView.frameView(id).flatMap { $0.isAttached ? $0.surface : nil }
    }

    /// The terminals stay where they are, without the keyboard, until the next service brings them back. The other elements
    /// do not need it.
    func serviceLost() {
        awaitingRestoreChoice = false
        if canvasView.dialog?.allowsProjectSwitch == true { questions.answer(nil) }
        retryPending = []
        let hidden = kept
        if canvasView.frameViews.contains(where: { hidden.contains($0.id) }) {
            // A retry can lose the service after placing frames but before receiving their text.
            canvasView.frameViews = canvasView.frameViews.filter { !hidden.contains($0.id) }
            let remaining = model.document.nodes.filter { $0.isTerminal && !hidden.contains(TerminalID($0.id)) }
            model.reconcile(
                alive: remaining.map { ($0.id, $0.frame.size) }, visibleArea: canvasView.visibleArea,
                keepingPlaces: true, settingAside: Set(hidden.map(\.value))
            )
            showAreas()
            showSelection()
        }
        for id in Array(firstLines.keys) { forgetFirstLine(of: id) }
        creator.serviceLost()
        stopCheckingFolders()
        stopSummaries(clearing: false)
        if canvasView.dialog?.terminal != nil { questions.answer(nil) }
        if canvasView.enlarged is TerminalFrameView { canvasView.show(enlarged: nil) }
        if let focused = canvasView.frameViews.first(where: \.isFocused) {
            inUse = focused.elementID
            canvasView.window?.makeFirstResponder(canvasView)
        }
    }

    // MARK: Where the next terminal starts

    private func destination(in area: UUID?) -> Destination {
        let area = model.area(area)
        return Destination(area: area?.id, folder: area?.folder ?? workspace.folder, identity: area?.identity)
    }

    /// The project or the worktree may have gone to another folder since then.
    private func isStillThere(_ destination: Destination) -> Bool {
        destination.area == nil
            ? workspace.folder == destination.folder : model.area(destination.area)?.folder == destination.folder
    }

    private func showDestination() {
        let destination = drawing ?? self.destination(in: model.activeArea)
        let folder = CleanName.withoutControls(TerminalFrameView.abbreviate(destination.folder, home: environment().home))
        let info = inspected.flatMap { $0.folder == destination.folder ? $0.info : nil }
        if destination.area != nil {
            let branch = info?.branch ?? (drawing == nil ? model.area(destination.area)?.branch : nil)
            return canvasView.setPreviewDestination(folder: folder, branch: branch.map(CleanName.withoutControls))
        }
        // The reading of the terminals only looks at a file. It may have a newer name for the branch, but Git is who says
        // that there is one: the file is there even when Git cannot be read, and without a branch it has the commit.
        let isOnBranch = ![nil, WorkspacePanelModel.noGit, WorkspacePanelModel.detachedHead].contains(gitLabel)
        let label = drawing != nil ? strokeLabel(info) : isOnBranch ? info?.branch ?? gitLabel : gitLabel
        canvasView.setPreviewDestination(folder: folder, branch: label)
    }

    /// The service opens the terminal only on the branch it told when the stroke began. Until then, and when it could not
    /// tell, the stroke shows no other, whatever was true before.
    private func strokeLabel(_ info: FolderInfo?) -> String? {
        guard gitLabel != nil, let info else { return nil }
        if info.usesGit == false { return WorkspacePanelModel.noGit }
        // Of a detached HEAD, the files tell the start of the commit.
        let isCommit = info.branch.map { $0.count == 7 && $0.allSatisfy(\.isHexDigit) } ?? false
        return isCommit && gitLabel == WorkspacePanelModel.detachedHead ? gitLabel : info.branch
    }

    private func toolChanged(_ tool: CanvasElement?) {
        guard !isAskingWhatToOpen else { return }
        if tool != nil { selectedArea = nil }
        inspectGeneration += 1
        drawing = nil
        strokeBranch = nil
        inspected = nil
        showDestination()
        showAreas()
        // Only a terminal starts in a folder.
        guard tool == .terminal else { return }
        opener.lookForHome(destination(in: model.activeArea).folder)
        inspectDestination()
        worktrees.refresh()
        onToolActivate?()
    }

    private func startDrawing(at point: CGPoint) {
        selectedArea = nil
        let destination = destination(in: model.destination(from: point))
        drawing = destination
        if canvasView.tool == .terminal { opener.lookForHome(destination.folder) }
        inspected = nil
        showDestination()
        showAreas()
        strokeBranch = canvasView.tool == .terminal ? inspectDestination() : nil
    }

    private func cancelDrawing() {
        drawing = nil
        strokeBranch = nil
        showDestination()
        showAreas()
    }

    /// Gives the branch even to a stroke that ended before the answer, when there is no preview left to show it.
    @discardableResult
    private func inspectDestination() -> Task<StrokeBranch, Never>? {
        guard hasProject, let client = connection.client else { return nil }
        inspectGeneration += 1
        let current = inspectGeneration, destination = drawing ?? self.destination(in: model.activeArea)
        return Task {
            let info: FolderInfo
            do {
                info = try await client.request(.inspect(folder: destination.folder), as: FolderInfo.self)
            } catch NexoError.channelClosed {
                return .lost
            } catch {
                return .known(nil)
            }
            if current == inspectGeneration, isStillThere(destination), connection.client === client, isActive {
                inspected = (destination.folder, info)
                showDestination()
            }
            return .known(info.branch)
        }
    }

    // MARK: Worktrees

    /// The person chose this one: its area is the active one from here on, and comes into view. This is the only way for a
    /// worktree to get an area: a repository may have many, and they would fill the canvas. Nothing is asked of Git.
    func choose(_ worktree: Worktree) {
        // One that is not whole gets no area.
        guard isActive, worktree.creation == .done else { return }
        guard isSettled else {
            pendingChoice = worktree
            return
        }
        let before = model.document, area: UUID?
        if worktree.isCurrent {
            area = nil
        } else {
            // One without its folder has nowhere to open a terminal, and only an area it already has can be shown.
            guard let own = model.addArea(for: listed(worktree), visibleArea: canvasView.visibleArea) else { return }
            area = own
        }
        leaveEnlarged()
        if let front = model.frontElement(in: area) {
            focus(front)
        } else {
            keyboardChoice += 1
            areaChoice = keyboardChoice
            model.activate(area)
            // What is typed next is not for a terminal of another worktree.
            inUse = nil
            select([])
            selectedArea = area.flatMap { isRemovableEmptyArea($0) ? $0 : nil }
            canvasView.window?.makeFirstResponder(canvasView)
        }
        setCamera(model.cameraShowing(area, in: canvasView.bounds.size, from: canvasView.openDeskStart))
        showAreas()
        showDestination()
        onWorktreesChange?()
        if model.document != before { save() }
    }

    private func worktreesRead(_ report: WorktreeReport) {
        lastWorktreeReadFailed = report == .unreadable
        if case .noRepository = report {
            lastKnownProjectBranch = nil
            stopSummaries(clearing: true)
            onWorktreesChange?()
        } else if case .repository(let worktrees, _) = report, let current = worktrees.first(where: \.isCurrent) {
            lastKnownProjectBranch = current.title
        }
        guard isActive, isSettled, case .repository(let worktrees, let extent) = report else { return }
        let busy = Set((Array(opening.values) + [drawing].compactMap { $0 }).compactMap(\.area))
        if model.update(with: worktrees.map(listed), isComplete: extent == .complete, busy: busy, project: workspace.folder) {
            save()
            showDestination()
        }
        // The project hears of its own folder in `folderIsBack`.
        checkFolders(Set(badFolders.keys.filter { folder in
            worktree(around: folder).map { !$0.isCurrent && $0.folder == .ready } ?? false
        }))
        reopenMissingShells()
        refreshSummaries(for: worktrees)
    }

    /// Default comparison target for `worktree`: saved `CanvasArea.origin`, falling back to the main worktree's branch.
    func compareTarget(for worktree: Worktree) -> String? {
        let area = model.area(of: worktree.path, identity: worktree.identity)
        let target = area?.origin ?? reported.first(where: \.isMain)?.branch
        return WorktreePresentation.canCompare(worktree, targetBranch: target) ? target : nil
    }

    func canCompare(_ worktree: Worktree) -> Bool {
        compareTarget(for: worktree) != nil && remover.leaving?.path != worktree.path
    }

    func summaryKey(for worktree: Worktree) -> WorktreeSummaryKey? {
        guard worktree.folder == .ready, let branch = worktree.branch, let target = compareTarget(for: worktree) else {
            return nil
        }
        return WorktreeSummaryKey(path: worktree.path, identity: worktree.identity, branch: branch, target: target)
    }

    private func singleStatusKey(for worktree: Worktree) -> WorktreeSummaryKey? {
        guard worktree.isMain, worktree.folder == .ready, worktree.creation == .done, let branch = worktree.branch else {
            return nil
        }
        return WorktreeSummaryKey(path: worktree.path, identity: worktree.identity, branch: branch, target: branch)
    }

    private func worktreeSummary(for worktree: Worktree) -> WorktreeDiffSummary? {
        summaryKey(for: worktree).flatMap { summariesByKey[$0] }
    }

    /// Rebuilds the path-indexed dictionary strictly from entries matching the current reported worktrees.
    private func syncVisibleSummaries(for worktrees: [Worktree]) -> Bool {
        var visible: [String: WorktreeDiffSummary] = [:]
        for worktree in worktrees {
            if let key = summaryKey(for: worktree), let summary = summariesByKey[key] {
                visible[worktree.path] = summary
            }
        }
        guard visible != worktreeSummaries else { return false }
        worktreeSummaries = visible
        return true
    }

    /// Fetches lightweight diff summaries one worktree at a time after a worktree list read, with no repeating timer.
    /// Evicts any cached entry whose path, identity, branch, or target no longer matches the current worktree list.
    private func refreshSummaries(for worktrees: [Worktree]) {
        stopSummaries(clearing: false)
        let validKeys = Set(worktrees.compactMap(summaryKey(for:)))
        let pruned = summariesByKey.filter { validKeys.contains($0.key) }
        summariesByKey = pruned
        let expectedSingleKey: WorktreeSummaryKey? = worktrees.count == 1 ? singleStatusKey(for: worktrees[0]) : nil
        let singleChanged = singleCleanKey != nil && singleCleanKey != expectedSingleKey
        if singleChanged { singleCleanKey = nil }
        let visibleChanged = syncVisibleSummaries(for: worktrees)
        if visibleChanged || singleChanged {
            showAreas()
            onWorktreesChange?()
        }
        guard isOnScreen, let client = connection.client else { return }

        // Single-worktree repository: check clean status once with the summary timeout so `treesSingle` can show
        // "Principal · sem alterações" when confirmed clean.
        if worktrees.count == 1, let key = expectedSingleKey {
            let request = WorktreeCompareRequest(
                project: workspace.folder, sourcePath: key.path,
                sourceBranch: key.branch, targetBranch: key.target
            )
            summaryTask = Task { [weak self] in
                guard !Task.isCancelled, let self, self.isOnScreen, self.connection.client === client else { return }
                let report = try? await client.request(
                    .worktreeDiffSummary(request), as: WorktreeDiffSummaryReport.self, isCancellable: true
                )
                guard !Task.isCancelled, self.isOnScreen, self.connection.client === client else { return }
                guard self.reported.count == 1, let only = self.reported.first,
                      self.singleStatusKey(for: only) == key else { return }
                let nextKey: WorktreeSummaryKey? = if case .summary(let s)? = report,
                    s.files == 0, s.addedLines == 0, s.removedLines == 0 { key } else { nil }
                if self.singleCleanKey != nextKey {
                    self.singleCleanKey = nextKey
                    self.onWorktreesChange?()
                }
            }
            return
        }

        let onCanvas = onCanvasAreaFolders
        let eligible = worktrees
            .filter { summaryKey(for: $0) != nil }
            .sorted { lhs, rhs in
                let leftOn = onCanvas.contains(lhs.path), rightOn = onCanvas.contains(rhs.path)
                return leftOn && !rightOn
            }
            .prefix(Self.maxSummaryWorktrees)
        let requests: [(key: WorktreeSummaryKey, request: WorktreeCompareRequest)] = eligible.compactMap { worktree in
            guard let key = summaryKey(for: worktree) else { return nil }
            return (
                key,
                WorktreeCompareRequest(
                    project: workspace.folder, sourcePath: key.path,
                    sourceBranch: key.branch, targetBranch: key.target
                )
            )
        }
        guard !requests.isEmpty else { return }
        summaryTask = Task { [weak self] in
            for item in requests {
                guard !Task.isCancelled, let self, self.isOnScreen, self.connection.client === client else { return }
                let report = try? await client.request(
                    .worktreeDiffSummary(item.request), as: WorktreeDiffSummaryReport.self, isCancellable: true
                )
                guard !Task.isCancelled, self.isOnScreen, self.connection.client === client else { return }
                guard self.reported.contains(where: { self.summaryKey(for: $0) == item.key }) else { continue }
                let updated: WorktreeDiffSummary? = if case .summary(let summary)? = report { summary } else { nil }
                if self.summariesByKey[item.key] != updated {
                    self.summariesByKey[item.key] = updated
                    if self.syncVisibleSummaries(for: self.reported) {
                        self.showAreas()
                        self.onWorktreesChange?()
                    }
                }
            }
        }
    }

    private func stopSummaries(clearing: Bool) {
        summaryTask?.cancel()
        summaryTask = nil
        if clearing {
            summariesByKey = [:]
            worktreeSummaries = [:]
            singleCleanKey = nil
        }
    }

    private func listed(_ worktree: Worktree) -> ListedWorktree {
        ListedWorktree(
            folder: worktree.path, title: worktree.title, isCurrent: worktree.isCurrent, isReady: worktree.folder == .ready,
            identity: worktree.identity,
            isOutOfReach: [.volumeMissing, .denied, .notResponding].contains(worktree.folder)
        )
    }

    private func worktreesChanged() {
        guard isActive else { return }
        showAreas()
        onWorktreesChange?()
        creator.sync()
    }

    // MARK: Making a worktree

    var canCreateWorktree: Bool { isOnScreen && connection.client != nil && baseOfNewWorktree != nil }

    /// Where a new one starts, unless the person says otherwise: where the active area is. `nil` while there is no commit.
    var baseOfNewWorktree: WorktreePlan.Base? {
        let active = activeAreaFolder.flatMap { folder in reported.first { $0.path == folder } }
        let preferred = [active, reported.first(where: \.isCurrent)].compactMap(\.self)
        guard let start = (preferred + reported).first(where: { $0.commit.contains { $0 != "0" } }) else { return nil }
        return start.branch.map { .branch($0) } ?? .commit(start.commit)
    }

    func place(of branch: Branch) -> BranchPlace {
        guard branch.isInUse else { return .free }
        guard let folder = branch.worktree else { return .unknown }
        let worktree = reported.first { $0.path == folder }
        guard let worktree, WorktreePresentation.isEnabled(worktree, onCanvas: onCanvasAreaFolders) else {
            return .elsewhere(worktree, folder: folder)
        }
        let area = model.area(of: worktree.path, identity: worktree.identity)?.id
        guard worktree.isCurrent || area != nil else { return .area(worktree, terminals: 0) }
        return .area(worktree, terminals: model.document.nodes.count { $0.area == area && $0.isTerminal })
    }

    /// Shows where the worktree will be. No terminal opens there until it is.
    func startMaking(_ plan: WorktreePlan) {
        leaveEnlarged()
        keyboardChoice += 1
        areaChoice = keyboardChoice
        let place = model.placeForArea(visibleArea: canvasView.visibleArea)
        making = Making(plan: plan, place: place, choice: areaChoice)
        model.reserved = place
        // What is typed next is not for a terminal of another worktree.
        inUse = nil
        select([])
        canvasView.window?.makeFirstResponder(canvasView)
        setCamera(model.cameraShowing(areaIn: place, in: canvasView.bounds.size, from: canvasView.openDeskStart))
        showAreas()
        onWorktreesChange?()
        if let shown = canvasView.areaViews.first(where: \.isPreparing) { environment().announce(shown.statusLabel.text) }
    }

    /// `nil` when it was not made. Another project may be on the screen by now.
    func finishMaking(_ worktree: Worktree?) {
        guard let making else { return }
        let isInUse = isMakingInUse
        var ready: UUID?
        self.making = nil
        model.reserved = nil
        if let worktree,
           let area = model.addArea(
               for: listed(worktree), visibleArea: canvasView.visibleArea, at: making.place,
               origin: making.plan.originBranch
           ) {
            ready = area
            if making.plan.originBranch == nil, let origin = making.plan.origin { origins[area] = origin }
            if isInUse { model.activate(area) }
            save()
        }
        guard isActive else { return }
        showAreas()
        showDestination()
        onWorktreesChange?()
        // A failure is told by the question about it.
        let area = ready.flatMap { id in canvasView.areaViews.first { $0.areaID == id } }
        if let label = area?.accessibilityLabel() { environment().announce(label) }
    }

    // MARK: Removing a worktree

    /// Whether there is anything to ask the service about. It says why one cannot leave. While one is being integrated, there
    /// may still be conflicts to resolve in it.
    func canRemove(_ worktree: Worktree) -> Bool {
        isOnScreen && connection.client != nil && !worktree.isMain && worktree.creation == .done && !remover.isRemoving
            && comparer.unansweredSource != worktree.path
    }

    /// Its folder is not there anymore, and its area leaves. The camera stays, and so does whatever is being done on the canvas.
    func worktreeRemoved(_ worktree: Worktree) {
        // Its button leads to a comparison of what is not there anymore.
        if isActive { notices.dismiss { if case .merged(let request) = $0 { request.sourcePath == worktree.path } else { false } } }
        guard let area = model.area(of: worktree.path, identity: worktree.identity)?.id else { return }
        model.removeArea(area)
        origins[area] = nil
        save()
        guard isActive else { return }
        showAreas()
        showDestination()
        onWorktreesChange?()
    }

    // MARK: What the person has to hear

    /// Of the last result that came. Each waits with whoever asked for it, and they are told in this order.
    private var lastTurn = 0

    func newTurn() -> Int {
        lastTurn += 1
        return lastTurn
    }

    /// With the project on the screen, nothing over it and nothing being done in it.
    private var canTell: Bool {
        questions.canAsk && isOnScreen && !canvasView.isCovered && !canvasView.isBusy
    }

    /// One result at a time. Whoever takes away what is over the canvas, ends what the person was doing, or brings the project
    /// to the screen, calls this. `expected` is what the person has just asked for, and with nothing before it, it does not wait
    /// for a notice that leaves by itself.
    func tellFailure(expecting expected: Int? = nil) {
        defer { questions.onAvailable?() }
        guard canTell else { return }
        // The person was going to leave, and stayed.
        if comparer.returnToConflicts() { return }
        let isExpected = expected != nil && nextTurn == expected
        guard isExpected || notices.temporary == nil else { return }
        // It was already on the canvas, and came before the ones that wait.
        if !isExpected, notices.showInterrupted() { return }
        guard let turn = nextTurn else { return }
        if turn == creator.turn {
            creator.tellFailure()
        } else if turn == remover.turn {
            remover.tellOutcome()
        } else {
            comparer.tellOutcome()
        }
        // One that shows nothing leaves its place to the next.
        if canTell, nextTurn != nil { tellFailureLater() }
    }

    var nextTurn: Int? { [creator.turn, remover.turn, comparer.turn].compactMap(\.self).min() }

    /// The next look at what waits, when something asked for one.
    private(set) var telling: Task<Void, Never>?

    /// Not now: whatever was over the canvas is still leaving.
    func tellFailureLater() {
        guard telling == nil else { return }
        telling = Task { [weak self] in
            self?.telling = nil
            self?.tellFailure()
        }
    }

    // MARK: Areas

    /// Where the frames are now, also halfway through a gesture.
    private func liveBounds(of area: UUID?) -> CGRect? {
        let ids = Set(model.document.nodes.filter { $0.area == area }.map(\.id))
        let live = canvasView.elementViews.filter { ids.contains($0.elementID) }.map(canvasView.documentFrame)
        let taken: CGRect? = live.reduce(nil) { $0?.union($1) ?? $1 }
        return taken ?? (area == nil ? nil : model.bounds(of: area))
    }

    /// `nil` outside a repository: the terminals of such a project have nothing to be told apart from.
    private var projectAreaLabel: String? {
        switch worktrees.report {
        case .noRepository: return nil
        case .repository(let items, _):
            if let current = items.first(where: \.isCurrent) { return WorktreePresentation.title(of: current) }
        case .unreadable, nil:
            if model.document.areas.isEmpty, workspace.usesGit != true { return nil }
        }
        return projectFallbackLabel
    }

    private func showAreas() {
        guard isActive else { return }
        if let selected = selectedArea, isMakingInUse || !isRemovableEmptyArea(selected) {
            selectedArea = nil
        }
        let home = environment().home, reported = self.reported
        func isActiveArea(_ area: UUID?) -> Bool {
            area == model.activeArea && !isMakingInUse
        }
        /// The one in use and, during a drawing, also the one it is for.
        func isHighlighted(_ area: UUID?) -> Bool {
            if isActiveArea(area) { return true }
            // Without an area it is the one of the project, and not the lack of a drawing.
            return drawing.map { $0.area == area } ?? false
        }
        var displays: [AreaDisplay] = []
        if let frame = liveBounds(of: nil), let label = projectAreaLabel {
            let current = reported.first(where: \.isCurrent)
            let projectSummary = current.flatMap(worktreeSummary(for:))
            displays.append(AreaDisplay(
                id: nil, title: label, isDetached: reported.contains { $0.isCurrent && $0.branch == nil }, folder: "",
                areaFrame: frame, isEmpty: false, isHighlighted: isHighlighted(nil), isActive: isActiveArea(nil),
                diffSummary: projectSummary
            ))
        }
        for area in model.document.areas {
            let title = area.branch.map(WorktreePresentation.cleanBranch)
                ?? ProgramList.name(ofFolder: area.folder, home: "")
            let areaWorktree = reported.first { model.area(of: $0.path, identity: $0.identity)?.id == area.id }
            let areaSummary = areaWorktree.flatMap(worktreeSummary(for:))
            displays.append(AreaDisplay(
                id: area.id, title: title, isDetached: isDetached(area),
                folder: CleanName.withoutControls(TerminalFrameView.abbreviate(area.folder, home: home)),
                areaFrame: liveBounds(of: area.id) ?? area.frame, isEmpty: model.isEmpty(area.id),
                isHighlighted: isHighlighted(area.id), isActive: isActiveArea(area.id),
                isSelected: area.id == selectedArea,
                origin: area.origin.map(WorktreePresentation.cleanBranch) ?? origins[area.id],
                diffSummary: areaSummary
            ))
        }
        if let making {
            displays.append(AreaDisplay(
                id: making.id, title: WorktreePresentation.cleanBranch(making.plan.branch), isDetached: false,
                folder: CleanName.withoutControls(TerminalFrameView.abbreviate(making.plan.folder, home: home)),
                areaFrame: making.place, isEmpty: true, isHighlighted: isMakingInUse, isActive: isMakingInUse,
                origin: making.plan.origin,
                isPreparing: true
            ))
        }
        canvasView.show(areas: displays)
        let enlarged = canvasView.enlarged.flatMap { frameView in
            model.document.nodes.first { $0.id == frameView.elementID }
        }
        canvasView.show(enlargedArea: enlarged.flatMap { node in displays.first { $0.id == node.area } })
        onMapChange?()
    }

    // MARK: Search and map

    /// Opens an element chosen from search, and says which one it is.
    func openElementFromSearch(_ id: UUID) {
        guard isActive, let frameView = canvasView.elementView(id) else { return }
        bringIntoUse(id)
        environment().announce(frameView.spokenName)
    }

    /// Brings an element into view and focuses it, activating its area.
    func bringIntoUse(_ id: UUID) {
        guard isActive, canvasView.elementView(id) != nil else { return }
        if canvasView.enlarged != nil, canvasView.enlarged?.elementID != id { leaveEnlarged() }
        focus(id)
        setCamera(model.cameraShowing(terminal: id, in: canvasView.bounds.size, from: canvasView.openDeskStart))
    }

    /// Navigates to an area already on the canvas (or the project area when `nil`) without moving any element.
    func chooseArea(_ areaID: UUID?) {
        guard isActive else { return }
        let target: UUID? = areaID.flatMap { model.area($0)?.id }
        if areaID != nil, target == nil { return }
        leaveEnlarged()
        let before = model.document
        if let front = model.frontElement(in: target) {
            focus(front)
        } else {
            keyboardChoice += 1
            areaChoice = keyboardChoice
            model.activate(target)
            inUse = nil
            select([])
            selectedArea = target.flatMap { isRemovableEmptyArea($0) ? $0 : nil }
            canvasView.window?.makeFirstResponder(canvasView)
        }
        setCamera(model.cameraShowing(target, in: canvasView.bounds.size, from: canvasView.openDeskStart))
        showAreas()
        showDestination()
        onWorktreesChange?()
        if model.document != before { save() }
    }

    /// Accessible name for an area on the canvas (or the project area when `nil`).
    func areaName(for areaID: UUID?) -> String {
        if let areaID, let area = model.area(areaID) {
            return area.branch.map(WorktreePresentation.cleanBranch)
                ?? ProgramList.name(ofFolder: area.folder, home: "")
        }
        return projectAreaLabel ?? CleanName.clean(workspace.name)
    }

    /// Elements of the current project in front-to-back (most-recently-used) order for search and recent items.
    func searchElementItems() -> [SearchItem] {
        let home = environment().home
        let viewsByID = Dictionary(uniqueKeysWithValues: canvasView.elementViews.map { ($0.elementID, $0) })
        return model.document.nodes.reversed().compactMap { node in
            guard let view = viewsByID[node.id] else { return nil }
            guard let frameView = view as? TerminalFrameView else {
                return view.searchItem(in: hasProject ? placeName(of: node) : placeWithoutProject(of: view))
            }
            let state = frameView.state
            let program = CleanName.clean(state.agent?.displayName ?? state.shell)
            let branch = hasProject ? branchLabel(for: node, state: state) : nil
            let folder = CleanName.withoutControls(TerminalFrameView.abbreviate(state.folder, home: home))
            // One with a name of its own is also found by what is open in it.
            let context = [frameView.customTitle.map { _ in program }, branch, folder].compactMap { $0 }.joined(separator: " ")
            return SearchItem(
                target: .terminal(node.id),
                kind: .terminal,
                icon: DisplayIcon.of(state.agent),
                title: frameView.customTitle ?? program,
                subtitleLeading: hasProject ? branch : folder,
                subtitleTrailing: hasProject ? folder : "Terminal aberto",
                searchableContext: context.isEmpty ? nil : context,
                path: folder,
                action: .terminal(frameView.id)
            )
        }
    }

    private func placeWithoutProject(of view: ElementFrameView) -> String {
        (view is NoteFrameView ? "Nota local" + WorktreePresentation.subtitleSeparator : "") + NoProject.name
    }

    /// Where this one is, as the search says it.
    func placeName(ofElement id: UUID) -> String? { model.place(of: id).flatMap { placeName(of: $0.node) } }

    private func branchLabel(for node: CanvasNode, state: TerminalState) -> String? {
        if model.area(node.area) == nil, let branch = state.branch, !branch.isEmpty {
            return WorktreePresentation.cleanBranch(branch)
        }
        return placeName(of: node)
    }

    /// Of the area it is in. `nil` in the one of a project without Git.
    private func placeName(of node: CanvasNode) -> String? {
        guard let area = model.area(node.area) else { return projectAreaLabel }
        return area.branch.map(WorktreePresentation.cleanBranch) ?? ProgramList.name(ofFolder: area.folder, home: "")
    }

    /// Stable key for a Git worktree: identity when known, path as fallback (distinct from preserved canvas area UUIDs).
    static func worktreeKey(_ worktree: Worktree) -> String {
        worktree.identity.map { "id:\($0)" } ?? "path:\(worktree.path)"
    }

    /// Navigable worktrees (and any extra areas already on canvas) of the current project for search.
    func searchWorktreeItems() -> [SearchItem] {
        let home = environment().home
        var items: [SearchItem] = []
        var seenAreaIDs: Set<UUID> = []

        let shownByArea = Dictionary(grouping: model.document.nodes.filter { model.element(of: $0) != nil }, by: \.area)

        func countText(_ nodes: [CanvasNode]?) -> String {
            guard let nodes else { return "Vazia" }
            return ElementCount.text(nodes.count, areTerminals: nodes.allSatisfy(\.isTerminal))
        }

        if case .repository(let worktrees, _)? = worktrees.report {
            for worktree in WorktreePresentation.ordered(worktrees) {
                let mappedID = worktree.isCurrent ? nil : model.area(of: worktree.path, identity: worktree.identity)?.id
                guard WorktreePresentation.isEnabled(worktree, hasArea: mappedID != nil) else { continue }
                if let mappedID { seenAreaIDs.insert(mappedID) }
                let exists = worktree.isCurrent || mappedID != nil
                items.append(SearchItem(
                    target: .worktree(Self.worktreeKey(worktree)),
                    kind: .worktree,
                    icon: .symbol(.branch),
                    title: WorktreePresentation.title(of: worktree),
                    subtitleLeading: "Worktree",
                    subtitleTrailing: countText(exists ? shownByArea[mappedID] : nil),
                    searchableContext: WorktreePresentation.folderName(of: worktree),
                    path: CleanName.withoutControls(TerminalFrameView.abbreviate(worktree.path, home: home)),
                    action: .worktree(worktree)
                ))
            }
        }
        for area in model.document.areas where !seenAreaIDs.contains(area.id) {
            let title = area.branch.map(WorktreePresentation.cleanBranch)
                ?? ProgramList.name(ofFolder: area.folder, home: "")
            items.append(SearchItem(
                target: .area(area.id),
                kind: .worktree,
                icon: .symbol(.branch),
                title: title,
                subtitleLeading: "Worktree",
                subtitleTrailing: countText(shownByArea[area.id]),
                searchableContext: ProgramList.name(ofFolder: area.folder, home: ""),
                path: CleanName.withoutControls(TerminalFrameView.abbreviate(area.folder, home: home)),
                action: .area(area.id)
            ))
        }
        return items
    }

    struct MapSnapshot {
        let areas: [MapAreaInput]
        let terminals: [MapTerminalInput]
        let branchContent: MapPanelModel.BranchContent
        let readFailed: Bool
    }

    /// Live snapshot of areas, element frames and branches for the project map panel, grouped in a single pass.
    func mapSnapshot() -> MapSnapshot {
        let activeArea = model.activeArea
        let hasActiveReadyArea = !isMakingInUse
        let framesByID = Dictionary(
            uniqueKeysWithValues: canvasView.elementViews.map { ($0.elementID, canvasView.documentFrame(of: $0)) }
        )
        var mapTerminals: [MapTerminalInput] = []
        var liveBoundsByArea: [UUID?: CGRect] = [:]
        var nonEmptyAreas: Set<UUID?> = []
        for node in model.document.nodes {
            nonEmptyAreas.insert(node.area)
            guard let frame = framesByID[node.id] else { continue }
            mapTerminals.append(MapTerminalInput(id: node.id, areaID: node.area, frame: frame))
            liveBoundsByArea[node.area] = liveBoundsByArea[node.area].map { $0.union(frame) } ?? frame
        }
        let fallbackBounds: [UUID?: CGRect] = model.document.areas.contains(where: { liveBoundsByArea[$0.id] == nil })
            ? model.boundsByArea()
            : [:]

        var mapAreas: [MapAreaInput] = []
        if let projectBounds = liveBoundsByArea[nil] {
            mapAreas.append(MapAreaInput(
                id: nil, frame: projectBounds, isActive: hasActiveReadyArea && activeArea == nil, isEmpty: false
            ))
        }
        for area in model.document.areas {
            let bounds = liveBoundsByArea[area.id] ?? fallbackBounds[area.id] ?? area.frame
            mapAreas.append(MapAreaInput(
                id: area.id, frame: bounds, isActive: hasActiveReadyArea && activeArea == area.id,
                isEmpty: !nonEmptyAreas.contains(area.id)
            ))
        }

        let branchContent: MapPanelModel.BranchContent
        let readFailed: Bool
        switch worktrees.report {
        case _ where !hasProject:
            branchContent = .noProject
            readFailed = false
        case .noRepository:
            branchContent = .noRepository
            readFailed = false
        case .repository(let items, let extent):
            var rows: [MapBranchItem] = []
            var seenAreaIDs: Set<UUID> = []
            for worktree in WorktreePresentation.ordered(items) {
                let mappedID = worktree.isCurrent ? nil : model.area(of: worktree.path, identity: worktree.identity)?.id
                let isEnabled = WorktreePresentation.isEnabled(worktree, hasArea: mappedID != nil)
                if isEnabled, let mappedID { seenAreaIDs.insert(mappedID) }
                let isActive = hasActiveReadyArea && isEnabled
                    && (worktree.isCurrent ? activeArea == nil : (mappedID != nil && activeArea == mappedID))
                rows.append(MapBranchItem(
                    id: Self.worktreeKey(worktree),
                    title: WorktreePresentation.title(of: worktree),
                    isActive: isActive,
                    isDetached: worktree.branch == nil,
                    isEnabled: isEnabled,
                    action: .worktree(worktree)
                ))
            }
            for area in model.document.areas where !seenAreaIDs.contains(area.id) {
                let title = area.branch.map(WorktreePresentation.cleanBranch)
                    ?? ProgramList.name(ofFolder: area.folder, home: "")
                rows.append(MapBranchItem(
                    id: "area:\(area.id.uuidString)",
                    title: title,
                    isActive: hasActiveReadyArea && activeArea == area.id,
                    isDetached: false,
                    isEnabled: true,
                    action: .area(area.id)
                ))
            }
            branchContent = .list(rows, truncated: extent == .truncated)
            readFailed = lastWorktreeReadFailed
        case .unreadable, nil:
            if workspace.usesGit == false {
                branchContent = .noRepository
                readFailed = false
            } else {
                var rows: [MapBranchItem] = []
                for area in model.document.areas {
                    let title = area.branch.map(WorktreePresentation.cleanBranch)
                        ?? ProgramList.name(ofFolder: area.folder, home: "")
                    rows.append(MapBranchItem(
                        id: "area:\(area.id.uuidString)",
                        title: title,
                        isActive: hasActiveReadyArea && activeArea == area.id,
                        isDetached: false,
                        isEnabled: true,
                        action: .area(area.id)
                    ))
                }
                if liveBoundsByArea[nil] != nil || !rows.isEmpty, let label = projectAreaLabel {
                    rows.append(MapBranchItem(
                        id: "project",
                        title: label,
                        isActive: hasActiveReadyArea && activeArea == nil,
                        isDetached: false,
                        isEnabled: true,
                        action: .area(nil)
                    ))
                }
                let failed = lastWorktreeReadFailed || !isReadingWorktrees
                if !rows.isEmpty {
                    branchContent = .list(rows, truncated: false)
                    readFailed = failed
                } else {
                    branchContent = isReadingWorktrees ? .loading : .unreadable
                    readFailed = branchContent == .unreadable
                }
            }
        }
        return MapSnapshot(areas: mapAreas, terminals: mapTerminals, branchContent: branchContent, readFailed: readFailed)
    }

    /// `git switch` in a terminal changes what the worktrees are called. Going to another folder does not, but both may come
    /// at once, and then the branch is not the one the list has. The names always come from Git: the terminal may be in
    /// another repository inside the worktree.
    private func noteBranch(_ state: TerminalState) {
        guard hasProject, state.project == workspace.id, let branch = state.branch else { return }
        let last = lastBranches.updateValue((state.folder, branch), forKey: state.id)
        if let last, last.folder == state.folder, last.branch == branch { return }
        // The list may be about to change to what was there before this.
        let isListOld = worktree(around: state.folder).map { $0.title != branch || (last != nil && worktrees.isReading) }
        if last?.folder == state.folder || isListOld == true { worktrees.refresh() }
    }

    // MARK: Open

    /// The area stays on the canvas until the answer, and without one nothing is created.
    private func askWhatToOpen(
        at frame: CGRect, in destination: Destination, expecting branch: Task<StrokeBranch, Never>?, asking: Bool
    ) {
        isAskingWhatToOpen = true
        drawing = destination
        canvasView.holdPreview(at: frame)
        opener.open(in: destination.folder, asking: asking, isWanted: { [weak self] in self?.isActive == true }) { [weak self] content in
            guard let self else { return }
            isAskingWhatToOpen = false
            canvasView.releasePreview()
            // The tool turned off when the question came, and this waited for the answer.
            if !canvasView.isToolActive { toolChanged(nil) }
            guard let content, isActive else { return }
            keyboardChoice += 1
            // Before the task starts, a click may already have come.
            let choice = keyboardChoice, asked = notices.offers
            // From now on: a reading of the worktrees may come before the task starts.
            let id = TerminalID()
            opening[id] = destination
            Task {
                await self.openTerminal(
                    id, with: content, at: frame, in: destination, expecting: branch, choice: choice, asked: asked
                )
            }
        }
    }

    /// The answer may come with another project on the screen. The terminal is still of this one, where it was drawn.
    private func openTerminal(
        _ id: TerminalID, with content: TerminalOpening, at frame: CGRect, in destination: Destination,
        expecting branch: Task<StrokeBranch, Never>?, choice: Int, asked: Int
    ) async {
        defer {
            opening[id] = nil
            if opening.isEmpty { questions.onAvailable?() }
        }
        // On a busy Mac the area is drawn before this comes. Opening without it would let a change of branch go by unseen.
        var expectedBranch: String?
        switch await branch?.value {
        case .known(let known): expectedBranch = known
        // The canvas already says that the service is gone, and the person draws again.
        case .lost: return
        case nil: break
        }
        // After a failure the reason is still on the canvas, and drawing an area must not create anything.
        guard let client = await connection.connect() else { return }
        guard isStillThere(destination) else {
            if isActive { notices.notify(.destinationChanged, asked: asked) }
            return
        }

        let request = Request.open(
            id: id, project: workspace.id, folder: destination.folder, expectedBranch: expectedBranch,
            worktree: destination.area.map { _ in WorktreeClaim(project: workspace.folder, identity: destination.identity) },
            grid: TerminalFrameView.grid(for: frame.size, content.style),
            // The other ones go along with the theme, which the service already knows.
            palette: content.style?.background == nil ? nil : TerminalPalette.of(canvasView.theme, content.style)
        )
        do {
            _ = try await client.request(request, as: TerminalState.self) { @MainActor [weak connection] state in
                connection?.add(state, from: client)
            }
        } catch {
            guard connection.client === client else { return }
            switch error as? NexoError {
            case .channelClosed: connection.lost()
            case .destinationChanged: if isActive { notices.notify(.destinationChanged, asked: asked) }
            // The folder of the worktree was gone before the release.
            case .invalidFolder where destination.area != nil: if isActive { notices.notify(.destinationChanged, asked: asked) }
            default: await onOpenFailed?(asked)
            }
            // What the person saw may be old.
            if destination.area != nil { worktrees.refresh() }
            return
        }
        guard connection.client === client else { return }
        notices.dismiss(.serviceStopped)
        notices.dismiss(.shellFailedToOpen)
        notices.dismiss(.destinationChanged)
        // The folder is good after all.
        if !isSettled, isActive { showTerminals() }
        // Its shell may have exited already.
        guard let known = connection.terminals.first(where: { $0.id == id }) else { return }
        model.add(id.value, at: frame, in: destination.area, title: content.title, appearance: content.style)
        // Only to this one, which has just opened: a terminal that comes back never runs it again.
        if let input = content.input { typeOnceReady(input, in: id, client) }
        if choice > areaChoice {
            areaChoice = choice
            model.activate(destination.area)
        }
        if isActive {
            showFrameView(known, client, at: frame)
            reorder()
            showAreas()
            showDestination()
            onWorktreesChange?()
        }
        save()
        guard isActive, choice == keyboardChoice, canvasView.enlarged == nil, !canvasView.isArranging,
              let frameView = canvasView.frameView(id) else { return }
        if canvasView.modal == nil {
            giveKeyboard(frameView)
        } else if inUseBeforeDialog == nil, selectionBeforeDialog.isEmpty {
            // Nobody was waiting for the keyboard, and this is the last thing the person asked for.
            inUseBeforeDialog = frameView
        }
    }

    // MARK: What a new terminal opens with

    /// A shell that is still starting may throw away what comes before it can read. It is ready when it writes something, as its
    /// prompt. One that writes nothing, or that is no longer on the screen, gets the line a moment later.
    private func typeOnceReady(_ line: Data, in id: TerminalID, _ client: NexoClient) {
        let environment = environment()
        firstLines[id] = FirstLine(text: line, client: client, limit: Task { [weak self, clock = environment.shellClock] in
            try? await clock.sleep(for: environment.shellSilence)
            if !Task.isCancelled { self?.typeFirstLine(in: id) }
        })
    }

    /// Once, and never to a shell that is gone or to another service.
    private func typeFirstLine(in id: TerminalID) {
        guard let line = forgetFirstLine(of: id), connection.client === line.client,
              connection.terminals.first(where: { $0.id == id })?.situation == .live else { return }
        line.client.sendInput(id, line.text)
    }

    /// What opens goes first, or it would end in the middle of what the person writes. The shell is ready for neither before
    /// that.
    private func sendTyped(_ bytes: Data, to id: TerminalID, _ client: NexoClient) {
        guard firstLines[id]?.client === client else { return client.sendInput(id, bytes) }
        firstLines[id]?.text.append(bytes)
    }

    @discardableResult
    private func forgetFirstLine(of id: TerminalID) -> FirstLine? {
        let line = firstLines.removeValue(forKey: id)
        line?.limit.cancel()
        return line
    }

    /// The person drew one that is not a terminal. Nobody else has to answer: it is there at once, with the keyboard. Before
    /// the layout is put together nothing can be added to it, and what was drawn waits for `showTerminals`.
    private func addElement(_ element: CanvasElement, at frame: CGRect, in area: UUID?) {
        guard isSettled else {
            return pendingElements.append(PendingElement(element: element, frame: frame, area: area, choice: keyboardChoice))
        }
        keyboardChoice += 1
        areaChoice = keyboardChoice
        model.add(UUID(), as: element, at: frame, in: area)
        model.activate(area)
        // With the area the model gave it.
        guard let node = model.document.nodes.last else { return }
        showElement(node)
        reorder()
        showAreas()
        showDestination()
        onWorktreesChange?()
        // Only once: a second time would put this layout in the place of the previous copy.
        save()
        if let view = canvasView.elementView(node.id) { giveKeyboard(view) }
    }

    /// Only in the layout: `showTerminals` shows them with all the others, and gives the keyboard to the one in front. True if
    /// there was any.
    private func addPendingElements() -> Bool {
        guard let last = pendingElements.last else { return false }
        for pending in pendingElements {
            model.add(UUID(), as: pending.element, at: pending.frame, in: pending.area)
            // A terminal drawn before it, and still opening, no longer changes the area either.
            if pending.choice >= areaChoice {
                areaChoice = pending.choice
                model.activate(pending.area)
            }
        }
        pendingElements = []
        // A terminal drawn before it, and still opening, no longer gets the keyboard. One drawn after it does.
        if last.choice == keyboardChoice {
            keyboardChoice += 1
            areaChoice = keyboardChoice
        }
        return true
    }

    /// Nothing that the person wrote stays out of the canvas. A layout that this session does not touch may have the places of
    /// these: then the ones they get here are not saved, and every window finds others.
    private func addLostElements() -> Bool {
        guard let lost = lostElements?(Set(model.savedDocument.nodes.map(\.id))), !lost.isEmpty else { return false }
        typealias N = Metrics.Note
        let places = model.placesForLost(
            lost.count, size: N.foundSize, gap: N.foundGap, inRow: N.foundInRow, visibleArea: canvasView.visibleArea
        )
        for (lost, place) in zip(lost, places) { model.add(lost.id, as: lost.element, at: place, file: lost.file) }
        return true
    }

    /// They were only found after the canvas came to the screen. Before that, `showTerminals` looks for them.
    func showLostElements() {
        guard isOnScreen, addLostElements() else { return }
        model.document.nodes.forEach(showElement)
        reorder()
        showAreas()
        onWorktreesChange?()
        save()
    }

    /// The person opened this file, which gets a free place in view and in the area in use. `nil` before the canvas is ready.
    func addFile(_ file: FileReference, as element: CanvasElement) -> UUID? {
        guard isActive, isSettled else { return nil }
        typealias N = Metrics.Note
        let id = UUID(), places = model.placesForLost(
            1, size: N.foundSize, gap: N.foundGap, inRow: N.foundInRow, visibleArea: canvasView.visibleArea
        )
        guard let place = places.first else { return nil }
        model.add(id, as: element, at: place, in: model.activeArea, file: file)
        guard let node = model.document.nodes.last else { return nil }
        // It is as good a start as drawing one.
        canvasView.onStartCreating?()
        showElement(node)
        reorder()
        showAreas()
        onWorktreesChange?()
        save()
        return id
    }

    /// The file has another name, or is somewhere else. Also of a project that is not on the screen.
    func setFile(_ file: FileReference, of id: UUID) { if model.setFile(file, of: id) { save() } }

    /// Only once, and only of the types that the service knows nothing about.
    private func showElement(_ node: CanvasNode) {
        guard canvasView.elementView(node.id) == nil,
              let type = elementTypes.first(where: { $0.element.kind == node.kind }) else { return }
        let view = type.makeView(node, canvasView.theme)
        view.frame = node.frame
        view.onRemove = { [weak self] in
            guard let self, !self.canvasView.isCovered, !self.questions.isLeaving else { return }
            self.removeElement(node.id)
        }
        listen(to: view)
        onShowElement?(view)
        canvasView.elementViews.append(view)
    }

    /// Takes one that is not a terminal off the canvas. Returns what `putBack` needs.
    func takeAway(_ id: UUID) -> (node: CanvasNode, below: UUID?)? {
        guard let place = model.place(of: id), !place.node.isTerminal else { return nil }
        removeElement(id)
        return place
    }

    /// The person wants it where it was.
    func putBack(_ place: (node: CanvasNode, below: UUID?)) {
        model.restore(place.node, above: place.below)
        if isOnScreen, let node = model.place(of: place.node.id)?.node {
            showElement(node)
            reorder()
            showAreas()
            onWorktreesChange?()
        }
        save()
    }

    /// What the canvas does with a click is the same for every element.
    private func listen(to view: ElementFrameView) {
        let id = view.elementID
        view.onClick = { [weak self] in self?.focus(id) }
        view.onTakeKeyboard = { [weak self] in self?.tookKeyboard(id) }
        view.onTyping = { [weak self] in self?.typed(in: id) }
        view.onLeave = { [weak self] in self?.pick([id]) }
        view.onDoubleClick = { [weak self] in
            guard let self, !self.canvasView.isCovered else { return }
            self.toggleEnlarged(id)
        }
    }

    private func showFrameView(
        _ state: TerminalState, _ client: NexoClient, at frame: CGRect, fittingGrid: Bool = false
    ) {
        let id = state.id, environment = environment()
        receivedChange.remove(id)
        noteBranch(state)
        let node = model.place(of: id.value)?.node
        let frameView = TerminalFrameView(
            state: state, theme: canvasView.theme, title: node?.customTitle, style: node?.terminalAppearance, home: environment.home,
            clipboard: environment.clipboard, showsBranch: hasProject
        )
        frameView.frame = frame
        frameView.surface.screen.onTyping = { [weak self, weak questions] in
            questions?.edited()
            self?.typed(in: id.value)
        }
        frameView.surface.onInput = { [weak self] in
            guard let self else { return client.sendInput(id, $0) }
            sendTyped($0, to: id, client)
        }
        frameView.surface.cursorAbove = { [weak canvasView] in canvasView?.cursorAbove($0) }
        frameView.surface.pointerReaches = { [weak canvasView] in canvasView?.pointerReaches($0) ?? true }
        let isCovered: () -> Bool = { [weak canvasView] in canvasView?.isCovered ?? false }
        frameView.surface.isCovered = isCovered
        frameView.enlargeButton.isCovered = isCovered
        frameView.closeButton.isCovered = { [weak self, weak canvasView] in
            (canvasView?.isCovered ?? false) || self?.questions.isLeaving == true
        }
        listen(to: frameView)
        frameView.enlargeButton.onClick = { [weak self] in
            guard let self, !self.canvasView.isCovered else { return }
            self.toggleEnlarged(id.value)
        }
        frameView.closeButton.onClick = { [weak self] in
            guard let self, !self.canvasView.isCovered, !self.questions.isLeaving else { return }
            self.requestClose(id)
        }
        frameView.closeButton.onHover = { [weak self, weak frameView] hovering in
            if let frameView { self?.canvasView.showTip(for: frameView, hovering) }
        }
        canvasView.elementViews.append(frameView)
        Task { [weak frameView] in
            // The shell may have exited between the response and this request.
            do {
                let attached = try await client.request(.attach(id), as: TerminalState.self) { @MainActor [weak frameView] _ in
                    frameView?.isAttached = true
                }
                guard connection.client === client else { return }
                // The project may have left the screen before this request went out.
                guard let shown = canvasView.frameView(id) else { return client.post(.detach(id)) }
                guard shown === frameView else { return }
                if !receivedChange.contains(id) {
                    connection.know(attached)
                    shown.update(attached)
                    noteBranch(attached)
                    showSituations()
                    updateSecureInput()
                }
                if fittingGrid { fitGrid(of: shown) }
            } catch NexoError.unknownTerminal {
                guard connection.client === client else { return }
                if retryPending.contains(id), openings.restoring.contains(id) { return connection.lost() }
                connection.forget(id)
                removeTerminal(id)
            } catch {
                if connection.client === client, retryPending.contains(id), openings.restoring.contains(id) {
                    return connection.lost()
                }
                snapshotArrived(id)
            }
        }
    }

    // MARK: Loading

    /// Only when there are places to fill.
    func beginLoading(retrying: Bool = false) {
        finishLoading()
        let hidden = kept
        let count = model.savedDocument.nodes.count { $0.isTerminal && !hidden.contains(TerminalID($0.id)) }
        let expected = retrying ? max(1, count) : count
        if openings.question(workspace.id) != nil { return }
        guard expected > 0 else { return }
        let delay = environment().loadingDelay
        var state = LoadingState(expected: expected)
        state.delayTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.showLoading()
        }
        loading = state
        if retrying { showLoading() }
    }

    private func showLoading() {
        guard var state = loading, !state.isShown else { return }
        state.isShown = true
        loading = state
        canvasView.show(
            loading: LoadingView(project: workspace.name, progress: state.progress, theme: canvasView.theme)
        )
    }

    private func loadingAfterList(_ ids: [TerminalID]) {
        guard var state = loading else { return }
        guard !ids.isEmpty else { return finishLoading() }
        state.connected = true
        state.expected = ids.count
        state.pending = Set(ids)
        let limit = environment().loadingLimit
        state.limitTask = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.finishLoading()
        }
        loading = state
        canvasView.loading?.progress = state.progress
    }

    private func snapshotArrived(_ id: TerminalID) {
        guard var state = loading, state.pending.remove(id) != nil else { return }
        state.received += 1
        loading = state
        canvasView.loading?.progress = state.progress
        if state.pending.isEmpty { finishLoading() }
    }

    func finishLoading() {
        guard let state = loading else { return }
        state.delayTask?.cancel()
        state.limitTask?.cancel()
        loading = nil
        // Whoever waits for the terminals hears of it either way.
        if state.isShown { canvasView.show(loading: nil) } else if isActive { tellFailureLater() }
    }

    /// The text of some terminals is still on its way, and the loading view may still come over the canvas.
    var isLoading: Bool { loading != nil }

    // MARK: Terminals without a shell

    /// One missing folder at a time, and it does not change while it is still missing. A shell also fails to open where macOS
    /// does not let it in, so the notice about the shell waits for what the folder says. `checkingAgain` is for when that may
    /// have changed.
    private func showSituations(checkingAgain: Bool = false) {
        let states = canvasView.frameViews.map(\.state)
        let failed = Set(states.filter { $0.situation == .shellFailed }.map(\.folder))
        badFolders = badFolders.filter { failed.contains($0.key) }
        let gone = badFolders.filter { $0.value != .denied }
        let missing = states.filter { $0.situation == .folderMissing || gone[$0.folder] != nil }.map(\.folder)
        let shown = notices.missingFolder
        if shown.map(missing.contains) != true {
            if let shown { notices.dismiss(.folderMissing(shown)) }
            if let next = missing.first { notices.notify(.folderMissing(next)) }
        }
        let unexplained = failed.subtracting(badFolders.keys)
        if unexplained.isEmpty { notices.dismiss(.shellFailedToReopen) }
        if checkingAgain {
            checkFolders(failed)
        } else if !notices.has(.shellFailedToReopen) {
            checkFolders(unexplained)
        }
    }

    private func checkFolders(_ folders: Set<String>) {
        guard !folders.isEmpty, folderCheck == nil else { return }
        folderCheck = Task {
            var good: Set<String> = [], back: Set<String> = [], isComplete = true
            for folder in folders.sorted() {
                let report = await onShellFailed?(folder)
                guard !Task.isCancelled else { return }
                if let report, let problem = FolderProblem(report) {
                    badFolders[folder] = problem
                } else if report == nil {
                    isComplete = false
                } else if badFolders.removeValue(forKey: folder) != nil {
                    back.insert(folder)
                } else {
                    good.insert(folder)
                }
            }
            // The folder was the only reason, and it is over.
            if !back.isEmpty { await reopenShells { $0.situation == .shellFailed && back.contains($0.folder) ? $0.folder : nil } }
            guard !Task.isCancelled else { return }
            folderCheck = nil
            let isShellToBlame = canvasView.frameViews.contains { $0.state.situation == .shellFailed && good.contains($0.state.folder) }
            if isShellToBlame, !notices.has(.shellFailedToReopen) { notices.notify(.shellFailedToReopen) }
            // Without an answer, the next change in a terminal asks again.
            if isComplete { showSituations() }
        }
    }

    private func stopCheckingFolders() {
        folderCheck?.cancel()
        folderCheck = nil
        missingReopen?.cancel()
        missingReopen = nil
        needsMissingReopen = false
        forgetFoldersGivenUp()
    }

    /// macOS lets Nexo into the folder of the project again. That is why these shells had failed, and they open again now or
    /// when the project comes to the screen.
    func folderIsBack() {
        for state in visibleTerminals where state.situation == .shellFailed && state.isInFolder(of: workspace) {
            badFolders[state.folder] = .denied
        }
        if isActive, isSettled { showSituations(checkingAgain: true) }
    }

    /// The new place of a folder is the same for every terminal that was in it.
    func locate(_ folder: String) async {
        // The project has to know too, or the next terminal would not open.
        if folder == workspace.folder {
            await onLocateProject?()
            return
        }
        guard !isChoosingFolder else { return }
        isChoosingFolder = true
        connection.cancelAutomaticReopen()
        holdFoldersGivenUp()
        let name = ProgramList.name(ofFolder: folder, home: environment().home)
        let chosen = await environment().folderPicker.pick(message: "Localize a pasta \(name).", prompt: "Localizar")
        if let chosen {
            choseAnother(for: folder)
            await reopenShells(chosen: chosen) { $0.situation != .live && $0.folder == folder ? chosen : nil }
        }
        isChoosingFolder = false
        tellFailureLater()
        if chosen == nil { await reopenShells(backIn: folder) }
        resumeMissingReopen()
    }

    /// The person gave up showing where this folder is, and meanwhile it may have come back to its place. A shell only opens if the
    /// service finds there what the terminal had, and not another worktree.
    func reopenShells(backIn folder: String) async {
        foldersGivenUp.insert(folder)
        await reopenFoldersGivenUp()
    }

    /// The person is about to show where a folder is. What is being read about the ones of before no longer counts, and they are
    /// read again after that.
    func holdFoldersGivenUp() {
        folderSearches += 1
        givenUpReopen?.cancel()
        givenUpReopen = nil
    }

    private func forgetFoldersGivenUp() {
        holdFoldersGivenUp()
        foldersGivenUp = []
    }

    /// Having given up before on this folder, or on one around or inside it, no longer counts.
    func choseAnother(for folder: String) {
        foldersGivenUp = foldersGivenUp.filter {
            FolderPath.rest(of: $0, in: folder) == nil && FolderPath.rest(of: folder, in: $0) == nil
        }
    }

    /// One at a time, and whoever comes meanwhile waits for the same one.
    private func reopenFoldersGivenUp() async {
        if givenUpReopen == nil {
            givenUpReopen = Task {
                while !Task.isCancelled, !isLocating, let folder = foldersGivenUp.first {
                    await reopenFolderGivenUp(folder)
                    if !Task.isCancelled { foldersGivenUp.remove(folder) }
                }
                if !Task.isCancelled { givenUpReopen = nil }
            }
        }
        await givenUpReopen?.value
    }

    private func reopenFolderGivenUp(_ folder: String) async {
        func waits(_ state: TerminalState) -> Bool {
            state.situation == .folderMissing && (state.folder == folder || state.folder.hasPrefix(folder + "/"))
        }
        func isWaiting() -> Bool {
            isActive && isSettled && visibleTerminals.contains { $0.project == workspace.id && waits($0) }
        }
        guard isWaiting() else { return }
        // Of another worktree the service knows the identity. In the one of the project, linked or not, any repository would do.
        let project = workspace.folder
        if FolderPath.rest(of: folder, in: project) != nil, worktree(around: folder)?.isCurrent != false {
            let isInPlace = await isProjectInPlace?() == true
            guard isInPlace, !Task.isCancelled, isWaiting(), workspace.folder == project else { return }
        }
        await reopenShells { waits($0) ? $0.folder : nil }
        // The last reading of the worktrees is from when the folder was missing.
        if isActive, !Task.isCancelled { worktrees.refresh() }
    }

    /// The folder of the project went from one place to another, and so did what is inside it. A terminal that was out of it
    /// tries its own folder, which may be back.
    func reopenShells(movedFrom old: String, to new: String) async {
        await reopenShells(chosen: new) { state in
            guard state.situation != .live else { return nil }
            let wasInside = state.folder == old || state.folder.hasPrefix(old + "/")
            return wasInside ? new + state.folder.dropFirst(old.count) : state.folder
        }
    }

    func reopenFailedShells() async {
        await reopenShells { $0.situation == .shellFailed ? $0.folder : nil }
        if isActive { showSituations(checkingAgain: true) }
    }

    private var hasReadyMissingShells: Bool {
        visibleTerminals.contains {
            $0.project == workspace.id && $0.situation == .folderMissing
                && worktree(around: $0.folder)?.folder == .ready
        }
    }

    /// The person is showing where a folder is, or going to another project.
    private var isLocating: Bool {
        isChoosingFolder || canvasView.isChangingWorkspace || isProjectLocating?() == true
    }

    private var isMissingReopenBlocked: Bool { isLocating || connection.isReopening }

    /// Terminals waiting for a worktree folder that Git now sees as ready try to reopen, without claiming another worktree. None
    /// does while another repository is in the place of the project: the list would be of that one. The next reading tries again.
    private func reopenMissingShells() {
        guard isActive, isSettled, connection.client != nil, hasReadyMissingShells else { return }
        if missingReopen != nil || isMissingReopenBlocked {
            needsMissingReopen = true
            return
        }
        needsMissingReopen = false
        let client = connection.client
        missingReopen = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            defer {
                if !Task.isCancelled {
                    self.missingReopen = nil
                    self.resumeMissingReopen()
                }
            }
            @MainActor func isStillHere() -> Bool { self.isActive && self.isSettled && self.connection.client === client }
            guard isStillHere() else { return }
            if self.isMissingReopenBlocked {
                self.needsMissingReopen = true
                return
            }
            let project = self.workspace.folder, searches = self.folderSearches
            let isInPlace = await self.isProjectInPlace?() == true
            guard !Task.isCancelled, isStillHere() else { return }
            if self.isMissingReopenBlocked || self.folderSearches != searches || self.workspace.folder != project {
                self.needsMissingReopen = true
                return
            }
            guard isInPlace else { return }
            let shells: [(id: TerminalID, folder: String)] = self.visibleTerminals.compactMap { state in
                guard state.project == self.workspace.id, state.situation == .folderMissing,
                      self.worktree(around: state.folder)?.folder == .ready else { return nil }
                return (state.id, state.folder)
            }
            guard !shells.isEmpty else { return }
            let result = await self.connection.reopenAutomatically(shells)
            if result != .completed, isStillHere() { self.needsMissingReopen = true }
        }
    }

    /// Retries a deferred automatic recovery once what blocked it ends, checking project, connection, situation and folder again.
    func resumeMissingReopen() {
        if !foldersGivenUp.isEmpty, !isLocating { Task { await reopenFoldersGivenUp() } }
        guard needsMissingReopen else { return }
        if missingReopen != nil || isMissingReopenBlocked { return }
        needsMissingReopen = false
        reopenMissingShells()
    }

    /// In the folder each one gets. The notice stays while one of them fails.
    private func reopenShells(chosen: String? = nil, in folder: (TerminalState) -> String?) async {
        let shells: [(id: TerminalID, folder: String)] = visibleTerminals.compactMap { state in
            guard state.project == workspace.id, let folder = folder(state) else { return nil }
            return (state.id, folder)
        }
        guard !shells.isEmpty else { return }
        await connection.reopen(shells, chosen: chosen)
    }

    // MARK: Focus and order

    /// Only for what the person does: a terminal that is still opening no longer gets the keyboard.
    private func focus(_ id: UUID) {
        guard model.group(id) == nil else { return focus(group: id) }
        keyboardChoice += 1
        areaChoice = keyboardChoice
        let node = model.document.nodes.first { $0.id == id }
        let isOtherArea = node.map { model.activate($0.area) } ?? false
        let isOtherOrder = model.bringToFront(id)
        if isOtherOrder { reorder() }
        if isOtherArea {
            showAreas()
            showDestination()
            onWorktreesChange?()
        }
        if isOtherArea || isOtherOrder { save() }
        if let view = canvasView.elementView(id) { giveKeyboard(view) }
    }

    /// What is typed goes to this element alone, so nothing stays selected. For a terminal without the service, or with
    /// something over the elements, the keyboard waits.
    private func giveKeyboard(_ view: ElementFrameView) {
        inUse = view.elementID
        select([])
        guard connection.client != nil || !(view is TerminalFrameView), !canvasView.holdsElements else { return }
        isGivingKeyboard = true
        view.takeKeyboard()
        isGivingKeyboard = false
    }

    /// It did not wait for `giveKeyboard`, as when VoiceOver goes into a text. For everything else that is a click on it.
    private func tookKeyboard(_ id: UUID) {
        guard !isGivingKeyboard else { return }
        keyboardChoice += 1
        inUse = id
        select([])
    }

    /// Whoever goes on typing here wants the keyboard here, and a terminal still opening does not take it in the middle of a
    /// word. Without the service a terminal takes no letters.
    private func typed(in id: UUID) {
        guard let view = canvasView.elementView(id), view.isFocused,
              connection.client != nil || !(view is TerminalFrameView) else { return }
        keyboardChoice += 1
        inUse = id
    }

    private func giveKeyboardBack() {
        if let view = inUse.flatMap(canvasView.elementView) { giveKeyboard(view) }
    }

    /// The window, the app, the service, the question on the canvas or what has the keyboard in the window changed.
    func keyboardMoved() {
        updateSecureInput()
        if canvasView.isKeyboardInElement {
            canvasView.mapPanel?.model.clearSelection()
            canvasView.focusedGroup = nil
        }
    }

    /// Always from the whole state, and never from what has just changed: a way out that was forgotten would leave the
    /// protection on for the other apps.
    private func updateSecureInput() {
        let window = canvasView.window as? CanvasWindow
        let typing = canvasView.frameViews.first { $0.surface.screen === window?.firstResponder }
        secureInput.set(
            connection.client != nil && window?.hasKeyboard == true && canvasView.modal == nil
                && typing?.state.hidesInput == true
        )
    }

    /// The person chose these.
    private func pick(_ elements: Set<UUID>) {
        keyboardChoice += 1
        select(elements)
    }

    /// With something selected the keyboard is of the canvas, so that nothing typed goes to an element by mistake.
    private func select(_ elements: Set<UUID>) {
        canvasView.focusedGroup = nil
        let hadSelectedArea = selectedArea != nil
        selectedArea = nil
        model.select(elements)
        if !model.selection.isEmpty {
            inUse = nil
            canvasView.window?.makeFirstResponder(canvasView)
            if model.bringToFront(model.selection) {
                reorder()
                save()
            }
        }
        if hadSelectedArea { showAreas() }
        showSelection()
    }

    private func isRemovableEmptyArea(_ id: UUID) -> Bool {
        model.canRemoveArea(id) && model.isEmpty(id)
    }

    private func selectArea(_ id: UUID) {
        guard isActive, isRemovableEmptyArea(id) else {
            clearSelectedArea()
            return
        }
        keyboardChoice += 1
        inUse = nil
        canvasView.focusedGroup = nil
        model.select([])
        showSelection()
        selectedArea = id
        showAreas()
    }

    private func clearSelectedArea() {
        guard selectedArea != nil else { return }
        selectedArea = nil
        showAreas()
    }

    private func showSelection() {
        canvasView.show(selection: model.selection, canUndo: model.canUndo)
    }

    /// Where the keys of the canvas start from: the node of a group, the element in use, or the selected one in front.
    private var current: UUID? {
        canvasView.focusedGroup ?? canvasView.elementViews.last { $0.isFocused || model.selection.contains($0.elementID) }?.elementID
    }

    /// `nil` also with more than one.
    private var onlySelected: ElementFrameView? {
        model.selection.count == 1 ? model.selection.first.flatMap(canvasView.elementView) : nil
    }

    private func handle(_ key: CanvasKey) {
        let viewport = canvasView.bounds.size, start = canvasView.openDeskStart
        switch key {
        case .choose(let direction) where canvasView.focusedGroup != nil: nudge(direction, by: Metrics.GroupNode.step)
        case .push(let direction): nudge(direction, by: Metrics.GroupNode.longStep)
        case .enlarge where canvasView.focusedGroup != nil:
            if let group = canvasView.focusedGroup { canvasView.onGroupClick?(group) }
        case .choose(let direction): choose(model.neighbor(of: current, to: direction, viewport: viewport, from: start))
        case .chooseNext(let forward): choose(model.next(after: current, forward: forward, viewport: viewport, from: start))
        case .enlarge: if let onlySelected { toggleEnlarged(onlySelected.elementID) }
        case .clearSelection: select([])
        case .deleteSelection: deleteSelection()
        }
    }

    private func deleteSelection() {
        guard isOnScreen, !canvasView.isCovered, !questions.isLeaving else { return }
        if let area = selectedArea {
            removeEmptyArea(area)
            return
        }
        let targets = canvasView.elementViews.filter { model.selection.contains($0.elementID) }
        guard !targets.isEmpty else { return }
        deleteElements(targets)
    }

    private func deleteElements(_ targets: [ElementFrameView]) {
        let noteIDs = targets.compactMap { ($0 as? NoteFrameView)?.elementID }
        let terminals = targets.compactMap { $0 as? TerminalFrameView }
        let markdowns = targets.compactMap { $0 as? MarkdownFrameView }
        if !noteIDs.isEmpty {
            if let onDeleteNotes {
                onDeleteNotes(noteIDs)
            } else if noteIDs.count == 1, let note = targets.first(where: { $0.elementID == noteIDs[0] }) as? NoteFrameView {
                note.onAction?(.delete)
            }
        }
        guard isOnScreen, !canvasView.isCovered, !questions.isLeaving else { return }
        if terminals.count == 1, markdowns.isEmpty {
            requestClose(terminals[0].id)
            return
        }
        if markdowns.count == 1, terminals.isEmpty {
            markdowns[0].onAction?(.takeOff)
            return
        }
        guard !terminals.isEmpty || !markdowns.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            await closeSelection(terminals)
            for markdown in markdowns {
                guard isOnScreen, !canvasView.isCovered, !questions.isLeaving,
                      model.selection.contains(markdown.elementID),
                      canvasView.elementView(markdown.elementID) === markdown else { return }
                markdown.onAction?(.takeOff)
            }
        }
    }

    /// Closes every idle terminal in the selection first, then asks about the first one that still has a running program.
    private func closeSelection(_ terminals: [TerminalFrameView]) async {
        var busy: (id: TerminalID, program: String?, folder: String)?
        for terminal in terminals {
            guard isOnScreen, !canvasView.isCovered, !questions.isLeaving,
                  model.selection.contains(terminal.elementID),
                  canvasView.frameView(terminal.id) === terminal,
                  let client = connection.client else { break }
            do {
                switch try await client.request(.close(terminal.id, evenIfRunning: false), as: CloseResult.self) {
                case .closed: removeTerminal(terminal.id)
                case .busy(let program, let folder):
                    if busy == nil { busy = (terminal.id, program, folder) }
                }
            } catch NexoError.unknownTerminal {
                removeTerminal(terminal.id)
            } catch {}
        }
        if let busy, isOnScreen, !canvasView.isCovered, !questions.isLeaving,
           model.selection.contains(busy.id.value), canvasView.frameView(busy.id) != nil {
            ask(busy.id, busy.program, busy.folder)
        }
    }

    private func removeEmptyArea(_ id: UUID) {
        guard isOnScreen, !canvasView.isCovered, !questions.isLeaving else { return }
        guard isRemovableEmptyArea(id) else {
            if selectedArea == id { clearSelectedArea() }
            return
        }
        guard !opening.values.contains(where: { $0.area == id }), drawing?.area != id else { return }
        guard model.removeArea(id) else { return }
        origins[id] = nil
        selectedArea = nil
        save()
        showAreas()
        showDestination()
        onWorktreesChange?()
        environment().announce("Área removida do canvas.")
    }

    private func choose(_ element: UUID?) {
        guard let element else { return }
        if model.group(element) != nil { return focus(group: element) }
        pick([element])
        present(element)
    }

    /// Its node has the keys of the canvas: the arrows move it, and Return opens it.
    private func focus(group: UUID) {
        pick([])
        inUse = nil
        canvasView.window?.makeFirstResponder(canvasView)
        canvasView.focusedGroup = group
        present(group: group)
    }

    private func present(group: UUID, note: String? = nil) {
        guard let node = canvasView.groupNode(group) else { return }
        reveal(node.frame)
        environment().announce([node.group.spokenName, note].compactMap(\.self).joined(separator: ", "))
    }

    /// ⌥⌘ and an arrow. Unlike the arrow alone, it takes the keyboard along.
    func focusNeighbor(_ direction: Direction) {
        guard canvasView.takesCommands,
              let element = model.neighbor(
                  of: current, to: direction, viewport: canvasView.bounds.size, from: canvasView.openDeskStart
              ) else { return }
        focus(element)
        // The node of a group says it by itself.
        present(element)
    }

    /// The person got to this element without the mouse.
    private func present(_ element: UUID, note: String? = nil) {
        guard let frameView = canvasView.elementView(element) else { return }
        reveal(frameView.frame)
        environment().announce([frameView.spokenName, note].compactMap(\.self).joined(separator: ", "))
    }

    private func reorder() {
        let byID = Dictionary(uniqueKeysWithValues: canvasView.elementViews.map { ($0.elementID, $0) })
        canvasView.elementViews = model.document.nodes.compactMap { byID[$0.id] }
    }

    // MARK: Enlarge

    var canToggleEnlarged: Bool {
        if canvasView.enlarged != nil { return !canvasView.isCovered }
        return canvasView.takesCommands && elementInUse != nil
    }

    /// For the name of the command.
    var enlargesAnotherType: Bool { elementInUse.map { !($0 is TerminalFrameView) } ?? false }

    /// The one the commands are about.
    private var elementInUse: ElementFrameView? {
        canvasView.enlarged ?? canvasView.elementViews.first(where: \.isFocused) ?? onlySelected
    }

    /// The note the commands are about.
    var noteInUse: PaperFrameView? {
        canvasView.isCovered || questions.isLeaving ? nil : elementInUse as? PaperFrameView
    }

    func toggleEnlargedFocused() {
        guard canToggleEnlarged, let target = elementInUse else { return }
        toggleEnlarged(target.elementID)
    }

    // MARK: Wires

    /// The ones of the document. They stay in it while nothing can go through them.
    var wires: [CanvasWire] { model.document.wires }

    /// False when one of the terminals is gone, or there is already one between them.
    func connect(_ wire: CanvasWire, goesBothWays: Bool) -> Bool {
        guard model.connect(wire.source, to: wire.target, goesBothWays: goesBothWays, id: wire.id) != nil else { return false }
        save()
        return true
    }

    /// False when it is not there.
    func setGoesBothWays(_ goesBothWays: Bool, on wire: UUID) -> Bool {
        guard wires.contains(where: { $0.id == wire }) else { return false }
        if model.setGoesBothWays(goesBothWays, on: wire) { save() }
        return true
    }

    func disconnect(_ wire: UUID) { if model.disconnect(wire) { save() } }

    /// Whether the terminal in use may be joined to another.
    var canConnectTerminal: Bool {
        canvasView.takesCommands && current.map { !canvasView.wiring.choices(from: $0).isEmpty } == true
    }

    /// The person picks the other one with the keyboard.
    func connectTerminal() {
        if canConnectTerminal, let current { canvasView.wiring.choose(from: current) }
    }

    var canReturnFocusToCanvas: Bool {
        canvasView.takesCommands && canvasView.elementViews.contains(where: \.isFocused)
    }

    func returnFocusToCanvas() {
        guard canReturnFocusToCanvas else { return }
        keyboardChoice += 1
        inUse = nil
        canvasView.window?.makeFirstResponder(canvasView)
    }

    private func toggleEnlarged(_ id: UUID) {
        if canvasView.enlarged != nil { return leaveEnlarged() }
        focus(id)
        notices.dropMessage()
        canvasView.show(enlarged: id)
        showAreas()
        if let frameView = canvasView.enlarged { fitGrid(of: frameView) }
    }

    private func leaveEnlarged() {
        guard let frameView = canvasView.enlarged else { return }
        canvasView.show(enlarged: nil)
        fitGrid(of: frameView)
        (frameView as? TerminalFrameView)?.surface.scrollToEnd()
        giveKeyboard(frameView)
    }

    /// Asks for the grid that fills the frame. The text changes when the service says the program has it. If it refuses,
    /// the terminal goes on with the one it has. No other element has one.
    private func fitGrid(of view: ElementFrameView) {
        guard let frameView = view as? TerminalFrameView else { return }
        connection.client?.post(.resize(frameView.id, TerminalFrameView.grid(for: frameView.frame.size, frameView.style)))
    }

    // MARK: Groups

    /// The ones of the document. They stay in it while the service does not know them.
    var groups: [CanvasGroup] { model.groups }
    var suggestedGroupName: String { model.suggestedGroupName }

    /// It is there from now on, with these terminals. False when it has no place here.
    @discardableResult
    func setGroup(_ id: UUID, name: String, members: [CanvasGroup.Member]) -> Bool {
        let size = GroupNodeView.size(name: name, count: members.count { !$0.isOutside })
        guard let known = model.group(id) else {
            guard model.addGroup(id, name: name, members: members, nodeSize: size) != nil else { return false }
            save()
            return true
        }
        if known.name == name, known.members == members, known.frame.size == size { return true }
        guard model.setGroup(id, name: name, members: members, nodeSize: size) else { return false }
        save()
        return true
    }

    func removeGroup(_ id: UUID) {
        guard model.removeGroup(id) else { return }
        notices.dropMessage(about: id)
        save()
        // What could be undone may be gone with it.
        if isActive { showSelection() }
    }

    var canGroupSelection: Bool {
        canvasView.takesCommands && canvasView.arrange.offersGroups && canvasView.arrange.selectedTerminals.count > 1
    }

    func groupSelection() {
        if canGroupSelection { onGroup?(canvasView.arrange.selectedTerminals) }
    }

    /// The drag ended here. The document has the last word.
    private func move(group: UUID, to frame: CGRect) {
        show(model.apply([group: frame], as: .move), of: group)
    }

    /// Only with the keys on a node.
    private func nudge(_ direction: Direction, by step: CGFloat) {
        guard let group = canvasView.focusedGroup else { return }
        let offset = switch direction {
        case .left: CGVector(dx: -step, dy: 0)
        case .right: CGVector(dx: step, dy: 0)
        case .up: CGVector(dx: 0, dy: -step)
        case .down: CGVector(dx: 0, dy: step)
        }
        show(model.nudge(group: group, by: offset), of: group)
        if let frame = model.group(group)?.frame { reveal(frame) }
    }

    /// `change` is `nil` when it stayed where it was.
    private func show(_ change: LayoutChange?, of group: UUID) {
        if let frame = model.group(group)?.frame { canvasView.place([group: frame]) }
        guard let change else { return }
        finish(change)
        // The node shows it by itself.
        environment().announce("Grupo movido.")
    }

    // MARK: Close

    /// ⌘W. Does nothing without an enlarged, a focused or a single selected terminal, behind a question, or on the way out: Q
    /// is next to W. With another element in use, no terminal closes in its place.
    func closeFocused() {
        if let terminalToClose { requestClose(terminalToClose.id) }
    }

    var canCloseTerminal: Bool { terminalToClose != nil }

    private var terminalToClose: TerminalFrameView? {
        guard !canvasView.isCovered, !questions.isLeaving else { return nil }
        return elementInUse as? TerminalFrameView
    }

    private func requestClose(_ id: TerminalID) {
        Task { await close(id, evenIfRunning: false) }
    }

    private func close(_ id: TerminalID, evenIfRunning: Bool) async {
        guard let client = connection.client else { return }
        do {
            switch try await client.request(.close(id, evenIfRunning: evenIfRunning), as: CloseResult.self) {
            case .closed: removeTerminal(id)
            case .busy(let program, let folder): ask(id, program, folder)
            }
        } catch NexoError.unknownTerminal {
            removeTerminal(id)
        } catch {}
    }

    private func ask(_ id: TerminalID, _ program: String?, _ folder: String) {
        guard isActive, canvasView.modal == nil, let frameView = canvasView.frameView(id) else { return }
        var content = DialogContent.closing(id, program: program, folder: folder, home: environment().home)
        // With one less, there is no group.
        let inWires = lostInWires?(id)
        let ending = model.group(around: id.value).flatMap { group in
            group.inside.count < 3
                ? GroupText.ends(group.name, sayingItKeeps: inWires != nil && keepsConversation?(group.id) == true) : nil
        }
        let lost = [inWires, ending].compactMap(\.self)
        if !lost.isEmpty { content.note = lost.joined(separator: " ") }
        questions.show(content, over: frameView) { [weak self] answer in
            guard answer == 1 else { return }
            Task { await self?.close(id, evenIfRunning: true) }
        }
    }

    // MARK: Questions

    func questionOpened(over frameView: TerminalFrameView?) {
        notices.dropMessage()
        // Behind something else, or without the service, the element in use is still waiting for the keyboard.
        inUseBeforeDialog = canvasView.elementViews.first(where: \.isFocused) ?? inUse.flatMap(canvasView.elementView)
        selectionBeforeDialog = model.selection
        areaBeforeDialog = selectedArea
        groupBeforeDialog = canvasView.focusedGroup
        outlinedUnderDialog = frameView == nil ? inUseBeforeDialog : nil
        select([])
    }

    /// However the question ends, the keyboard goes back to where it was: the element in use, if it is still open, or the
    /// canvas, with the same selection. Never to a terminal the person was not using, where a key could confirm something.
    func questionClosed() {
        if let frameView = inUseBeforeDialog, frameView.window != nil {
            giveKeyboard(frameView)
        } else {
            select(selectionBeforeDialog)
            if selectionBeforeDialog.isEmpty, let area = areaBeforeDialog, isRemovableEmptyArea(area) {
                selectedArea = area
                showAreas()
            }
            if canvasView.groupNode(groupBeforeDialog) != nil { canvasView.focusedGroup = groupBeforeDialog }
        }
        groupBeforeDialog = nil
        areaBeforeDialog = nil
        inUseBeforeDialog = nil
        selectionBeforeDialog = []
        outlinedUnderDialog = nil
        updateSecureInput()
        tellFailureLater()
    }

    /// It ended. Out of the screen only its place goes away.
    func removeTerminal(_ id: TerminalID) {
        forgetFirstLine(of: id)
        guard openings.question(workspace.id) == nil, !kept.contains(id) else { return }
        if retryPending.remove(id) != nil, retryPending.isEmpty { openings.shown(workspace.id) }
        snapshotArrived(id)
        lastBranches[id] = nil
        removeElement(id.value)
    }

    private func removeElement(_ id: UUID) {
        if isActive {
            if canvasView.enlarged?.elementID == id { canvasView.show(enlarged: nil) }
            canvasView.elementViews.removeAll { $0.elementID == id }
            updateSecureInput()
        }
        // Its undo would be of something else now.
        notices.dropMessage(about: id)
        let group = model.group(around: id)
        if model.remove(id) { save() }
        guard isActive else { return }
        showAreas()
        showSituations()
        // After the document, so that the selection comes back without it.
        if canvasView.dialog?.terminal?.value == id { questions.answer(nil) }
        showSelection()
        onWorktreesChange?()
        if let group, model.group(group.id) == nil { onGroupGone?(group) }
    }

    // MARK: Arrange

    var canUndoLayout: Bool { canvasView.takesCommands && model.canUndo }
    var canRedoLayout: Bool { canvasView.takesCommands && model.canRedo }

    func undoLayout() {
        if canUndoLayout, let change = model.undo() { showStep(change, .undone(change.kind)) }
    }

    func redoLayout() {
        if canRedoLayout, let change = model.redo() { showStep(change, .redone(change.kind)) }
    }

    /// The gesture ended here. The views are already in place, but the document has the last word.
    private func arrange(_ gesture: ArrangeGesture.Kind, _ frames: [UUID: CGRect]) {
        let kind: LayoutChange.Kind = if case .move = gesture { .move } else { .resize }
        let change = model.apply(frames, as: kind)
        canvasView.place(Dictionary(uniqueKeysWithValues: model.document.nodes.map { ($0.id, $0.frame) }))
        if let change { finish(change, done(change)) }
    }

    private func arrangeSelection(_ arrangement: Arrangement) {
        guard canvasView.takesCommands, let change = model.arrange(arrangement) else { return }
        canvasView.place(change.after)
        finish(change, done(change))
    }

    private func done(_ change: LayoutChange) -> LayoutMessage {
        let areTerminals = change.after.keys.allSatisfy { canvasView.elementView($0)?.element == .terminal }
        return .done(change.kind, count: change.after.count, areTerminals: areTerminals)
    }

    /// The views are in place.
    /// Without a message, the one before leaves: what it offers to undo is not the last change anymore.
    private func finish(_ change: LayoutChange, _ message: LayoutMessage? = nil) {
        questions.edited()
        fitGrids(change)
        save()
        showSelection()
        if let message { notices.tell(message, about: Set(change.after.keys)) } else { notices.dropMessage() }
    }

    /// What was undone or redone may be out of view.
    private func showStep(_ change: LayoutChange, _ message: LayoutMessage) {
        canvasView.place(change.after)
        let frames = Array(change.after.values)
        if !frames.contains(where: { model.camera.shows($0, in: canvasView.openDesk) }) {
            reveal(frames.reduce(CGRect.null) { $0.union($1) })
        }
        finish(change, message)
    }

    /// Moves the camera only as far as it takes.
    private func reveal(_ area: CGRect) { setCamera(model.camera.revealing(area, in: canvasView.openDesk)) }

    private func fitGrids(_ change: LayoutChange) {
        for (id, frame) in change.after where frame.size != change.before[id]?.size {
            if let view = canvasView.elementView(id) { fitGrid(of: view) }
        }
    }

    // MARK: Camera

    private func moveCamera(_ change: CameraChange) {
        let camera = model.camera, desk = canvasView.desk, middle = CGPoint(x: desk.midX, y: desk.midY)
        switch change {
        case .pan(let delta): setCamera(camera.panned(by: delta))
        case .zoom(let factor, let point): setCamera(camera.zoomed(by: factor, at: point))
        case .zoomIn: setCamera(camera.zoomed(by: Metrics.ZoomControls.step, at: middle))
        case .zoomOut: setCamera(camera.zoomed(by: 1 / Metrics.ZoomControls.step, at: middle))
        case .actualSize: setCamera(camera.zoomed(to: 1, at: middle))
        case .fitAll:
            setCamera(model.cameraShowingAll(in: canvasView.bounds.size, from: canvasView.openDeskStart) ?? camera)
        }
    }

    private func setCamera(_ camera: Camera) {
        guard camera != model.camera else { return }
        model.setCamera(camera, viewport: canvasView.bounds.size)
        canvasView.show(camera)
        cameraSave?.cancel()
        let clock = environment().cameraSaveClock
        cameraSave = Task { [weak self] in
            try? await clock.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.saveCamera()
            self.cameraSave = nil
        }
    }

    /// Until the service answers, a session of a newer version may still ask for the file to stay as it is.
    private func saveCamera() {
        if connection.client != nil, isSettled { save() } else { layoutPending = true }
    }

    /// The size goes to the file with the next change, or on the way out.
    private func windowResized() {
        model.setCamera(model.camera, viewport: canvasView.bounds.size)
        if let frameView = canvasView.enlarged { fitGrid(of: frameView) }
    }

    // MARK: Layout

    /// What the file does not have yet: the last movement of the camera, or a write that failed.
    func savePending() {
        cameraSave?.cancel()
        if layoutPending || model.document.camera != savedCamera { save() }
    }

    /// Before leaving, also without the service. False when it could not be saved.
    func saveBeforeLeaving() -> Bool {
        // A project whose folder has a problem never got to the screen, and its file stays as it is.
        guard isLayoutRead, isSettled || isActive else { return true }
        savePending()
        return !layoutPending || keepsLayoutFile || connection.keepsLayoutFiles
    }

    /// Everything was saved, or left as it was because the person said so.
    func stopSaving() {
        cameraSave?.cancel()
        keepsLayoutFile = true
    }

    private func save() {
        defer { onProjectContentsChange?() }
        guard !keepsLayoutFile, !connection.keepsLayoutFiles else { return }
        do {
            try layoutFile.write(model.savedDocument)
            hasCompleteLayout = true
            savedCamera = model.document.camera
            saved()
        } catch LayoutError.newerVersion {
            keepsLayoutFile = true
            isLayoutNewer = true
            hasCompleteLayout = false
            saved()
            if isActive { notices.notify(.newerLayout) }
        } catch {
            layoutPending = true
            saveFailed = true
            showSaveFailure()
        }
    }

    private func saved() {
        layoutPending = false
        saveFailed = false
        dismissSaveFailure()
    }

    /// Without what Git said of the project, which changes while the notice is there: it would no longer be the same one.
    private var otherLayoutNotSaved: CanvasNotice {
        guard hasProject else { return .otherLayoutNotSaved(NoProject.workspace(workspace.id, home: workspace.folder)) }
        return .otherLayoutNotSaved(Workspace(id: workspace.id, folder: workspace.folder))
    }

    private func dismissSaveFailure() {
        notices.dismiss(isActive ? .layoutNotSaved : otherLayoutNotSaved)
    }

    /// The notice names the project only when it is not the one on the screen. Out of it, the one without a name is of
    /// another project.
    private func showSaveFailure() {
        if isActive { notices.dismiss(otherLayoutNotSaved) }
        notices.notify(isActive ? .layoutNotSaved : otherLayoutNotSaved)
    }
}
