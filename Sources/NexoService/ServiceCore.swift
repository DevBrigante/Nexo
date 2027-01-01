import CNexoPosix
import Dispatch
import Foundation
import NexoHandoff
import NexoProcess
import NexoProtocol

/// Owner of the terminals. Serves any number of windows and goes on with none. With a `TerminalStore`, the terminals left
/// open come back in the next service, with the text they had and a new shell.
///
/// Runs on its own queue, the same one that reads the PTYs: output is handled in the order it arrives.
public actor ServiceCore {
    /// Above this in a window's queue, it is cheaper to send a snapshot when it starts reading again.
    static let outputQueueLimit = 8 << 20

    private let queue: DispatchSerialQueue
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let shell: @Sendable () -> UserShell
    private let opener: ProcessOpener
    private let inspectFolder: FolderInspecting
    private let lookInto: FolderLooking
    private let readWorktrees: WorktreeReading
    private let checkWorktree: WorktreeChecking
    private let findPlace: FolderPlacing
    private let maker: WorktreeMaker
    private let comparer: WorktreeComparer
    private let integrator: WorktreeIntegrator
    private let findConversation: ConversationFinding
    private let lookAtLeft: LeftAgentLooking
    private let lookAtClaude: ClaudeWatching
    /// `nil` without a folder for them, and then no Codex is linked.
    nonisolated let codex: CodexServers?
    /// `nil` in a service that keeps nothing on the disk.
    private let chats: ChatDesk?
    private var areChatsEnding = false
    /// By name. Each one stays for as long as its terminal, or its server.
    private var codexes: [String: CodexLink] = [:]
    private var openedCodexes = 0
    /// The servers that nobody looks after anymore and are being ended.
    private var endingCodexes: Set<String> = []
    /// The same, with the little time that the service has when it leaves.
    private var lastCodexes: Set<String> = []
    private var pendingCodexEnds = 0
    private let codexHomes = FreshReadings<ProcessRun, String?>(queue: DispatchQueue(label: "nexo.codex-home", attributes: .concurrent))
    private let codexReadings = FreshReadings<CodexLink.Look, CodexServers.Found>(
        queue: DispatchQueue(label: "nexo.codex-conversation", attributes: .concurrent)
    )
    /// Talks to the servers about the questions of other agents, one at a time for each.
    private let codexQuestions = DispatchQueue(label: "nexo.codex-question", attributes: .concurrent)
    private let localFiles = LocalFileRequests()
    private let store: TerminalStore?
    private let git: LocalGit
    private let idleTimeout: Duration
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let onFinish: @Sendable () -> Void
    private let power: PowerControl

    private var phase = Phase.pending
    /// How the last session was read, until a window hears about it.
    private var loaded = TerminalStore.Loaded()
    private var terminals: [TerminalID: LiveTerminal] = [:]
    /// The shell exited by itself. When the Mac shuts down it kills the shells before the service, and those terminals must
    /// come back: only after a while are they really closed.
    private var exited: [TerminalID: LiveTerminal] = [:]
    /// Asked to exit, and maybe still alive. Only this process kills those that ignore it, so it cannot exit before them.
    private var terminating: [any TerminalProcess] = []
    /// Out of the area, and what the shell started may still be alive, for as long as it wants. No worktree goes before it.
    private var lingering: [(process: any TerminalProcess, claim: WorktreeClaim?)] = []
    private var windows: [ObjectIdentifier: Window] = [:]
    private var palette: Palette?
    private(set) var polling: Task<Void, Never>?
    private var idleCountdown: Task<Void, Never>?
    /// Shells on their way, whose folder or branch is still being read, and worktrees being made. The window may leave
    /// meanwhile, and they still come.
    private var pendingOpens = 0
    /// Of the worktrees being made or removed, the ones whose window has no answer yet.
    private var pendingChanges = 0
    /// The shells among these. A worktree on its way out waits for the ones that were first, and the others wait for nothing:
    /// they find that it is leaving.
    private var openings: Set<Int> = []
    private var lastOpening = 0
    /// How many times one waited. For the tests, which have to know when.
    private(set) var waitsForOpenings = 0
    /// What the agents ask the person for, and who waits for each answer.
    private let desk: HandoffDesk
    private var waiters: [UUID: (answer: CheckedContinuation<Result<Void, AgentFailure>, Never>, limit: Task<Void, Never>)] = [:]
    private var packageEnd: Task<Void, Never>?
    /// The wires between terminals, and what goes by in them.
    private let wires: WireDesk
    /// The agents that wait for an answer, by the question.
    private var askers: [UUID: [UUID: (answer: CheckedContinuation<Void, Never>, limit: Task<Void, Never>)]] = [:]
    /// The hook of each Claude Code that ended its turn.
    private var listeners: [HandoffAsker: Listener] = [:]
    private var tendingWires: Task<Void, Never>?
    /// The agents that are being looked at.
    private var tended: Set<HandoffAsker> = []
    /// Since when each one has a question and does nothing.
    private var idleSince: [HandoffAsker: ContinuousClock.Instant] = [:]
    /// Since when nothing the shells started is alive and no chat works, with no window.
    private var quietSince: SuspendingClock.Instant?
    /// `ChatDesk.turns`, as last seen with no window.
    private var seenTurns = 0
    /// Some chat worked since the last window left. The service then waits as it does for a shell.
    private var hasChatWorkedAlone = false

    private enum Phase {
        /// The last session is still on the disk, and nothing may be saved over it.
        case pending
        case loaded
        /// The last session is of a newer version, and stays as it is.
        case readOnly
        /// Everything is saved and closed. Nothing else opens.
        case ending
    }

    struct Timing: Sendable {
        /// From the first output to the disk.
        var firstSave = Duration.seconds(10)
        /// Between two saves while the output goes on. With the time it takes to write, at most 30 s are ever lost.
        var saveInterval = Duration.seconds(29)
        var retry = Duration.seconds(10)
        /// How long an `exit` waits for the Mac to be shutting down.
        var exitDelay = Duration.seconds(3)
        /// Programs have 2 s to exit before being killed, and only the service can do that.
        var endLimit = Duration.milliseconds(2500)
        /// Without a window, without programs and without a chat that works, everything is saved and closed after this long.
        var quietLimit = Duration.seconds(30 * 60)
        /// Stops while the Mac sleeps. Only the tests have another one.
        var quietClock: @Sendable () -> SuspendingClock.Instant = { .now }
        var quietCheck = Duration.seconds(60)
        /// How long the list waits for the folders of the terminals without a shell. The window gives the service 5 s in all.
        var listLimit = Duration.seconds(2)
        /// How long what a window saw of a worktree is good to remove it.
        var ticketLimit = Duration.seconds(60)
        /// How long a list of local files is good to create a worktree. The person reads it and chooses.
        var localFilesLimit = Duration.seconds(10 * 60)
        /// How long a removal waits for the shells on their way. macOS may be asking the person about a folder.
        var openingLimit = Duration.seconds(45)
        /// How long an agent waits for the person. Whoever started it gives up on it after 3 minutes, and everything else that
        /// the request needs has to fit in them too.
        var handoffLimit = Duration.seconds(140)
        /// An agent that was here for less than this, and never said a conversation, had none.
        var shortestAgent = AgentTrail.shortest
        var handoffs = HandoffDesk.Limits()
        /// How long an agent waits for the answer of another one in the same call, for the same reason as `handoffLimit`.
        var answerLimit = Duration.seconds(160)
        /// Between two looks at who has a question to get or to answer. With none, nobody looks.
        var wirePause = Duration.seconds(1)
        /// A Claude Code that was interrupted ends its turn without saying so.
        var interruption = Duration.seconds(10)
        /// How long a Claude Code that has just opened may take to say which conversation it is in.
        var arrival = Duration.seconds(10)
        var wires = WireDesk.Limits()
    }

    /// Without a `store`, everything stays in memory.
    ///
    /// `onFinish` is called when the service has to exit: a window asked, it spent `idleTimeout` with no shell and no
    /// window, or half an hour with no program, no chat that works and no window. A terminal on its way counts as one that is open.
    /// `power` has no default, so that no test keeps the real Mac awake without asking for it.
    init(
        shell: @escaping @Sendable () -> UserShell = { .fromAccount() },
        store: TerminalStore? = nil,
        idleTimeout: Duration = .seconds(5),
        timing: Timing = Timing(),
        now: @escaping @Sendable () -> Date = { Date() },
        onFinish: @escaping @Sendable () -> Void = {},
        git: LocalGit = LocalGit(),
        power: any PowerSystem,
        opener: sending @escaping ProcessOpener = PTYProcess.init,
        inspectFolder: @escaping FolderInspecting = FolderInspector.local(),
        lookInto: @escaping FolderLooking = FolderInspector.localLook(),
        readWorktrees: @escaping WorktreeReading = WorktreeReader.local(),
        checkWorktree: @escaping WorktreeChecking = WorktreeReader.localCheck(),
        findPlace: @escaping FolderPlacing = WorktreeReader.localPlace(),
        maker: WorktreeMaker = WorktreeMaker(git: GitCommand()),
        comparer: WorktreeComparer = WorktreeComparer(git: GitCommand()),
        integrator: WorktreeIntegrator? = nil,
        findConversation: @escaping ConversationFinding = ConversationFinder.ofAccount().current(),
        lookAtLeft: @escaping LeftAgentLooking = ConversationFinder.ofAccount().leftAgents(),
        lookAtClaude: @escaping ClaudeWatching = ConversationFinder.ofAccount().claudeMoments(),
        codex: CodexServers? = nil,
        chats: ChatDesk? = nil
    ) {
        queue = DispatchSerialQueue(label: "nexo.core")
        self.shell = shell
        self.store = store
        self.timing = timing
        self.now = now
        self.opener = opener
        self.inspectFolder = inspectFolder
        self.lookInto = lookInto
        self.readWorktrees = readWorktrees
        self.checkWorktree = checkWorktree
        self.findPlace = findPlace
        self.maker = maker
        self.comparer = comparer
        self.integrator = integrator ?? WorktreeIntegrator(git: GitCommand(), maker: maker)
        self.findConversation = findConversation
        self.lookAtLeft = lookAtLeft
        self.lookAtClaude = lookAtClaude
        self.codex = codex
        self.chats = chats
        desk = HandoffDesk(limits: timing.handoffs)
        wires = WireDesk(limits: timing.wires)
        self.git = git
        self.idleTimeout = idleTimeout
        self.onFinish = onFinish
        self.power = PowerControl(system: power)
        power.monitorSource(on: queue) { [weak self] isPluggedIn in
            self?.assumeIsolated { $0.powerSourceChanged(isPluggedIn) }
        }
        // Nothing looks at the chats from time to time when there is no terminal.
        chats?.onTurn { [weak self] in Task { await self?.updatePower() } }
    }

    /// Starts counting idle time. Without this, a service no window ever reaches would stay forever.
    public func start() {
        checkIdle()
        Task { await maker.recover() }
        Task { await chats?.start() }
    }

    // MARK: Windows

    private final class Window {
        let channel: Channel
        let chats: ChatWindow
        var attached: Set<TerminalID> = []
        var versionMismatch = false
        /// It asked for the terminals, and shows what is asked about them.
        var hasList = false
        /// Attached, but without output until their snapshot goes out. One at a time and in this order, so that none waits
        /// forever, no matter how many there are or how much they print.
        var awaitingSnapshot: [TerminalID] = []
        /// The worktree the person may confirm to remove. The next question, the answer to it and the end of the window all
        /// take it away.
        var removal: Removal?
        /// Of these questions. Only the answer to the last one counts.
        var lastInspection = 0
        var branchDeletion: BranchTicket?
        var branchUndo: BranchTicket?
        var branchUndoInFlight: UUID?
        var lastBranchInspection = 0

        struct BranchTicket {
            var ticket: UUID
            var seen: BranchDeletion.Snapshot
            var end: ContinuousClock.Instant
        }
        /// A count can be cancelled independently of the list the person has already chosen from.
        var fileCount: (number: Int, stop: GitCommand.Stop)?

        func cancelFileCount(number: Int? = nil) {
            if let number, fileCount?.number != number { return }
            fileCount?.stop.ask()
            fileCount = nil
        }

        struct Removal {
            let ticket: UUID
            let request: RemovalRequest
            let found: WorktreeRemoval.Found
            let end: ContinuousClock.Instant
        }
        /// The window cancels these when it leaves, unless they are already writing.
        var integrations: [GitCommand.Stop] = []

        init(channel: Channel) {
            self.channel = channel
            chats = ChatWindow(send: { channel.send($0) }, queuedBytes: { channel.queuedBytes })
        }
    }

    /// Serves a window until it closes. An invalid frame ends only this connection.
    public func serve(_ channel: Channel) async {
        // The window tries again, and finds the next service.
        guard phase != .ending else { return channel.close() }
        let key = ObjectIdentifier(channel)
        let window = Window(channel: channel)
        windows[key] = window
        channel.whenDrained { [weak self] in
            Task { await self?.windowProgressed(key) }
        }
        checkIdle()
        pollProcesses()

        while let frame = try? await channel.next() {
            if frame.kind == .control {
                guard let call = try? Message.readCall(frame.body) else { break }
                respond(call, window)
            } else if frame.kind == .input, let (id, bytes) = frame.terminal {
                if !window.versionMismatch, let terminal = terminals[id], terminal.kept == nil, let process = terminal.process {
                    if !Self.isFocusReport(bytes) {
                        terminal.isUntouched = false
                        // What is typed before the prompt waits for it, and the shell is still opening.
                        if terminal.emulator.isKeepingRestored, process.readsKeys() {
                            // The shell may have cleared the screen right before the prompt, with nobody reading it yet.
                            process.drain()
                            terminal.emulator.stopKeepingRestored()
                        }
                    }
                    process.send(bytes)
                    // Whoever presses Return there sees what goes on.
                    if bytes.contains(0x0D) {
                        lookAtPaused { [$0.first.terminal, $0.second.terminal].contains(id) }
                        lookAtPausedGroups(wires.groups(with: id))
                        wires.personActed(in: id)
                        tellWires()
                    }
                }
            } else {
                break
            }
        }

        channel.close()
        // What the chats are doing goes on.
        window.chats.close()
        window.integrations.forEach { $0.ask() }
        window.cancelFileCount()
        localFiles.cancel(channel)
        windows[key] = nil
        if windows.isEmpty {
            seenTurns = chats?.turns ?? 0
            hasChatWorkedAlone = false
        }
        comparer.cancel(connection: key)
        if !hasWindowToAsk { settle(desk.endQuestions(), as: .noWindow) }
        lookAtWindows()
        checkIdle()
    }

    private func respond(_ call: Message.Call, _ window: Window) {
        guard let request = call.request else {
            return send(Result<Done, NexoError>.failure(.unknownRequest), call.n, window)
        }
        if window.versionMismatch {
            switch request {
            case .hello, .shutdownService: break
            default: return send(Result<Done, NexoError>.failure(.versionMismatch), call.n, window)
            }
        }
        if phase == .ending { return send(Result<Done, NexoError>.failure(.serviceUnavailable), call.n, window) }

        switch request {
        case .hello(let version):
            let isOther = version != protocolVersion
            window.versionMismatch = isOther
            // Only a window of another version asks the person about these. One of this version drops them, and nothing is
            // looked at for it.
            if isOther { check(terminals.keys) }
            send(.success(HelloResponse(version: protocolVersion, terminals: inOrder.map {
                HelloResponse.Summary(program: isOther ? programToEnd(in: $0) : $0.state.program, folder: $0.state.folder)
            })), call.n, window)
        case .shutdownService:
            guard let desk = self.chats else { return send(end(saving: true).map { _ in Done() }, call.n, window) }
            Task {
                let isSaved = await desk.save()
                send(isSaved ? end(saving: true).map { _ in Done() } : .failure(.chatNotSaved), call.n, window)
            }
        case .quit(let confirmed, let chats, let saving, let until):
            let confirmed = Confirmed(terminals: Set(confirmed), chats: Set(chats))
            guard saving, let desk = self.chats, busy(besides: confirmed) == nil else {
                return send(quit(confirmed, saving, until), call.n, window)
            }
            // Away from the queue of the terminals, which goes on. All is looked at again after this.
            Task {
                let isSaved = await desk.save()
                // Nobody is left to hear that it did not end.
                guard window.chats.isOpen else { return }
                send(isSaved ? quit(confirmed, saving, until) : .failure(.chatNotSaved), call.n, window)
            }
        case .clock:
            send(.success(clock), call.n, window)
        case .systemExit:
            send(end(saving: true, keepingExited: true), call.n, window)
        case .list, .listKeeping:
            restoreSession(for: request, from: window)
            let opening = startOpening()
            let (folders, answered) = AsyncStream.makeStream(of: Void.self)
            let recovery = Task { await maker.recover() }
            Task {
                // A worktree may be on its way back to where a terminal waits for it.
                _ = await recovery.value
                await startWaitingShells()
                answered.finish()
                didFinishOpening(opening)
            }
            Task {
                let limit = Task {
                    try? await Task.sleep(for: timing.listLimit)
                    answered.finish()
                }
                for await _ in folders {}
                limit.cancel()
                sendList(call.n, window, stranded: await recovery.value)
            }
        case .appearance(let updated):
            send(apply(updated), call.n, window)
        case .inspect(let folder):
            // Reading the branch may take its time, and what the person types meanwhile must go on.
            Task { send(await inspect(folder), call.n, window) }
        case .open(let id, let project, let folder, let expectedBranch, let worktree, let grid, let palette):
            let opening = startOpening()
            Task {
                let answer = await open(id, project, folder, expecting: expectedBranch, worktree, grid, palette)
                send(answer, call.n, window)
                didFinishOpening(opening)
            }
        case .attach(let id):
            guard let terminal = terminals[id], terminal.kept == nil else {
                return send(Result<TerminalState, NexoError>.failure(.unknownTerminal), call.n, window)
            }
            send(.success(terminal.state), call.n, window)
            window.attached.insert(id)
            sendSnapshots(of: [id], window)
        case .detach(let id):
            window.attached.remove(id)
            window.awaitingSnapshot.removeAll { $0 == id }
            send(.success(Done()), call.n, window)
        case .resize(let id, let grid):
            send(resize(id, grid), call.n, window)
        case .close(let id, let evenIfRunning):
            send(close(id, evenIfRunning), call.n, window)
        case .inspectFolder(let folder, let check):
            Task { send(.success(await inspectFolder(folder, check)), call.n, window) }
        case .worktrees(let folder):
            Task {
                // One that is done by the end of the reading is not one that stopped halfway.
                let before = maker.folders
                let report = await readWorktrees(folder)
                await maker.rememberInitialBranch(of: folder, from: report)
                send(.success(report.marking(before.union(maker.folders))), call.n, window)
            }
        case .branches(let folder):
            Task { send(.success(await maker.branches(of: folder)), call.n, window) }
        case .branchOverview(let project):
            Task {
                let report = await maker.branchOverview(project).map(BranchOverviewReport.available) ?? .unavailable
                send(.success(report), call.n, window)
            }
        case .inspectBranchChange(let plan):
            Task { send(.success(await maker.changeBranch(plan, writing: false, runningPrograms: whereProgramsRun)), call.n, window) }
        case .changeBranch(let plan, let allowRunningProgram):
            startChange()
            Task {
                let outcome = await maker.changeBranch(
                    plan, writing: true, allowRunningProgram: allowRunningProgram, runningPrograms: whereProgramsRun
                )
                send(.success(outcome), call.n, window)
                didFinishChange()
            }
        case .inspectBranchDeletion(let request):
            window.branchDeletion = nil
            window.lastBranchInspection += 1
            let number = window.lastBranchInspection
            Task {
                let report = await maker.inspectBranchDeletion(request)
                let outcome: BranchDeletionReport
                switch report {
                case .failure(let problem): outcome = .problem(problem)
                case .success(let (seen, commits)):
                    let ticket = UUID()
                    if number == window.lastBranchInspection {
                        window.branchDeletion = Window.BranchTicket(ticket: ticket, seen: seen, end: .now + timing.ticketLimit)
                    }
                    outcome = .ready(BranchDeletionPreview(
                        ticket: ticket, branch: request.branch, commit: seen.commit, integratedIn: seen.integratedIn,
                        exclusiveCount: seen.exclusive.count, commits: commits
                    ))
                }
                send(.success(outcome), call.n, window)
            }
        case .deleteBranch(let ticket, let allowUnintegrated):
            guard let seen = takeBranchDeletion(ticket, window) else {
                return send(.success(BranchDeletionOutcome.problem(.reviewExpired)), call.n, window)
            }
            startChange()
            Task {
                let result = await maker.deleteBranch(seen, allowUnintegrated: allowUnintegrated)
                send(.success(branchDeletionOutcome(result, window)), call.n, window)
                didFinishChange()
            }
        case .undoBranchDeletion(let ticket):
            guard let undo = window.branchUndo, undo.ticket == ticket, .now < undo.end else {
                return send(.success(BranchChangeOutcome.problem(.reviewExpired)), call.n, window)
            }
            guard window.branchUndoInFlight == nil else {
                return send(.success(BranchChangeOutcome.problem(.git(.gitBusy))), call.n, window)
            }
            window.branchUndoInFlight = ticket
            startChange()
            Task {
                let outcome = await maker.undoBranchDeletion(undo.seen)
                window.branchUndoInFlight = nil
                if window.branchUndo?.ticket == ticket {
                    switch outcome {
                    case .changed, .changedWithoutSettings, .problem(.unconfirmed): window.branchUndo = nil
                    default: break
                    }
                }
                send(.success(outcome), call.n, window)
                didFinishChange()
            }
        case .removeWorktreeAndBranch(let removal, let deletion):
            guard let seen = takeBranchDeletion(deletion, window) else {
                return send(.success(WorktreeBranchRemoval(removal: .expired, deletion: .problem(.reviewExpired))), call.n, window)
            }
            removeWorktree(removal, deleting: seen, call.n, window)
        case .checkWorktree(let plan):
            Task { send(.success(await maker.check(plan)), call.n, window) }
        case .createWorktree(let plan):
            startChange()
            Task {
                let outcome = await maker.create(plan)
                send(.success(outcome), call.n, window)
                didFinishChange()
            }
        case .compareWorktree(let request):
            let n = call.n, channel = window.channel
            comparer.startCompare(request, for: ObjectIdentifier(channel)) { report in
                if let frame = Self.encodeCompareFrame(report, n: n) { channel.send(frame) }
            }
        case .worktreeDiffSummary(let request):
            let n = call.n, channel = window.channel
            comparer.startSummary(request, for: ObjectIdentifier(channel)) { report in
                if let frame = try? Message.encode(Result<WorktreeDiffSummaryReport, NexoError>.success(report), n: n) {
                    channel.send(frame)
                }
            }
        case .countLocalFiles(let project, let branch):
            // Even during a list: the form counts again when the person leaves the list, and may be heard before its cancellation.
            window.cancelFileCount()
            let stop = GitCommand.Stop()
            window.fileCount = (call.n, stop)
            Task {
                let result = await maker.countLocalFiles(project: project, branch: branch, stop: stop)
                guard window.fileCount?.stop === stop else {
                    return send(.success(LocalFileCountReport.git(.interrupted)), call.n, window)
                }
                window.fileCount = nil
                send(.success(result), call.n, window)
            }
        case .inspectLocalFiles(let plan):
            window.cancelFileCount()
            guard let stop = localFiles.start(window.channel, number: call.n) else {
                return send(.success(LocalFilesReport.git(.gitBusy)), call.n, window)
            }
            Task {
                let answer = await maker.inspectLocalFiles(plan, call.n, stop)
                guard localFiles.finish(window.channel, stop, answer.survey, lifetime: timing.localFilesLimit) else {
                    return send(.success(LocalFilesReport.git(.interrupted)), call.n, window)
                }
                if let frame = answer.frame { window.channel.send(frame) }
                if answer.survey != nil {
                    Task { [weak self, weak channel = window.channel, lifetime = timing.localFilesLimit] in
                        try? await Task.sleep(for: lifetime)
                        if let channel { await self?.expireLocalFiles(channel, stop) }
                    }
                }
            }
        case .cancelLocalFiles(let number):
            window.cancelFileCount(number: number)
            localFiles.cancel(window.channel, number: number)
            send(.success(Done()), call.n, window)
        case .createWorktreeWithFiles(let plan, let ticket, let ids):
            guard let survey = localFiles.take(window.channel, ticket: ticket) else {
                return send(.success(LocalFilesOutcome.refused(.reviewRequired)), call.n, window)
            }
            startChange()
            Task {
                let result = await maker.createWithFiles(plan, survey, ids)
                send(.success(result), call.n, window)
                didFinishChange()
            }
        case .inspectRemoval(let folder, let claim, let projects):
            let request = RemovalRequest(folder: folder, claim: claim, projects: projects), number = startInspection(window)
            Task {
                let look = await maker.inspect(folder, claim, occupation(for: request))
                send(.success(report(look, request, number, window)), call.n, window)
            }
        case .startIntegration(let plan):
            answerIntegration(call.n, window) { [integrator, busy = whereBusy] stop in
                await integrator.integrate(plan, stop: stop, busyFolders: busy)
            }
        case .readConflict(let query):
            answerIntegration(call.n, window) { [integrator] stop in await integrator.readConflict(query, stop: stop) }
        case .finishIntegration(let resolved):
            answerIntegration(call.n, window) { [integrator, busy = whereBusy] stop in
                await integrator.integrate(resolved.plan, choosing: resolved.choices, stop: stop, busyFolders: busy)
            }
        case .removeWorktree(let ticket):
            removeWorktree(ticket, deleting: nil, call.n, window)
        case .dismissStranded(let id):
            startChange()
            Task {
                let isOver = await maker.dismiss(id)
                send(isOver ? .success(Done()) : Result<Done, NexoError>.failure(.storageFailed), call.n, window)
                didFinishChange()
            }
        case .reopen(let id, let folder, let isChosen):
            let opening = startOpening()
            Task {
                let answer = await reopen(id, folder, isChosen)
                send(answer, call.n, window)
                didFinishOpening(opening)
            }
        case .answerHandoff(let id, let allow):
            send(answerHandoff(id, allow), call.n, window)
        case .connectWire(let wire):
            send(.success(connect(wire)), call.n, window)
        case .disconnectWire(let id):
            let cut = wires.disconnect(id)
            tellWires()
            send(.success(cut), call.n, window)
        case .cancelQuestion(let id):
            let isCanceled = wires.cancel(id)
            tellWires()
            send(isCanceled ? .success(Done()) : Result<Done, NexoError>.failure(.tooLate), call.n, window)
        case .continueWire(let id):
            lookAtPaused { $0.id == id }
            let isThere = wires.goOn(id)
            tellWires()
            send(isThere ? .success(Done()) : Result<Done, NexoError>.failure(.tooLate), call.n, window)
        case .formGroup(let group):
            send(.success(form(group)), call.n, window)
        case .joinGroup(let id, let member):
            send(.success(join(id, member)), call.n, window)
        case .leaveGroup(let id, let terminal):
            let leaving = wires.leave(id, terminal, on: now())
            tellWires()
            send(.success(leaving), call.n, window)
        case .dissolveGroup(let id):
            let cut = wires.dissolve(id, on: now())
            tellWires()
            send(.success(cut), call.n, window)
        case .continueGroup(let id):
            lookAtPausedGroups([wires.group(id)].compactMap(\.self))
            let isThere = wires.goOn(group: id)
            tellWires()
            send(isThere ? .success(Done()) : Result<Done, NexoError>.failure(.tooLate), call.n, window)
        case .eraseGroup(let id):
            wires.erase(id)
            tellWires()
            send(.success(Done()), call.n, window)
        case .chat(let request):
            guard let chats else { return window.chats.answer(.refused(.serviceUnavailable), call.n) }
            // Away from the queue of the terminals: a chat waits for the disk and for its CLI.
            Task { [window = window.chats] in await chats.respond(request, call.n, window) }
        }
    }

    /// Before anything is waited for, so that a removal never misses it.
    private func startOpening() -> Int {
        pendingOpens += 1
        lastOpening += 1
        openings.insert(lastOpening)
        return lastOpening
    }

    /// The window may leave, and the service stays until this is done.
    private func startChange() {
        pendingOpens += 1
        pendingChanges += 1
    }

    private func didFinishChange() {
        pendingChanges -= 1
        didFinishOpening()
    }

    private var whereBusy: @Sendable () -> [String] { { [weak self] in self?.busyPrograms().map(\.folder) ?? [] } }

    private var whereProgramsRun: @Sendable () -> [BranchCheckout.RunningProgram] {
        { [weak self] in self?.busyPrograms() ?? [] }
    }

    /// As with a worktree being made, the service stays until this is done. The window that leaves asks it to stop.
    private func answerIntegration<Value: Encodable & Sendable>(
        _ n: Int, _ window: Window, _ work: @escaping @Sendable (GitCommand.Stop) async -> Value
    ) {
        pendingOpens += 1
        let stop = GitCommand.Stop()
        window.integrations.append(stop)
        Task {
            let frame = await Self.frame(n) { await work(stop) }
            window.integrations.removeAll { $0 === stop }
            if let frame { window.channel.send(frame) }
            didFinishOpening()
        }
    }

    /// Away from the terminals: what is in a file takes a while to write in a frame.
    private nonisolated static func frame<Value: Encodable & Sendable>(_ n: Int, _ work: @Sendable () async -> Value) async -> Frame? {
        try? Message.encode(Result<Value, NexoError>.success(await work()), n: n)
    }

    private func expireLocalFiles(_ channel: Channel, _ stop: GitCommand.Stop) {
        localFiles.expire(channel, stop)
    }

    /// The last window may have left during the wait. Half an hour with nothing running starts now.
    private func didFinishOpening(_ opening: Int? = nil) {
        if let opening { openings.remove(opening) }
        pendingOpens -= 1
        quietSince = nil
        checkIdle()
        pollProcesses()
    }

    private func sendList(_ n: Int, _ window: Window, stranded: [StrandedFolder]) {
        // Everything may have been saved and closed meanwhile, and an empty list would say that the terminals are gone.
        guard phase != .ending else { return send(Result<Session, NexoError>.failure(.serviceUnavailable), n, window) }
        check(terminals.keys)
        send(.success(Session(
            terminals: inOrder.map(\.state), previous: loaded.previous, lost: loaded.lost, stranded: stranded.map(Self.shown)
        )), n, window)
        // Of terminals that are still not here, every window hears: it must not take their places away.
        if phase != .readOnly, !loaded.isUnread { loaded = TerminalStore.Loaded() }
        if storageFailing { send(.storage(saved: false), window) }
        if hasTextToRemove { send(.textRemoval(done: false), window) }
        window.hasList = true
        for question in desk.questions { send(.handoffAsked(question), window) }
        lookAtWindows()
        for wire in wires.wires { send(.wire(wire), window) }
        for question in wires.questions { send(.wireQuestion(question), window) }
        for group in wires.groups { send(.group(group), window) }
        // Also the ones that are over, for as long as there is something to read.
        for group in wires.endedGroups { send(.groupEnded(group), window) }
        for id in wires.groups.map(\.id) + wires.endedGroups.map(\.id) {
            for question in wires.questions(ofGroup: id) { send(.groupQuestion(question), window) }
        }
    }

    private func send(_ result: Result<some Encodable, NexoError>, _ n: Int, _ window: Window) {
        guard let frame = try? Message.encode(result, n: n) else { return }
        window.channel.send(frame)
    }

    /// Encodes a comparison response off the terminal actor, ensuring it never exceeds the wire frame limit.
    private nonisolated static func encodeCompareFrame(_ report: WorktreeCompareReport, n: Int) -> Frame? {
        if let frame = try? Message.encode(Result<WorktreeCompareReport, NexoError>.success(report), n: n),
           frame.body.count <= Frame.serviceToWindowLimit {
            return frame
        }
        return try? Message.encode(Result<WorktreeCompareReport, NexoError>.success(.problem(.failed)), n: n)
    }

    private func send(_ event: Event, _ window: Window) {
        if let frame = try? Message.encode(event) { window.channel.send(frame) }
    }

    /// Also to the windows that do not show the terminal: they say which projects have something running.
    private func notify(_ event: Event) {
        for window in windows.values where !window.versionMismatch { send(event, window) }
    }

    /// Those already waiting keep their place. One that ended may still have had output in the queue, but has no snapshot,
    /// and the others would wait behind it forever.
    private func sendSnapshots(of ids: Set<TerminalID>, _ window: Window) {
        window.awaitingSnapshot += ids.intersection(window.attached).subtracting(window.awaitingSnapshot)
        sendNextSnapshot(window)
    }

    private func sendNextSnapshot(_ window: Window) {
        guard let id = window.awaitingSnapshot.first, let terminal = terminals[id], window.channel.canTakeSnapshot
        else { return }
        window.awaitingSnapshot.removeFirst()
        window.channel.send(Frame(kind: .snapshot, terminal: id, bytes: terminal.emulator.snapshot()))
    }

    private func windowProgressed(_ key: ObjectIdentifier) {
        if let window = windows[key] { sendNextSnapshot(window) }
    }

    // MARK: Terminals

    private final class LiveTerminal {
        let order: Int
        /// `nil` when the terminal only shows its text.
        var process: (any TerminalProcess)?
        private(set) var emulator: TerminalEmulator!
        var state: TerminalState
        var origin: TerminalStore.Origin?
        /// `nil` in one that has the colors of the theme.
        let ownPalette: Palette?
        /// While set aside, even an exit from the shell must not discard the saved session.
        var kept: TerminalStore.Entry?
        var needsText = false
        var entry: TerminalStore.Entry {
            kept ?? TerminalStore.Entry(
                id: state.id, project: state.project, folder: state.folder, grid: state.grid, origin: origin, palette: ownPalette
            )
        }
        var checkScheduled = false
        /// There was more output while the check waited.
        var needsAnotherCheck = false
        /// The shell is over the text of the last one, and nobody has typed in it.
        var isUntouched = false
        /// The folder whose branch is being read now.
        var readingBranchOf: String?
        /// Counts these readings. The person may leave a folder and come back before the first one ends.
        var branchReading = 0
        /// The one of the last `refresh`.
        var agentInFront: SeenAgent?
        /// The agents that were in front, for as long as this service lives.
        var trail = AgentTrail()
        /// Of the one in front now.
        var isFindingConversation = false
        /// The last one that came with the output, until someone looks at it.
        var newTitle: String?
        /// The person was already told that Codex could go on with the work here.
        var hasOfferedCodex = false

        /// Goes up with the output. The text on the disk is the one of `savedRevision`.
        var textRevision = 0
        var savedRevision = 0
        var lastSave: ContinuousClock.Instant?
        var textSave: Task<Void, Never>?
        var saveFailed = false

        /// `palette` is the one of the theme.
        init(order: Int, state: TerminalState, origin: TerminalStore.Origin?, ownPalette: Palette?, palette: Palette?) {
            self.order = order
            self.state = state
            self.origin = origin
            self.ownPalette = ownPalette
            resetEmulator(palette)
        }

        func resetEmulator(_ palette: Palette?) {
            emulator = TerminalEmulator(grid: state.grid, palette: ownPalette ?? palette) { [weak self] in self?.process?.send($0) }
            emulator.onTitle = { [weak self] in self?.newTitle = $0 }
        }

        /// The branch belongs to the folder before, and so does the one still being read, even with no window to ask for
        /// another. The one of the new folder comes with its reading.
        func move(to folder: String) {
            state.folder = folder
            state.branch = nil
            readingBranchOf = nil
            branchReading += 1
        }

        /// Reads the folder and the program again. True if something changed.
        func refresh() -> Bool {
            guard let process else { return false }
            let before = state
            let look = process.look()
            agentInFront = look.agent
            switch look.foreground {
            case .shell:
                // A hidden shell has no frame. Its warning also has to account for background jobs.
                if kept != nil, case .program(let name, _) = process.background() {
                    state.program = name ?? ""
                } else {
                    state.program = nil
                }
                state.agent = nil
            case .program(let name, let agent):
                state.program = name ?? ""
                state.agent = agent
            }
            if let folder = process.currentFolder(), folder != state.folder { move(to: folder) }
            state.hidesInput = process.hidesInput()
            return state != before
        }
    }

    private var nextOrder = 0
    private var inOrder: [LiveTerminal] { terminals.values.sorted { $0.order < $1.order } }

    private func add(_ entry: TerminalStore.Entry) -> LiveTerminal {
        nextOrder += 1
        let state = TerminalState(
            id: entry.id, project: entry.project, pid: 0, folder: entry.folder, branch: nil,
            shell: CleanName.clean(shell().name), agent: nil, program: nil, grid: entry.grid, situation: .shellFailed
        )
        return LiveTerminal(order: nextOrder, state: state, origin: entry.origin, ownPalette: entry.palette, palette: palette)
    }

    /// Starting a shell waits for its folder, and a stuck disk would hold every terminal with it. So this comes first.
    /// A worktree on its way to the Trash is as good as gone.
    private func isPresent(_ folder: String) async -> Bool { await presence(of: folder) != nil }

    /// `nil` when it is not there. A shell only starts after `isStillFree`, with nothing to wait for in between.
    private func presence(of folder: String) async -> WorktreeMaker.FreePlace? {
        guard let place = await maker.freePlace(of: folder), await !maker.isUnfinished(folder),
              case .ready = await inspectFolder(folder, .presence) else { return nil }
        return place
    }

    /// What is in the folder of a terminal that was opened in a worktree.
    private enum Occupant {
        /// That worktree, or the terminal does not depend on one.
        case same
        /// Something else, or nobody can tell.
        case other
        /// macOS does not let Nexo in, which the window explains in its own way.
        case denied
    }

    /// Only after `isPresent`.
    private func occupant(of folder: String, _ origin: TerminalStore.Origin?) async -> Occupant {
        // A shell that went somewhere else has nothing to do with the worktree anymore.
        guard let origin, await findPlace(folder, origin.folder) != nil else { return .same }
        if await isStill(origin) { return .same }
        // macOS may be asking the person, who needs more time than a disk.
        switch await lookInto(origin.folder) {
        case .denied: return .denied
        case .ready: return await isStill(origin) ? .same : .other
        case .missing, .volumeMissing, .notResponding: return .other
        }
    }

    /// What the terminal waits for after its folder `old` went to `new`.
    private func moved(_ origin: TerminalStore.Origin?, from old: String, to new: String) async -> TerminalStore.Origin? {
        guard let origin, old != new, let rest = await findPlace(old, origin.folder),
              await findPlace(new, origin.folder) == nil else { return origin }
        return origin.moved(rest, to: new)
    }

    private func isStill(_ origin: TerminalStore.Origin) async -> Bool {
        let claim = origin.claim
        // Every repository has a main one, and only the project tells which repository, while it is there.
        if claim.identity == Worktree.mainIdentity, await isPresent(claim.project) {
            return await checkWorktree(origin.folder, claim)
        }
        // No other worktree has the identity of a linked one, so it does not take the project, which may have moved.
        return await checkWorktree(origin.folder, WorktreeClaim(project: origin.folder, identity: claim.identity))
    }

    private func inspect(_ folder: String) async -> Result<FolderInfo, NexoError> {
        guard await isPresent(folder) else { return .failure(.invalidFolder) }
        guard case .branch(let branch) = await git.look(at: folder) else { return .success(FolderInfo(branch: nil)) }
        return .success(FolderInfo(branch: branch, usesGit: branch != nil))
    }

    private func open(
        _ id: TerminalID, _ project: UUID, _ folder: String, expecting branch: String?, _ worktree: WorktreeClaim?,
        _ grid: Grid, _ palette: Palette?
    ) async -> Result<TerminalState, NexoError> {
        restoreSession()
        if let existing = terminals[id] { return .success(existing.state) }
        guard grid.isValid else { return .failure(.invalidGrid) }
        guard palette?.isValid != false else { return .failure(.invalidPalette) }
        guard let place = await presence(of: folder) else { return .failure(.invalidFolder) }
        // Another repository may have come to the place of the worktree, on a branch with the same name.
        var isSame = true
        if let worktree { isSame = await checkWorktree(folder, worktree) }
        let current = branch == nil ? nil : await git.head(of: folder)
        // Everything may have been saved and closed meanwhile, and nobody would be left to end the shell.
        guard phase != .ending else { return .failure(.serviceUnavailable) }
        // The same id may have opened meanwhile, and then there is nothing left to check.
        if let existing = terminals[id] { return .success(existing.state) }
        guard isSame, current == branch else { return .failure(.destinationChanged) }
        guard maker.isStillFree(place) else { return .failure(.invalidFolder) }
        // Without its identity, nothing would tell it from the next one in the same folder.
        let origin = worktree.flatMap { $0.identity == nil ? nil : TerminalStore.Origin(folder: folder, claim: $0) }
        return open(TerminalStore.Entry(id: id, project: project, folder: folder, grid: grid, origin: origin, palette: palette))
    }

    private func open(_ entry: TerminalStore.Entry) -> Result<TerminalState, NexoError> {
        if terminals.count + exited.count >= TerminalStore.maxTerminals { forgetExited(Array(exited.keys)) }
        guard terminals.count < TerminalStore.maxTerminals else { return .failure(.shellFailedToOpen) }

        let id = entry.id, terminal = add(entry)
        do {
            try run(shell(), in: terminal)
        } catch {
            return .failure(error)
        }
        // One with this id may have just exited. Both would write to the same text, and that one is over.
        forgetExited([id])
        terminals[id] = terminal
        // The previous copy of the list brings back only what has a text, so there is always one, even if empty.
        saveText(terminal)
        saveList()
        readBranch(terminal)
        return .success(terminal.state)
    }

    /// `prepare` runs with the shell already there and before anything it prints.
    private func run(_ shell: UserShell, in terminal: LiveTerminal, prepare: () -> Void = {}) throws(NexoError) {
        let id = terminal.state.id
        let process = try opener(shell, terminal.state.folder, terminal.state.grid, queue)
        terminal.process = process
        terminal.state.pid = process.pid
        terminal.state.shell = CleanName.clean(shell.name)
        terminal.state.situation = .live
        prepare()
        process.monitor(
            onOutput: { bytes in self.assumeIsolated { $0.didOutput(bytes, from: id) } },
            onFinish: { self.assumeIsolated { $0.shellExited(id) } }
        )
    }

    // MARK: Terminals of the last session

    /// Only when the first window asks for the terminals. By then the theme has arrived, and a shell that asks for the
    /// colors gets them. The shells come with `startWaitingShells`.
    private func restoreSession(for request: Request? = nil, from window: Window? = nil) {
        guard phase == .pending || request != nil else { return }
        loadSession()
        // One window may hide a terminal without taking it away from another window using it.
        let inUse = Set(windows.values.filter { $0 !== window }.flatMap(\.attached))
        for terminal in terminals.values {
            let state = terminal.state
            if case .listKeeping(let projects, let ids)? = request, !inUse.contains(state.id),
               projects.contains(state.project) || ids[state.project]?.contains(state.id) == true {
                terminal.kept = terminal.entry
                terminal.textSave?.cancel()
                terminal.textSave = nil
                endHandoffs(as: .noWindow) { $0.terminal == state.id }
            } else {
                if terminal.kept != nil {
                    terminal.kept = nil
                    scheduleSave(terminal)
                }
                if terminal.needsText {
                    showAlone(store?.text(state.id), in: terminal)
                    terminal.needsText = false
                }
            }
        }
    }

    private func loadSession() {
        guard phase == .pending else { return }
        phase = .loaded
        guard let store else { return }
        loaded = store.load()
        guard loaded.previous != .newerVersion else {
            phase = .readOnly
            return
        }
        if loaded.hasTextToRemove {
            hasTextToRemove = true
            retryRemovals()
        }
        for entry in loaded.entries {
            let terminal = add(entry)
            terminals[entry.id] = terminal
            terminal.needsText = true
            // Until its folder answers.
            terminal.state.situation = .folderMissing
        }
        saveList()
    }

    /// What a terminal waits for: its folder and, there, the worktree it is of.
    private struct Place: Hashable {
        var folder: String
        var origin: TerminalStore.Origin?
    }

    /// `nil` without the folder.
    private func occupant(of place: Place) async -> (Occupant, WorktreeMaker.FreePlace)? {
        guard let free = await presence(of: place.folder) else { return nil }
        return (await occupant(of: place.folder, place.origin), free)
    }

    /// The text stays alone, and the window hears why.
    private func leaveWithoutShell(_ terminal: LiveTerminal, _ situation: Situation) {
        guard terminal.state.situation != situation else { return }
        terminal.state.situation = situation
        notify(.changed(terminal.state))
    }

    /// Those that wait for their folder, which may be back. A stuck disk holds only the terminals that are in it, and one
    /// that answers late still gets its shells.
    private func startWaitingShells() async {
        let waiting = inOrder.filter { $0.kept == nil && $0.state.situation == .folderMissing }
        await withTaskGroup(of: (Place, (Occupant, WorktreeMaker.FreePlace)?).self) { group in
            for place in Set(waiting.map { Place(folder: $0.state.folder, origin: $0.origin) }) {
                group.addTask { (place, await self.occupant(of: place)) }
            }
            for await (place, found) in group where phase != .ending {
                guard let (occupant, free) = found, occupant != .other, maker.isStillFree(free) else { continue }
                // Meanwhile one may have been closed, or got its shell in another way.
                for terminal in inOrder where terminal.kept == nil && terminal.state.situation == .folderMissing
                    && terminal.state.folder == place.folder && terminal.origin == place.origin {
                    if occupant == .same { startShell(terminal) } else { leaveWithoutShell(terminal, .shellFailed) }
                }
            }
        }
    }

    /// The text of a shell that ended, with no other below it.
    private func showAlone(_ text: Data?, in terminal: LiveTerminal) {
        if let text { _ = terminal.emulator.showPrevious(text) }
        _ = terminal.emulator.feed(Self.hideCursor)
    }

    /// Below the text of the shell that ended. Without a shell, the text stays alone: no other folder takes the place of its
    /// own. Only after `isPresent`, and with the `same` occupant unless the person chose the folder.
    ///
    /// `place` is where the terminal goes to. Its worktree changes only with a shell, and then the folder does not go alone:
    /// out of the worktree, nothing would be checked anymore.
    private func startShell(_ terminal: LiveTerminal, at place: Place? = nil) {
        let id = terminal.state.id, before = terminal.state, origin = terminal.origin
        if let place {
            if place.folder != before.folder { terminal.move(to: place.folder) }
            terminal.origin = place.origin
        }
        do {
            try run(shell(), in: terminal) {
                let mark = terminal.emulator.feed(Self.showCursor) + terminal.emulator.markRestored(at: time())
                send(output: mark, of: id)
                textChanged(terminal)
            }
            terminal.isUntouched = true
        } catch {
            if terminal.origin != origin, terminal.state.folder != before.folder {
                terminal.state = before
            } else {
                terminal.state.situation = .shellFailed
            }
            terminal.origin = origin
        }
        if terminal.state != before { notify(.changed(terminal.state)) }
    }

    /// With an `exit`, the person closed the terminal. A shell that exits before anyone types did not stay open, as when its
    /// configuration fails, and must not take the last session away. Nothing it left on, as the alternate screen or the
    /// mouse, goes to the next shell.
    private func shellExited(_ id: TerminalID) {
        guard let terminal = terminals[id] else { return }
        guard terminal.isUntouched || terminal.kept != nil else { return remove(id, terminating: false) }
        linger(terminal)
        endHandoffs(as: .unavailable) { $0.terminal == id }
        endListeners { $0.terminal == id }
        // The terminal itself is still there, and so is its place in a group.
        wires.revoke(on: now()) { $0.who.terminal == id }
        wires.see(id, WireDesk.Sight(), on: now())
        endWires(as: .terminalClosed) { $0.terminal == id }
        terminal.isUntouched = false
        terminal.process = nil
        terminal.state.pid = 0
        terminal.state.program = nil
        terminal.state.agent = nil
        terminal.state.wireRole = .noAgent
        terminal.state.hidesInput = false
        terminal.state.situation = terminal.kept == nil ? .shellFailed : .folderMissing
        let text = terminal.emulator.savedText(limit: TerminalStore.textLimit)
        terminal.resetEmulator(palette)
        showAlone(text, in: terminal)
        updatePower()
        notify(.changed(terminal.state))
        for window in windows.values { sendSnapshots(of: [id], window) }
        checkIdle()
    }

    /// The window sends these by itself when the keyboard comes or goes, if the program asked for them.
    private static func isFocusReport(_ input: Data) -> Bool {
        input.elementsEqual("\u{1B}[I".utf8) || input.elementsEqual("\u{1B}[O".utf8)
    }

    private static let hideCursor = Data("\u{1B}[?25l".utf8)
    private static let showCursor = Data("\u{1B}[?25h".utf8)

    /// "09:18"
    private func time() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // The service may live through a trip.
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: now())
    }

    /// Without `isChosen`, the shell only opens where the worktree is, also in another folder: the person may have shown only
    /// where the one of the project is.
    private func reopen(_ id: TerminalID, _ folder: String, _ isChosen: Bool) async -> Result<TerminalState, NexoError> {
        guard let known = terminals[id], known.kept == nil else { return .failure(.unknownTerminal) }
        // The panel of macOS may leave a slash at the end.
        let folder = FolderPlace.normal(folder), before = known.state.folder, previous = known.origin
        guard let place = await presence(of: folder) else { return .failure(.invalidFolder) }
        let origin = await moved(previous, from: before, to: folder)
        let occupant = await self.occupant(of: folder, origin)
        guard phase != .ending else { return .failure(.serviceUnavailable) }
        guard let terminal = terminals[id], terminal.kept == nil else { return .failure(.unknownTerminal) }
        guard terminal.process == nil else { return .success(terminal.state) }
        // Another request took it somewhere else meanwhile, and what was found is not of that place.
        guard terminal.state.folder == before, terminal.origin == previous else { return .failure(.shellFailedToOpen) }
        guard maker.isStillFree(place) else { return .failure(.invalidFolder) }
        switch occupant {
        case .same: startShell(terminal, at: Place(folder: folder, origin: origin))
        // From here on the terminal is of the folder the person chose, whatever that is.
        case .other where isChosen: startShell(terminal, at: Place(folder: folder, origin: nil))
        // As without the folder: it waits for the worktree to be back. In another one, it stays as it was.
        case .other:
            if folder == before { leaveWithoutShell(terminal, .folderMissing) }
            return .failure(.invalidFolder)
        // Not even the person can open a shell there.
        case .denied:
            if folder == before { leaveWithoutShell(terminal, .shellFailed) }
            return .failure(.shellFailedToOpen)
        }
        readBranch(terminal)
        saveList()
        return terminal.process == nil ? .failure(.shellFailedToOpen) : .success(terminal.state)
    }

    private func takeBranchDeletion(_ ticket: UUID, _ window: Window) -> BranchDeletion.Snapshot? {
        guard let confirmed = window.branchDeletion, confirmed.ticket == ticket, .now < confirmed.end else { return nil }
        window.branchDeletion = nil
        return confirmed.seen
    }

    private func branchDeletionOutcome(_ result: BranchDeletion.Result, _ window: Window) -> BranchDeletionOutcome {
        switch result {
        case .problem(let problem): return .problem(problem)
        case .deleted(let seen):
            let ticket = UUID()
            window.branchUndo = Window.BranchTicket(ticket: ticket, seen: seen, end: .now + timing.ticketLimit)
            return .deleted(branch: seen.request.branch, undo: ticket)
        }
    }

    private func removeWorktree(_ ticket: UUID, deleting branch: BranchDeletion.Snapshot?, _ n: Int, _ window: Window) {
        let confirmed = window.removal, number = startInspection(window)
        guard let confirmed, confirmed.ticket == ticket, ContinuousClock.now < confirmed.end else {
            if branch == nil { send(.success(RemovalOutcome.expired), n, window) }
            else { send(.success(WorktreeBranchRemoval(removal: .expired, deletion: .problem(.reviewExpired))), n, window) }
            return
        }
        startChange()
        Task {
            let request = confirmed.request, place = ChatGauge.Place(worktree: request.claim.identity, folder: request.folder)
            // The CLI of a chat with nothing to do is still in the folder.
            let isFree = await chats?.startLeaving(place) { [maker] in await maker.isInside($0, place.folder) != false } ?? true
            defer { chats?.endLeaving(place) }
            let removal = await maker.remove(
                confirmed.found, request.folder, request.claim, occupation(for: request, isFree: isFree), deleting: branch
            )
            let outcome: RemovalOutcome
            var deletion: BranchDeletionOutcome?
            switch removal {
            case .ended(.stranded(let folder)): outcome = .stranded(Self.shown(folder))
            case .ended(let result): outcome = result
            case .changed(let look): outcome = .changed(report(look, request, number, window))
            case .withBranch(let result, let deleted):
                outcome = result
                deletion = branchDeletionOutcome(deleted, window)
            }
            if branch == nil { send(.success(outcome), n, window) }
            else { send(.success(WorktreeBranchRemoval(removal: outcome, deletion: deletion)), n, window) }
            didFinishChange()
        }
    }

    // MARK: Worktrees on their way out

    private struct RemovalRequest {
        let folder: String
        let claim: WorktreeClaim
        let projects: [String]
    }

    private func startInspection(_ window: Window) -> Int {
        window.removal = nil
        window.lastInspection += 1
        return window.lastInspection
    }

    /// What the window gets to see. A clean one is also good to remove, once and for a while, unless there was another
    /// question meanwhile.
    private func report(
        _ look: WorktreeRemoval.Look, _ request: RemovalRequest, _ number: Int, _ window: Window
    ) -> RemovalReport {
        switch look {
        case .blocked(let problem, let branch): return .blocked(problem, branch: branch)
        case .found(let found):
            let ticket = UUID()
            if number == window.lastInspection {
                window.removal = Window.Removal(ticket: ticket, request: request, found: found, end: .now + timing.ticketLimit)
            }
            return .clean(RemovalPreview(ticket: ticket, branch: found.branch, ignored: found.ignored.map(Self.shown)))
        }
    }

    /// A name with something that hides or turns the letters around could pass for another.
    private static func shown(_ name: String) -> String {
        let clean = CleanName.withoutControls(name)
        return clean.isEmpty ? "\u{FFFD}" : clean
    }

    private static func shown(_ folder: StrandedFolder) -> StrandedFolder {
        StrandedFolder(id: folder.id, folder: shown(folder.folder), place: folder.place.map(shown), mayBeInTrash: folder.mayBeInTrash)
    }

    /// Without `isFree`, some chat did not leave the folder, and there is a reason to stay even when it is not working anymore.
    private func occupation(for request: RemovalRequest, isFree: Bool = true) -> WorktreeMaker.Occupation {
        { [weak self] folder in
            guard let self else { return .terminalsUnknown }
            return await occupation(of: folder, request) ?? (isFree ? nil : .inUse)
        }
    }

    /// Why the other projects and the terminals of every window do not let this worktree go. A terminal belongs to it when it
    /// was opened there, wherever its shell went, and when anything it runs is there now.
    private func occupation(of folder: String, _ request: RemovalRequest) async -> RemovalProblem? {
        for project in request.projects {
            guard let isInside = await maker.isInside(project, folder) else { return .git(.tooSlow) }
            if isInside { return .projectWorktree }
        }
        restoreSession()
        let identity = request.claim.identity
        let first = openings, limit = SuspendingClock.now + timing.openingLimit
        if !first.isEmpty { waitsForOpenings += 1 }
        while !openings.isDisjoint(with: first) {
            guard SuspendingClock.now < limit else { return .terminalsUnknown }
            try? await Task.sleep(for: .milliseconds(20))
        }
        // There may be others in a session that could not be read.
        guard phase == .loaded, !loaded.isUnread else { return .terminalsUnknown }
        var count = 0, others: [Set<String>?] = []
        for terminal in terminals.values {
            if terminal.origin?.claim.identity == identity {
                count += 1
            } else {
                others.append(terminal.process.map { $0.folders() } ?? [terminal.state.folder])
            }
        }
        // Their terminals are over, and something may still be writing. Nobody would find them in the area, so they are not
        // counted.
        forgetGone()
        let left = lingering.map { ($0.claim?.identity == identity, $0.process.folders()) }
        var isUnknown = false
        for other in others {
            switch await isAnywhere(other, in: folder) {
            case true?: count += 1
            case nil: isUnknown = true
            case false?: break
            }
        }
        for (isOfWorktree, folders) in left where !isUnknown {
            isUnknown = isOfWorktree ? true : await isAnywhere(folders, in: folder) != false
        }
        if count > 0 { return .terminals(count) }
        // The last one to be looked at. A turn that starts after this finds that the worktree is leaving.
        var working = 0
        for live in chats?.live ?? [] {
            if let worktree = live.worktree, worktree == identity {
                working += 1
                continue
            }
            switch await isAnywhere([live.chat.folder], in: folder) {
            case true?: working += 1
            case nil: isUnknown = true
            case false?: break
            }
        }
        if working > 0 { return .chats(working) }
        if isUnknown { return .terminalsUnknown }
        // One that lost its terminal, also in an earlier service, or that never had one.
        return switch await maker.isInUse(folder) {
        case true?: .inUse
        case false?: nil
        case nil: .terminalsUnknown
        }
    }

    /// Whether any of the paths is in the folder. `nil` when nobody can tell.
    private func isAnywhere(_ paths: Set<String>?, in folder: String) async -> Bool? {
        guard let paths else { return nil }
        var isUnknown = false
        for path in paths {
            guard let isInside = await maker.isInside(path, folder) else {
                isUnknown = true
                continue
            }
            if isInside { return true }
        }
        return isUnknown ? nil : false
    }

    // MARK: Changes in a terminal

    private func didOutput(_ bytes: Data, from id: TerminalID) {
        guard let terminal = terminals[id] else { return }
        let forWindows = terminal.emulator.feed(bytes)
        send(output: forWindows, of: id)
        textChanged(terminal)
        if let title = terminal.newTitle {
            terminal.newTitle = nil
            titleChanged(title, in: terminal)
        }
        // Who asks for a password hides it before the question, and the window has to know before the first key.
        if let hidesInput = terminal.process?.hidesInput(), hidesInput != terminal.state.hidesInput {
            terminal.state.hidesInput = hidesInput
            notify(.changed(terminal.state))
        }
        scheduleCheck(terminal)
    }

    private func send(output bytes: Data, of id: TerminalID) {
        guard !bytes.isEmpty else { return }
        let frame = Frame(kind: .output, terminal: id, bytes: bytes)
        for window in windows.values where window.attached.contains(id) && !window.awaitingSnapshot.contains(id) {
            window.channel.send(frame)
            if window.channel.queuedBytes > Self.outputQueueLimit {
                sendSnapshots(of: window.channel.discardOutput(), window)
            }
        }
    }

    private func resize(_ id: TerminalID, _ grid: Grid) -> Result<TerminalState, NexoError> {
        guard let terminal = terminals[id], terminal.kept == nil else { return .failure(.unknownTerminal) }
        guard grid.isValid else { return .failure(.invalidGrid) }
        if grid != terminal.state.grid {
            terminal.process?.resize(grid)
            terminal.emulator.resize(grid)
            terminal.state.grid = grid
            saveList()
            notify(.changed(terminal.state))
        }
        return .success(terminal.state)
    }

    private func apply(_ updated: Palette) -> Result<Done, NexoError> {
        guard updated.isValid else { return .failure(.invalidPalette) }
        palette = updated
        for terminal in terminals.values where terminal.ownPalette == nil { terminal.emulator.apply(updated) }
        return .success(Done())
    }

    private func close(_ id: TerminalID, _ evenIfRunning: Bool) -> Result<CloseResult, NexoError> {
        guard let terminal = terminals[id], terminal.kept == nil else { return .failure(.unknownTerminal) }
        if !evenIfRunning {
            check([id])
            if let program = programToEnd(in: terminal) {
                return .success(.busy(program: program.isEmpty ? nil : program, folder: terminal.state.folder))
            }
        }
        remove(id, terminating: true)
        return .success(.closed)
    }

    /// What a question names: the program in front or, with the shell in front, a job it left behind. `nil` with nothing to
    /// ask about, and empty without a name. The jobs are looked at only for an answer, never from time to time.
    private func programToEnd(in terminal: LiveTerminal) -> String? {
        if let program = terminal.state.program { return program }
        guard case .program(let name, _)? = terminal.process?.background() else { return nil }
        return name ?? ""
    }

    /// Where a program is running now: the folder it is in, and the one of the worktree its terminal was opened in. The CLI of a
    /// chat that works is one too. Never from the queue of the terminals, which it waits for.
    private nonisolated func busyPrograms() -> [BranchCheckout.RunningProgram] {
        queue.sync {
            assumeIsolated { core in
                core.check(core.terminals.keys)
                let chats = (core.chats?.live ?? []).map {
                    BranchCheckout.RunningProgram(folder: $0.chat.folder, name: $0.chat.provider.displayName)
                }
                return chats + core.terminals.values.flatMap { terminal -> [BranchCheckout.RunningProgram] in
                    guard let name = core.programToEnd(in: terminal) else { return [] }
                    let shown = CleanName.clean(name)
                    let folders = [terminal.state.folder] + (terminal.origin.map { [$0.folder] } ?? [])
                    return folders.map { BranchCheckout.RunningProgram(folder: $0, name: shown.isEmpty ? nil : shown) }
                }
            }
        }
    }

    private func remove(_ id: TerminalID, terminating: Bool) {
        guard let terminal = terminals.removeValue(forKey: id) else { return }
        terminal.textSave?.cancel()
        linger(terminal)
        endHandoffs(as: .unavailable) { $0.terminal == id }
        desk.forget(id)
        endListeners { $0.terminal == id }
        wires.close(id, on: now())
        endWires(as: .terminalClosed) { $0.terminal == id }
        wires.forget(id)
        if terminating {
            terminate(terminal)
            forget([id])
        } else if persists {
            exited[id] = terminal
            Task {
                try? await Task.sleep(for: timing.exitDelay)
                forgetExited([id])
            }
        }
        if codexes.values.contains(where: { $0.terminal == id }) {
            Task {
                // By then the interface is gone too.
                try? await Task.sleep(for: timing.endLimit, clock: .suspending)
                tendCodexes()
            }
        }
        updatePower()
        notify(.ended(id))
        for window in windows.values {
            window.attached.remove(id)
            window.awaitingSnapshot.removeAll { $0 == id }
        }
        checkIdle()
    }

    /// The number of a session may belong to another one some time after it ends, so the ones that ended are not kept.
    private func linger(_ terminal: LiveTerminal) {
        forgetGone()
        if let process = terminal.process { lingering.append((process, terminal.origin?.claim)) }
    }

    private func forgetGone() { lingering.removeAll { $0.process.isGone } }

    private func terminate(_ terminal: LiveTerminal) {
        guard let process = terminal.process else { return }
        process.terminate()
        terminating.append(process)
        let key = ObjectIdentifier(process)
        Task {
            // By then it was killed, and its number may already belong to another process.
            try? await Task.sleep(for: timing.endLimit, clock: .suspending)
            terminating.removeAll { ObjectIdentifier($0) == key }
        }
    }

    // MARK: Folder, branch and program in use

    /// True if something changed.
    @discardableResult
    private func refresh(_ terminal: LiveTerminal) -> Bool {
        let folder = terminal.state.folder
        let isOther = terminal.refresh(), role = wireRole(in: terminal)
        wires.see(terminal.state.id, sight(of: terminal), on: now())
        guard isOther || terminal.state.wireRole != role else { return false }
        terminal.state.wireRole = role
        if terminal.state.folder != folder { saveList() }
        return true
    }

    /// Right after some output, because that is when a command usually starts or ends. What changes a moment after the last
    /// output is also found, since the last check always comes after it.
    private func scheduleCheck(_ terminal: LiveTerminal) {
        guard !terminal.checkScheduled else {
            terminal.needsAnotherCheck = true
            return
        }
        terminal.checkScheduled = true
        terminal.needsAnotherCheck = false
        let id = terminal.state.id
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard let terminal = terminals[id] else { return }
            terminal.checkScheduled = false
            check([id])
            if terminal.needsAnotherCheck { scheduleCheck(terminal) }
        }
    }

    /// A `cd` with no output at all must also show in the footer. Without a window, nobody is looking, but a silent
    /// program still decides whether the Mac stays awake. On battery it does not, and nothing wakes the processor.
    private func pollProcesses() {
        guard polling == nil else { return }
        polling = Task {
            while !windows.isEmpty || (power.isPluggedIn && hasShell) {
                check(terminals.keys)
                forgetGone()
                try? await Task.sleep(for: .seconds(2))
            }
            polling = nil
        }
    }

    /// The windows are told of every change, no matter who asked to look.
    private func check(_ ids: some Sequence<TerminalID>) {
        for id in ids {
            guard let terminal = terminals[id] else { continue }
            if refresh(terminal) { notify(.changed(terminal.state)) }
            if terminal.state.program != nil { quietSince = nil }
            follow(terminal)
            // Without a window, only the program matters, and it is no reason to keep going to the disk.
            if !windows.isEmpty { readBranch(terminal) }
        }
        endHandoffs(as: .unavailable) { !$0.run.isAlive }
        endListeners { !$0.run.isAlive }
        wires.revoke(on: now()) { !$0.who.run.isAlive }
        endWires(as: .agentChanged) { !$0.run.isAlive }
        tendCodexes()
        updatePower()
    }

    /// One reading at a time for each folder. A new folder does not wait for the one before, whose answer is dropped.
    private func readBranch(_ terminal: LiveTerminal) {
        let id = terminal.state.id, folder = terminal.state.folder
        guard terminal.readingBranchOf != folder else { return }
        terminal.readingBranchOf = folder
        terminal.branchReading += 1
        let reading = terminal.branchReading
        Task {
            let answer = await git.look(at: folder)
            guard let terminal = terminals[id], terminal.branchReading == reading else { return }
            terminal.readingBranchOf = nil
            // A disk that took too long says nothing against what is known of this same folder.
            if answer == .late { return }
            let branch: String? = if case .branch(let found) = answer { found } else { nil }
            guard terminal.state.folder == folder, terminal.state.branch != branch else { return }
            terminal.state.branch = branch
            notify(.changed(terminal.state))
        }
    }

    // MARK: What an agent asks for

    /// Keeps who is in front and the conversation it is in. The last look comes after the last output, and so after the last
    /// change of conversation.
    private func follow(_ terminal: LiveTerminal) {
        terminal.trail.see(terminal.process == nil ? nil : terminal.agentInFront?.run, at: now(), .now)
        let left = terminal.trail.leftAgents()
        if !left.isEmpty { Task { await look(at: left, of: terminal) } }
        guard terminal.process != nil, let seen = terminal.agentInFront else { return }
        let id = terminal.state.id
        tellAgain(with: seen, in: terminal)
        terminal.trail.note(seen, at: now(), .now)
        // The text was for the agent that was there before.
        endHandoffs(as: .unavailable) { $0.terminal == id && $0.run != seen.run }
        // The same for what the person allowed.
        endWires(as: .agentChanged) { $0.terminal == id && $0.run != seen.run }
        offerCodex(seen, in: terminal)
        guard !terminal.isFindingConversation else { return }
        terminal.isFindingConversation = true
        Task {
            await findConversation(of: seen, in: terminal)
            terminal.isFindingConversation = false
        }
    }

    /// With Antigravity opened again the person did what they were told to, and hears again of what is still missing.
    private func tellAgain(with seen: SeenAgent, in terminal: LiveTerminal) {
        if seen.agent == .antigravity, !terminal.trail.has(seen.run) { desk.tellAgain(terminal.state.id) }
    }

    private func findConversation(of seen: SeenAgent, in terminal: LiveTerminal) async {
        let isFollowed = codex != nil && seen.agent == .codex, start = now()
        if let codex, terminal.trail.needsHome(of: seen.run),
           let home = await codexHomes.read(seen.run, within: .seconds(1), { codex.folderOf(seen.run) }) {
            terminal.trail.knowHome(home, of: seen.run)
        }
        let reading = isFollowed ? await findCodexConversation(of: seen, in: terminal) : await findConversation(seen)
        terminal.trail.know(reading, of: seen.run, at: start)
        if isFollowed, case .found(let id, _, let hasStarted) = reading { codex?.isKept(id, hasStarted) }
        compareUse(of: seen.run, in: terminal)
    }

    /// The same conversation may be open in more than one terminal, and then nobody can tell what was said in each.
    private func compareUse(of run: ProcessRun, in terminal: LiveTerminal) {
        guard let use = terminal.trail.use(of: run) else { return }
        for other in terminals.values where other !== terminal && other.trail.share(use) { terminal.trail.share(use.id, of: run) }
    }

    /// Right after each one left. From then on, its conversation may go on in another place.
    private func look(at left: [LeftAgent], of terminal: LiveTerminal) async {
        await withTaskGroup(of: (LeftAgent, AgentTrail.Ending?).self) { group in
            for one in left { group.addTask { [lookAtLeft] in (one, await lookAtLeft(one)) } }
            for await (one, ending) in group {
                if let ending { terminal.trail.settle(one, ending) }
            }
        }
    }

    /// Antigravity says which conversation it is in, as it starts one and at the end of each turn. It is counted apart from the
    /// requests, asks for nothing and gets nothing. Any other agent that says it is one inside of which someone ran the hook, and
    /// one Antigravity inside another would speak for the wrong one.
    func hear(_ conversation: UUID, hasStarted: Bool, from caller: AgentCaller) throws(AgentFailure) {
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        guard caller.agent == .antigravity, caller.isDirect, let terminal = terminals[caller.terminal],
              terminal.process?.pid == caller.shell.pid else { throw AgentFailure(.unrecognized) }
        let id = conversation.uuidString.lowercased()
        let isListening = desk.admitNotice(caller.terminal, at: .now)
        let seen = SeenAgent(agent: caller.agent, run: caller.run)
        tellAgain(with: seen, in: terminal)
        // The hook is who asked. Between it and the agent there may be a shell of its own.
        terminal.trail.hear(
            id, hasStarted: hasStarted, by: caller.chain.first ?? caller.run, isListening: isListening, from: seen, at: now(), .now
        )
        guard isListening else { throw AgentFailure(.tooMany) }
        compareUse(of: caller.run, in: terminal)
    }

    /// Who an agent has to descend from. The ones set aside too: that nobody can see them is an answer, and not a doubt.
    func shells() -> [AgentCaller.Shell] {
        terminals.values.compactMap { terminal in
            terminal.process.map { AgentCaller.Shell(terminal: terminal.state.id, pid: $0.pid) }
        }
    }

    /// The terminal that the agent was recognized in, still the same one and with its shell.
    private func terminal(of asker: HandoffAsker) -> LiveTerminal? {
        terminals[asker.terminal].flatMap { $0.order == asker.order && $0.process != nil ? $0 : nil }
    }

    /// Counts the request, whatever comes of it.
    func admit(_ caller: AgentCaller) throws(AgentFailure) -> HandoffAsker {
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        guard let terminal = terminals[caller.terminal], terminal.process?.pid == caller.shell.pid else {
            throw AgentFailure(.unrecognized)
        }
        guard desk.admit(caller.terminal, at: .now) else { throw AgentFailure(.tooMany) }
        return HandoffAsker(terminal: caller.terminal, order: terminal.order, run: caller.run)
    }

    /// True with a yes, also after waiting for the one of a question that was already open. False when there is no text yet, and
    /// then `place` is where to bring it.
    func startHandoff(_ asker: HandoffAsker, _ place: UUID) async throws(AgentFailure) -> Bool {
        let terminal = try live(asker)
        let (start, replaced) = desk.start(asker, hasWindow: terminal.kept == nil && hasWindowToAsk, waiter: place, at: .now)
        settle([replaced].compactMap(\.self), as: .unavailable)
        switch start {
        case .allowed: return true
        case .prepare: return false
        case .refused(let reason): throw AgentFailure(reason)
        case .joined:
            try await waitForPerson(place).get()
            return true
        }
    }

    private func live(_ asker: HandoffAsker) throws(AgentFailure) -> LiveTerminal {
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        guard let terminal = terminal(of: asker), asker.run.isAlive else { throw AgentFailure(.unavailable) }
        return terminal
    }

    struct EarlierWork: Sendable {
        /// From the oldest to the newest.
        let conversations: [PastConversation]
        /// Where there may have been one that nobody knows.
        let silent: [SilentSession]
        /// Of these, the Codex that came later can tell.
        let unfollowed: [UnfollowedCodex]
        /// Whether the conversation of who asks is still known after it leaves for another agent. Of a plain Codex it is not.
        let canComeBack: Bool
        /// There were others before, and nobody remembers them.
        let hasLostOldest: Bool
        let folder: String
    }

    /// What was said in this terminal before who asks. Still nothing of it was read.
    func earlierWork(for caller: AgentCaller, _ asker: HandoffAsker) async throws(AgentFailure) -> EarlierWork {
        let terminal = try live(asker), seen = SeenAgent(agent: caller.agent, run: caller.run)
        // It may have asked before anyone looked, and in the same conversation as an earlier one.
        terminal.trail.note(seen, at: now(), .now)
        terminal.trail.heard(from: seen.run)
        await findConversation(of: seen, in: terminal)
        // The one before may have left just now.
        terminal.trail.see(seen.run, at: now(), .now)
        await look(at: terminal.trail.leftAgents(again: true), of: terminal)
        guard try live(asker) === terminal else { throw AgentFailure(.unavailable) }
        return EarlierWork(
            conversations: try terminal.trail.conversations(before: caller.chain, shortest: timing.shortestAgent)
                .map { opened($0, in: terminal) },
            silent: terminal.trail.silent(before: caller.chain),
            unfollowed: terminal.trail.unfollowed(before: caller.chain, shortest: timing.shortestAgent).map { passage in
                var passage = passage
                passage.later = passage.later.map { opened($0, in: terminal) }
                return passage
            },
            canComeBack: caller.agent != .codex || terminal.trail.use(of: caller.run) != nil,
            hasLostOldest: terminal.trail.hasLostOldest,
            folder: terminal.state.folder
        )
    }

    /// The text is ready, and from here on it does not change. Returns with a yes.
    func askPerson(
        _ place: UUID, _ asker: HandoffAsker, about package: HandoffPackage, from agents: [Agent], to agent: Agent
    ) async throws(AgentFailure) {
        // Writing the text takes a while. Without who asked for it, there is nothing to ask the person.
        _ = try live(asker)
        guard !Task.isCancelled else { throw AgentFailure(.unavailable) }
        guard hasWindowToAsk else { throw AgentFailure(.noWindow) }
        guard let question = desk.ask(place, about: package, from: agents, to: agent, at: .now) else {
            throw AgentFailure(.unavailable)
        }
        for window in windows.values where window.hasList { send(.handoffAsked(question), window) }
        expirePackages()
        try await waitForPerson(place).get()
    }

    /// Right after the question, with nothing to wait for in between: an answer has to find who waits for it. Cancelling the task
    /// leaves the question on the screen.
    private func waitForPerson(_ place: UUID) async -> Result<Void, AgentFailure> {
        await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                waiters[place] = (answer, Task {
                    try? await Task.sleep(for: timing.handoffLimit)
                    if !Task.isCancelled { leaveHandoff(place) }
                })
            }
        } onCancel: {
            Task { await self.leaveHandoff(place) }
        }
    }

    /// Whoever is in this place does not wait anymore.
    func leaveHandoff(_ place: UUID) {
        desk.leave(place)
        resume(place, .failure(AgentFailure(.noAnswer)))
    }

    /// With no text there is no question, and only this tells the person that an agent asked.
    func tellRefusal(_ failure: AgentFailure, of asker: HandoffAsker, from earlier: [Agent], to agent: Agent) {
        guard hasWindowToAsk, (try? live(asker)) != nil,
              let refusal = desk.refusal(failure, of: asker, from: earlier, to: agent, at: .now) else { return }
        if codex != nil, refusal.reason == .unknown, refusal.from == [.codex] {
            let isUnchecked = codexes.values.contains { $0.terminal == asker.terminal && $0.isUnchecked }
            return tell(.notRecognized(asker.terminal, askedBy: agent, isChecked: !isUnchecked))
        }
        for window in windows.values where window.hasList { send(.handoffRefused(refusal), window) }
    }

    // MARK: Codex opened with `nexo codex`

    private func tell(_ notice: CodexNotice) {
        for window in windows.values where window.hasList { send(.codex(notice), window) }
    }

    /// The one of this process, or of who started it: Codex may be opened by one or more programs that install it, as `npm` and
    /// `mise`.
    private func link(of seen: SeenAgent, in terminal: LiveTerminal) -> CodexLink? {
        guard seen.agent == .codex else { return nil }
        let id = terminal.state.id
        return codexes.values.first {
            $0.terminal == id && ($0.interface == seen.run || ProcessRecord.descends(seen.run.pid, from: $0.interface))
        }
    }

    func linkedCodexes() -> [LinkedCodex] {
        codexes.values.compactMap { link in
            guard let server = link.server, terminals[link.terminal]?.process != nil else { return nil }
            return LinkedCodex(terminal: link.terminal, interface: link.interface, server: server)
        }
    }

    /// The program in this place is about to become Codex. The name is of its server, and of nothing else.
    func openCodex(at place: AgentCaller.Place) -> String? {
        guard phase != .ending, codex != nil, let terminal = terminals[place.terminal], terminal.process?.pid == place.shell.pid,
              place.run.isAlive else { return nil }
        // It asked before, and gave up on the answer.
        for old in codexes.values where old.interface == place.run && old.servers.isEmpty { codexes[old.name] = nil }
        let name = CodexSocket.newName()
        openedCodexes += 1
        codexes[name] = CodexLink(name: name, terminal: place.terminal, interface: place.run, order: openedCodexes)
        return name
    }

    func codex(named name: String) -> CodexLink? { codexes[name] }

    /// This one is about to have this server, which nobody checked. Nothing is linked by it.
    func startCodex(_ name: String, keeper: ProcessRun, server: ProcessRun) -> Bool {
        guard phase != .ending, let link = codexes[name], link.keeper == nil || link.keeper == keeper,
              link.starting == nil || link.starting?.keeper == keeper || link.starting?.server.isAlive != true else { return false }
        if link.server != server { codexes[name]?.starting = .init(server: server, keeper: keeper) }
        endingCodexes.remove(name)
        return true
    }

    /// The server of this one answers. It may be another one, in the place of one that crashed.
    func linkCodex(_ name: String, keeper: ProcessRun, server: ProcessRun, program: CodexHome.Place) -> Bool {
        guard phase != .ending, let link = codexes[name], terminals[link.terminal] != nil, link.interface.isAlive, server.isAlive,
              keeper.isAlive, link.keeper == nil || link.keeper == keeper, link.program == nil || link.program == program
        else { return false }
        // The screen still has to connect to this one.
        if link.server != server { codexes[name]?.hasTitle = false }
        codexes[name]?.keeper = keeper
        codexes[name]?.server = server
        codexes[name]?.program = program
        if link.starting?.server == server { codexes[name]?.starting = nil }
        endingCodexes.remove(name)
        // The person did what they were told to, and hears again of what is still missing.
        desk.tellAgain(link.terminal)
        // What is there now does work. One that was opened later says something of its own.
        for other in codexes.values where other.terminal == link.terminal && other.order <= link.order {
            codexes[other.name]?.isUnchecked = false
        }
        return true
    }

    /// It opens without a server, and what is said to it stays unknown.
    func giveUpCodex(_ name: String) {
        guard codexes[name]?.server == nil else { return }
        codexes[name]?.isUnchecked = true
    }

    /// Only of a Codex that is linked and in front. Another program could write the same, and so it is only where to look: the
    /// server of this very terminal has to have that conversation open.
    private func titleChanged(_ title: String, in terminal: LiveTerminal) {
        guard let start = CodexLink.start(inTitle: title), let group = terminal.process?.foregroundGroup() else { return }
        let id = terminal.state.id
        guard let link = codexes.values.first(where: {
            $0.terminal == id && $0.server != nil && $0.interface.isAlive && getpgid($0.interface.pid) == group
        }) else { return }
        codexes[link.name]?.hasTitle = true
        guard link.titleStart != start else { return }
        codexes[link.name]?.titleStart = start
        // If Codex leaves before anyone looks, the one from before is not what it was in.
        for run in [link.interface, terminal.agentInFront?.run].compactMap(\.self) {
            terminal.trail.leftConversation(of: run) { $0.hasPrefix(start) }
        }
    }

    private func findCodexConversation(of seen: SeenAgent, in terminal: LiveTerminal) async -> AgentTrail.Reading {
        while let codex, let link = link(of: seen, in: terminal), let start = link.titleStart {
            // Nothing else about it changes, and there is no reason to ask every time.
            if let known = link.current, known.hasStarted, known.id.hasPrefix(start) {
                return .found(id: known.id, folder: known.folder, hasStarted: true)
            }
            guard link.hasScreen else {
                // Its server crashed. The screen goes on in the same conversation. One where nothing was said may be gone with the
                // server, and whether something was said since is asked when it is read.
                guard let known = link.current, known.id.hasPrefix(start) else { return .nothing }
                return .found(id: known.id, folder: known.folder, hasStarted: known.hasStarted)
            }
            let look = CodexLink.Look(name: link.name, start: start, server: link.server)
            let found = await codexReadings.read(look, within: .milliseconds(1500)) {
                codex.find(start, in: link, until: .init(awakeFor: .milliseconds(1500)))
            } ?? .init(reading: .nothing)
            let reading = found.reading
            guard let now = codexes[link.name], now.interface.isInFront else { return .nothing }
            // The person went to another one meanwhile.
            guard now.titleStart == start else { continue }
            if case .found(let id, let folder, let hasStarted) = reading {
                guard id.hasPrefix(start) else { return .nothing }
                codexes[link.name]?.current = .init(id: id, folder: folder, hasStarted: hasStarted)
                codexes[link.name]?.conversations.insert(id)
                codexes[link.name]?.home = found.home
            }
            return reading
        }
        return .nothing
    }

    /// With how to read it, when it is of a Codex.
    private func opened(_ conversation: PastConversation, in terminal: LiveTerminal) -> PastConversation {
        guard conversation.agent == .codex else { return conversation }
        let id = terminal.state.id
        let links = codexes.values.filter { $0.terminal == id && $0.conversations.contains(conversation.id) }
            .sorted { $0.order > $1.order }
        var conversation = conversation
        // The one that is still there answers for it, and then the last one that was opened.
        conversation.codex = links.first { $0.interface.isAlive } ?? links.first
        return conversation
    }

    /// The person opened a Codex that Nexo does not follow, where another agent worked.
    private func offerCodex(_ seen: SeenAgent, in terminal: LiveTerminal) {
        let id = terminal.state.id
        guard codex != nil, seen.agent == .codex, !terminal.hasOfferedCodex, terminal.kept == nil, hasWindowToAsk,
              // Where that version does not link, there would be nothing to do.
              !codexes.values.contains(where: { $0.terminal == id && $0.isUnchecked }), link(of: seen, in: terminal) == nil,
              let agent = terminal.trail.work(before: seen.run) else { return }
        terminal.hasOfferedCodex = true
        tell(.canContinue(id, from: agent))
    }

    /// Whoever watches over a server ends it with its Codex, and takes away what it left. If that one was killed, it is up to the
    /// service, once for each.
    private func tendCodexes() {
        for link in codexes.values {
            let isOver = !link.interface.isAlive, isEmpty = !link.servers.contains(where: \.isAlive)
            // Codex goes on with a server that nobody watches over, unless it was never linked: then it opened without it.
            if !link.servers.isEmpty, isOver || isEmpty || link.server == nil, !link.isWatched, endingCodexes.insert(link.name).inserted {
                end(link, isLast: false)
            }
            // Of the others, there is something to read or to say.
            if isOver, isEmpty, terminals[link.terminal] == nil || link.conversations.isEmpty && !link.isUnchecked {
                codexes[link.name] = nil
                endingCodexes.remove(link.name)
            }
        }
    }

    /// The service is leaving, and nobody else would end these. The others have who does it, as soon as Codex is gone.
    private func endLastCodexes() {
        for link in codexes.values where !link.isWatched && link.servers.contains(where: \.isAlive) {
            if lastCodexes.insert(link.name).inserted { end(link, isLast: true) }
        }
    }

    private func end(_ link: CodexLink, isLast: Bool) {
        pendingCodexEnds += 1
        Task {
            await codex?.endAbandoned(link, isLast: isLast)
            pendingCodexEnds -= 1
        }
    }

    private func resume(_ place: UUID, _ result: Result<Void, AgentFailure>) {
        guard let (answer, limit) = waiters.removeValue(forKey: place) else { return }
        limit.cancel()
        answer.resume(returning: result)
    }

    /// Right before a part of it leaves. `nil` without a yes that still holds.
    func package(for asker: HandoffAsker) -> HandoffPackage? {
        guard (try? live(asker)) != nil else { return nil }
        return desk.package(for: asker, at: .now)
    }

    /// None stays in memory past its time.
    private func expirePackages() {
        guard packageEnd == nil else { return }
        packageEnd = Task {
            while let end = desk.nextEnd {
                // Only the end of the service cancels it, and by then nothing is left here.
                do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
                settle(desk.expire(at: .now), as: .unavailable)
            }
            packageEnd = nil
        }
    }

    private var hasWindowToAsk: Bool { windows.values.contains { $0.hasList } }
    /// For the tests, which have to know when one came or left.
    var windowCount: Int { windows.count }
    var waiterCount: Int { waiters.count }

    private func answerHandoff(_ id: UUID, _ allow: Bool) -> Result<Done, NexoError> {
        endHandoffs(as: .unavailable) { !$0.run.isAlive }
        guard let settled = desk.answer(id, allow: allow, at: .now) else { return .failure(.tooLate) }
        notify(.handoffSettled(settled.id))
        if let place = settled.waiter { resume(place, allow ? .success(()) : .failure(AgentFailure(.denied))) }
        return .success(Done())
    }

    private func endHandoffs(as reason: AgentRefusal, where isOver: (HandoffAsker) -> Bool) {
        settle(desk.end(where: isOver), as: reason)
    }

    private func settle(_ settled: [HandoffDesk.Settled], as reason: AgentRefusal) {
        for one in settled {
            notify(.handoffSettled(one.id))
            if let waiter = one.waiter { resume(waiter, .failure(AgentFailure(reason))) }
        }
    }

    // MARK: Wires between two agents

    /// The person allowed it with what the window showed. What counts is who is there now.
    private func connect(_ wire: Wire) -> WireOutcome {
        let ends = [wire.first, wire.second]
        check(Set(ends.map(\.terminal)))
        var parties: [WireParty] = [], projects: Set<UUID> = []
        for end in ends {
            guard let terminal = terminals[end.terminal], terminal.kept == nil, terminal.process != nil else {
                return .refused(.unknownTerminal, terminal: end.terminal)
            }
            guard let seen = terminal.agentInFront, seen.agent == end.agent, seen.run.isAlive else {
                return .refused(.agentChanged, terminal: end.terminal)
            }
            guard wireRole(in: terminal) != .notLinked else {
                return .refused(.codexNotLinked, terminal: end.terminal)
            }
            projects.insert(terminal.state.project)
            parties.append(WireParty(who: HandoffAsker(terminal: end.terminal, order: terminal.order, run: seen.run), agent: seen.agent))
        }
        guard projects.count == 1 else { return .refused(.otherProject, terminal: nil) }
        let outcome = wires.connect(wire, parties[0], parties[1])
        lookAtWindows()
        return outcome
    }

    private func wireRole(in terminal: LiveTerminal) -> WireRole {
        guard terminal.process != nil, let seen = terminal.agentInFront else { return .noAgent }
        switch seen.agent {
        case .antigravity: return .onlyAsks
        case .codex: return link(of: seen, in: terminal)?.server == nil ? .notLinked : .asksAndAnswers
        case .claudeCode: return .asksAndAnswers
        case .openCode: return .noAgent
        }
    }

    /// Before a pause ends: with another agent in one of the terminals there is nothing to go on with.
    private func lookAtPaused(_ isWanted: (Wire) -> Bool) {
        let paused = wires.wires.filter { $0.isPaused && isWanted($0.wire) }
        if !paused.isEmpty { check(Set(paused.flatMap { [$0.wire.first.terminal, $0.wire.second.terminal] })) }
    }

    // MARK: Groups of agents

    /// Who is in this terminal, as it was last looked at.
    private func sight(of terminal: LiveTerminal) -> WireDesk.Sight {
        guard terminal.process != nil, let seen = terminal.agentInFront else { return WireDesk.Sight() }
        return WireDesk.Sight(agent: seen.agent, role: wireRole(in: terminal), run: seen.run)
    }

    private enum Comer {
        case found(WireDesk.Comer, project: UUID)
        case refused(GroupDenial)
    }

    /// As in `connect`: the person allowed what the window showed, and what counts is who is there now. Someone who cannot take part
    /// yet only keeps the place of the terminal.
    private func comer(_ member: GroupMember, in project: UUID?) -> Comer {
        func refuse(_ denial: WireDenial) -> Comer { .refused(.terminal(member.terminal, denial)) }
        guard let terminal = terminals[member.terminal], terminal.kept == nil, terminal.process != nil else { return refuse(.unknownTerminal) }
        let sight = sight(of: terminal)
        guard sight.agent == member.agent, sight.run?.isAlive != false else { return refuse(.agentChanged) }
        guard project == nil || project == terminal.state.project else { return refuse(.otherProject) }
        var party: WireParty?
        if let agent = sight.agent, let run = sight.run, sight.role == .asksAndAnswers || sight.role == .onlyAsks {
            party = WireParty(who: HandoffAsker(terminal: member.terminal, order: terminal.order, run: run), agent: agent)
        }
        return .found(WireDesk.Comer(member: member, party: party, sight: sight), project: terminal.state.project)
    }

    private func form(_ group: AgentGroup) -> GroupOutcome {
        // Before looking at any of them: a request may name as many as fit in it.
        guard group.members.count <= 2 * AgentGroup.maxMembers else { return .refused(.full) }
        check(Set(group.members.map(\.terminal)))
        if let live = wires.group(group.id) { return .done(live) }
        var comers: [WireDesk.Comer] = [], project: UUID?
        for member in group.members {
            switch comer(member, in: project) {
            case .found(let one, let place):
                comers.append(one)
                project = place
            case .refused(let denial): return .refused(denial)
            }
        }
        guard let project else { return .refused(.tooFew) }
        let name = String(CleanName.withoutControls(group.name).trimmingCharacters(in: .whitespaces).prefix(AgentGroup.longestName))
        let outcome = wires.form(AgentGroup(id: group.id, name: name, members: group.members), in: project, comers)
        lookAtWindows()
        return outcome
    }

    private func join(_ id: UUID, _ member: GroupMember) -> GroupOutcome {
        check([member.terminal])
        guard let group = wires.group(id) else { return .refused(.gone) }
        switch comer(member, in: group.project) {
        case .found(let one, _):
            let outcome = wires.join(id, one, on: now())
            lookAtWindows()
            return outcome
        case .refused(let denial): return .refused(denial)
        }
    }

    private func lookAtPausedGroups(_ groups: [LiveGroup]) {
        let paused = groups.filter(\.isPaused)
        if !paused.isEmpty { check(Set(paused.flatMap { $0.members.map(\.terminal) })) }
    }

    /// Without a window, or with one of its terminals set aside, a wire or a group stays as it is and nothing goes by in it: nobody would
    /// see it.
    private func lookAtWindows() {
        let places = wires.wires.map { ($0.wire.id, [$0.wire.first.terminal, $0.wire.second.terminal]) }
            + wires.groups.map { ($0.id, $0.members.map(\.terminal)) }
        let hidden = places.filter { _, ends in !hasWindowToAsk || ends.contains { terminals[$0]?.kept != nil } }
        wires.hide(Set(hidden.map(\.0)))
        // What was answered meanwhile goes now.
        for id in askers.keys.filter(wires.isReady) { resumeAskers(of: id) }
        tellWires()
    }

    /// Whether this is still who the person allowed, as the system tells now.
    private func isStillThere(_ who: HandoffAsker) -> Bool {
        guard let terminal = terminal(of: who), who.run.isAlive else { return false }
        return terminal.process?.look().agent.map { $0.run == who.run } ?? true
    }

    private func endWires(as reason: WireEnding, where isOver: (HandoffAsker) -> Bool) {
        wires.end(as: reason) { isOver($0.who) }
        tellWires()
    }

    /// The windows hear of all that changed, and whoever waits for an answer goes on when there is nothing else to wait for.
    private func tellWires() {
        for one in wires.takeNews() {
            switch one {
            case .wire(let state): tellWire(.wire(state))
            case .ended(let id, let reason, let questions):
                tellWire(.wireEnded(id, reason))
                questions.forEach { resumeAskers(of: $0) }
            case .question(let question):
                tellWire(.wireQuestion(question))
                if !question.state.isOpen, wires.isSeen(question.wire) { resumeAskers(of: question.id) }
            case .group(let group): tellWire(.group(group))
            case .groupEnded(let group, let questions):
                tellWire(.groupEnded(group))
                questions.forEach { resumeAskers(of: $0) }
            case .groupErased(let id): tellWire(.groupErased(id))
            case .groupQuestion(let question):
                tellWire(.groupQuestion(question))
                if wires.isReady(question.id) { resumeAskers(of: question.id) }
            }
        }
        tendWires()
    }

    private func tellWire(_ event: Event) {
        for window in windows.values where window.hasList { send(event, window) }
    }

    /// The agent of a wire, as the system told of who asks. Counts the request, whatever comes of it.
    private func wired(_ caller: AgentCaller) throws(AgentFailure) -> HandoffAsker {
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        // One that another agent started is not the one that the person connected.
        guard caller.isDirect, let terminal = terminals[caller.terminal], terminal.process?.pid == caller.shell.pid else {
            throw AgentFailure(.unrecognized)
        }
        guard wires.admit(caller.terminal, at: .now) else { throw AgentFailure(.tooMany) }
        return HandoffAsker(terminal: caller.terminal, order: terminal.order, run: caller.run)
    }

    /// Each question belongs to the conversation that asked it and to the one that got it: with `/clear`, for one, the same process goes
    /// to another that knows nothing of it. `nil` when the agent did not say it, or left a doubt. Then it asks for nothing.
    private func conversation(of who: HandoffAsker, _ agent: Agent) async -> String? {
        guard let terminal = terminal(of: who) else { return nil }
        switch agent {
        case .claudeCode:
            for attempt in 0..<3 {
                // It may be in the middle of a write.
                if attempt > 0 { try? await Task.sleep(for: .milliseconds(50)) }
                if let moment = await lookAtClaude(who.run) { return moment.id }
            }
            return nil
        case .codex: return link(of: SeenAgent(agent: .codex, run: who.run), in: terminal)?.titleStart
        case .antigravity: return terminal.trail.conversation(of: who.run)
        case .openCode: return nil
        }
    }

    /// Who asks, and where. Counts the request, whatever comes of it.
    private func place(of caller: AgentCaller) async throws(AgentFailure) -> (who: HandoffAsker, conversation: String?) {
        let who = try wired(caller), conversation = await conversation(of: who, caller.agent)
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        return (who, conversation)
    }

    /// Whom this agent is connected to, and what it was asked. The oldest questions stay out when there are many.
    func connectedAgents(to caller: AgentCaller) async throws(AgentFailure)
        -> (agents: [ConnectedAgent], groups: [ConnectedGroup], questions: [ReceivedQuestion]) {
        let (who, conversation) = try await place(of: caller)
        return (
            wires.others(than: who).map(describe),
            wires.circles(of: who).map { ConnectedGroup(id: AgentTag(of: $0.id), name: $0.name, agents: $0.others.map(describe)) },
            wires.received(by: who, in: conversation).suffix(5).map {
                ReceivedQuestion(id: $0.question.id, from: describe($0.from), text: $0.question.text)
            }
        )
    }

    private func describe(_ other: WireDesk.Other) -> ConnectedAgent {
        let speaker = other.speaker ?? speaker(other.party)
        return ConnectedAgent(
            id: AgentTag(of: other.id), agent: speaker.agent, folder: speaker.folder, branch: speaker.branch, mayAsk: other.mayAsk,
            mayBeAsked: other.mayBeAsked
        )
    }

    private func speaker(_ party: WireParty) -> GroupSpeaker {
        let sender = sender(party)
        return GroupSpeaker(terminal: party.who.terminal, agent: sender.agent, folder: sender.folder, branch: sender.branch)
    }

    private func sender(_ party: WireParty, in group: (name: String, isToAll: Bool)? = nil) -> WireText {
        let state = terminals[party.who.terminal]?.state
        return WireText(
            agent: party.agent, folder: state?.folder ?? "", branch: state?.branch, group: group?.name, isToAll: group?.isToAll == true
        )
    }

    /// Returns with the answer, or when there will be none for now, or when there is no time to wait for more. A question that is
    /// given up before it went does not go.
    func ask(_ caller: AgentCaller, to tag: AgentTag?, _ text: String) async throws(AgentFailure) -> AskedQuestion {
        guard let asked = try await exchange(caller, tag, text).first else { throw AgentFailure(.questionUnknown) }
        return asked
    }

    /// The same, for all the others of a group. `nil` when `tag` is of no group.
    func askAll(_ caller: AgentCaller, _ tag: AgentTag, _ text: String) async throws(AgentFailure) -> [AskedQuestion]? {
        wires.isGroup(tag) ? try await exchange(caller, tag, text) : nil
    }

    /// One for each that it is for.
    private func exchange(_ caller: AgentCaller, _ tag: AgentTag?, _ text: String) async throws(AgentFailure) -> [AskedQuestion] {
        let (who, conversation) = try await place(of: caller)
        // The person may go to another one before anyone looks at the question.
        let destination = try wires.destination(tag, for: who), receivers = wires.receivers(at: destination, for: who)
        let places = await conversations(of: receivers)
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        // Of a group, who came meanwhile gets it too, and who left does not.
        guard try wires.destination(tag, for: who) == destination else { throw AgentFailure(.notConnected) }
        let isOther = wires.receivers(at: destination, for: who) != receivers
        defer { tellWires() }
        let id: UUID
        switch destination {
        case .wire(let wire):
            guard !isOther, let receiver = receivers.first else { throw AgentFailure(.notConnected) }
            id = try wires.ask(
                who, in: conversation, to: places[receiver.who], wire: wire, text: HandoffText.speech(text), on: now(), at: .now
            )
        case .seat(let seat, let group):
            guard !isOther else { throw AgentFailure(.notConnected) }
            id = try ask(who, in: conversation, places, group, seat, text)
        case .all(let group): id = try ask(who, in: conversation, places, group, nil, text)
        }
        tellWires()
        // The person may take long, and hears of it from the agent.
        let asked = try questions(id, of: who, in: conversation)
        guard asked.contains(where: { $0.state.isOpen && $0.state != .waiting(.paused) }) else {
            return try give(id, to: who, in: conversation)
        }
        await waitForAnswer(to: id)
        if Task.isCancelled { _ = wires.cancel(id, as: .askerGaveUp) }
        return try give(id, to: who, in: conversation)
    }

    private func ask(
        _ who: HandoffAsker, in conversation: String?, _ places: [HandoffAsker: String], _ group: UUID, _ seat: UUID?, _ text: String
    ) throws(AgentFailure) -> UUID {
        try wires.ask(
            who, in: conversation, to: places, group: group, seat: seat, text: HandoffText.speech(text), on: now(), at: .now, speak: speaker
        )
    }

    private func conversations(of parties: [WireParty]) async -> [HandoffAsker: String] {
        await withTaskGroup(of: (HandoffAsker, String?).self) { group in
            for one in parties { group.addTask { (one.who, await self.conversation(of: one.who, one.agent)) } }
            var found: [HandoffAsker: String] = [:]
            for await (who, conversation) in group { found[who] = conversation }
            return found
        }
    }

    func readAnswer(_ caller: AgentCaller, to id: UUID) async throws(AgentFailure) -> AgentAnswer {
        let (who, conversation) = try await place(of: caller)
        if try questions(id, of: who, in: conversation).contains(where: \.state.isOpen) { await waitForAnswer(to: id) }
        let asked = try give(id, to: who, in: conversation)
        guard asked.count == 1, let one = asked.first else { return .askedAll(asked) }
        return .asked(one)
    }

    /// The same as `questions`, on its way to the one who asked. Not when nobody waits for it anymore.
    private func give(_ id: UUID, to who: HandoffAsker, in conversation: String?) throws(AgentFailure) -> [AskedQuestion] {
        let asked = try questions(id, of: who, in: conversation)
        if !Task.isCancelled { wires.heard(id) }
        return asked
    }

    private func questions(_ id: UUID, of who: HandoffAsker, in conversation: String?) throws(AgentFailure) -> [AskedQuestion] {
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        /// What was answered with nobody to see it goes to the one who asked when there is a window again.
        func told(_ state: AgentQuestion.State, in place: UUID) -> AgentQuestion.State {
            if case .answered = state, !wires.isSeen(place) { .delivered } else { state }
        }
        if let (question, others) = wires.askedGroup(id, by: who, in: conversation) {
            return zip(others, question.receipts).map { other, receipt in
                AskedQuestion(id: id, to: describe(other), state: told(receipt.state, in: question.group))
            }
        }
        guard let (question, other) = wires.asked(id, by: who, in: conversation) else { throw AgentFailure(.questionUnknown) }
        return [AskedQuestion(id: id, to: describe(other), state: told(question.state, in: question.wire))]
    }

    func answer(_ caller: AgentCaller, _ id: UUID, _ text: String) async throws(AgentFailure) {
        let (who, conversation) = try await place(of: caller)
        try wires.answer(id, by: who, in: conversation, text: HandoffText.speech(text), on: now(), at: .now)
        tellWires()
    }

    /// Right after looking at the question, with nothing to wait for in between.
    private func waitForAnswer(to id: UUID) async {
        let place = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                askers[id, default: [:]][place] = (answer, Task {
                    try? await Task.sleep(for: timing.answerLimit)
                    if !Task.isCancelled { stopWaiting(place, for: id) }
                })
            }
        } onCancel: {
            Task { await self.stopWaiting(place, for: id) }
        }
    }

    private func stopWaiting(_ place: UUID, for id: UUID) {
        guard let (answer, limit) = askers[id]?.removeValue(forKey: place) else { return }
        if askers[id]?.isEmpty == true { askers[id] = nil }
        limit.cancel()
        answer.resume()
    }

    private func resumeAskers(of id: UUID) {
        for place in askers[id]?.keys.map(\.self) ?? [] { stopWaiting(place, for: id) }
    }

    // MARK: Getting a question to an agent

    private struct Listener {
        let place: UUID
        let answer: CheckedContinuation<CodexServers.Message?, Never>
        /// Of the agent. Without a window nobody else looks.
        let exit: any DispatchSourceProcess
    }

    /// The hook of a Claude Code that just ended its turn. Returns with a question to show it, or with nothing when there is no more
    /// reason to wait: the agent or its terminal is gone, or another turn ended and this one has another hook.
    func listen(_ caller: AgentCaller, _ place: UUID) async throws(AgentFailure) -> CodexServers.Message? {
        guard phase != .ending else { throw AgentFailure(.serviceEnding) }
        guard caller.agent == .claudeCode, caller.isDirect, let terminal = terminals[caller.terminal],
              terminal.process?.pid == caller.shell.pid, caller.run.isAlive else { throw AgentFailure(.unrecognized) }
        let who = HandoffAsker(terminal: caller.terminal, order: terminal.order, run: caller.run)
        endListeners { $0 == who }
        // Whatever it had to answer was of the turn that is over.
        wires.endedTurn(who)
        tellWires()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { answer in
                let exit = DispatchSource.makeProcessSource(identifier: who.run.pid, eventMask: .exit, queue: queue)
                exit.setEventHandler { [weak self] in
                    self?.assumeIsolated { core in
                        core.endListeners { $0 == who }
                        core.check([who.terminal])
                    }
                }
                exit.activate()
                listeners[who] = Listener(place: place, answer: answer, exit: exit)
            }
        } onCancel: {
            Task { await self.stopListening(place) }
        }
    }

    private func stopListening(_ place: UUID) { endListeners { listeners[$0]?.place == place } }

    private func endListeners(where isOver: (HandoffAsker) -> Bool) {
        for who in listeners.keys.filter(isOver) { wake(who, with: nil) }
    }

    private func wake(_ who: HandoffAsker, with message: CodexServers.Message?) {
        guard let listener = listeners.removeValue(forKey: who) else { return }
        listener.exit.cancel()
        listener.answer.resume(returning: message)
    }

    /// False when it was cut after `listen` gave this one.
    func mayGo(_ id: UUID) -> Bool { wires.mayGo(id) }

    enum Handover: Sendable {
        case taken
        /// It went to the hook, and no word of it came back. Claude Code may have it, and so it does not go again.
        case untold
        case notSent
    }

    /// What came of what `listen` gave to a hook.
    func handedOver(_ id: UUID, _ handover: Handover) {
        switch handover {
        case .taken: wires.arrived(id, on: now())
        case .untold: wires.lost(id, on: now())
        case .notSent: wires.returned(id)
        }
        tellWires()
    }

    /// For the tests, which have to know when one waits.
    var listenerCount: Int { listeners.count }
    /// Also for them: what the screen of the Codex there shows.
    func linkedTitle(of terminal: TerminalID) -> String? { codexes.values.first { $0.terminal == terminal }?.titleStart }

    /// Looks from time to time at each question that is open and at the agent that has it, and only while there is one.
    private func tendWires() {
        guard tendingWires == nil, !wires.expected.isEmpty, phase != .ending else { return }
        tendingWires = Task {
            while !wires.expected.isEmpty, phase != .ending {
                wires.expire(at: .now)
                tellWires()
                for party in wires.expected where tended.insert(party.who).inserted {
                    Task {
                        party.agent == .codex ? await tendCodex(party.who) : await tendClaude(party.who)
                        tended.remove(party.who)
                    }
                }
                try? await Task.sleep(for: timing.wirePause)
            }
            idleSince = [:]
            tendingWires = nil
        }
    }

    /// What was asked in another conversation goes no more.
    private func lookAtAskers(of who: HandoffAsker) async {
        for asker in wires.askers(of: who) {
            if let conversation = await conversation(of: asker.who, asker.agent) { wires.isIn(conversation, asker.who) }
        }
    }

    /// With the same conversation in two terminals, nobody could tell which of the two agents would hear the question.
    private func isOpenElsewhere(_ id: String, of agent: Agent, than who: HandoffAsker) -> Bool {
        terminals.values.contains { $0.state.id != who.terminal && $0.trail.isOpen(id, of: agent) } || agent == .codex && codexes.values.contains {
            $0.terminal != who.terminal && $0.interface.isAlive && $0.hasScreen && $0.titleStart.map(id.hasPrefix) == true
        }
    }

    /// The Claude Codes of the other terminals, as the system tells now.
    private func claudes(awayFrom who: HandoffAsker) -> Set<HandoffAsker> {
        var found: Set<HandoffAsker> = []
        for terminal in terminals.values where terminal.state.id != who.terminal && terminal.process != nil {
            var runs = terminal.trail.running(.claudeCode)
            // One that nobody saw yet.
            if let seen = terminal.process?.look().agent, seen.agent == .claudeCode, seen.run.isAlive { runs.append(seen.run) }
            for run in runs { found.insert(HandoffAsker(terminal: terminal.state.id, order: terminal.order, run: run)) }
        }
        return found
    }

    /// Where these are, as each one says now. `nil` while one that has just opened did not say it. Another that does not say it is only
    /// in what is already known of it.
    private func conversations(of claudes: Set<HandoffAsker>) async -> Set<String>? {
        await withTaskGroup(of: (ProcessRun, String?).self) { group in
            for one in claudes { group.addTask { (one.run, await self.conversation(of: one, .claudeCode)) } }
            var found: Set<String> = [], isMissing = false
            for await (run, conversation) in group {
                if let conversation {
                    found.insert(conversation)
                } else if (0..<timing.arrival / .seconds(1)).contains(now().timeIntervalSince(run.start)) {
                    isMissing = true
                }
            }
            return isMissing ? nil : found
        }
    }

    private func tendClaude(_ who: HandoffAsker) async {
        await lookAtAskers(of: who)
        let place = listeners[who]?.place
        // What is known of the others is from their last output, and one may have opened this conversation since. This comes first: what
        // this one says of itself has to be the last thing that is read.
        let others = place == nil || wires.next(for: who) == nil ? [] : claudes(awayFrom: who), taken = await conversations(of: others)
        let moment = await lookAtClaude(who.run)
        if let moment { wires.isIn(moment.id, who) }
        defer { tellWires() }
        if wires.isAnswering(who) {
            guard moment?.isIdle == true else {
                idleSince[who] = nil
                return
            }
            // The question may have got there just now. With its next hook there, the turn has already ended by itself.
            let since = idleSince[who] ?? .now
            idleSince[who] = since
            if .now - since >= timing.interruption { wires.endedTurn(who) }
            return
        }
        idleSince[who] = nil
        guard let place, listeners[who]?.place == place else { return wires.hold(for: who, .notListening) }
        guard let moment, moment.isIdle else { return wires.hold(for: who, .busy) }
        guard taken?.contains(moment.id) != true, !isOpenElsewhere(moment.id, of: .claudeCode, than: who) else {
            return wires.hold(for: who, .openElsewhere)
        }
        // One came meanwhile, or did not say where it is yet, or the question came. The next look is soon.
        guard taken != nil, claudes(awayFrom: who).isSubset(of: others) else { return }
        guard let message = nextMessage(for: who, in: moment.id, { $0.reminder($1, $2) }) else { return }
        wake(who, with: message)
    }

    private func tendCodex(_ who: HandoffAsker) async {
        await lookAtAskers(of: who)
        guard let codex, let terminal = terminal(of: who), let link = link(of: SeenAgent(agent: .codex, run: who.run), in: terminal),
              link.hasScreen, let start = link.titleStart else {
            wires.hold(for: who, .notListening)
            return tellWires()
        }
        // Before asking the server, which may take a while: meanwhile the person may go from this one to another.
        wires.isIn(start, who)
        let delivery = await withCheckedContinuation { answer in
            codexQuestions.async { [self] in
                answer.resume(returning: codex.deliver(to: link, until: .init(awakeFor: .seconds(5))) { choose(for: who, link, $0) })
            }
        }
        if let id = wires.leaving(to: who) {
            switch delivery {
            case .delivered: wires.arrived(id, on: now())
            case .returned: wires.returned(id)
            case .refused: wires.refused(by: who)
            case .lost, .nothing, .unreachable: wires.lost(id, on: now())
            }
        } else if delivery == .refused {
            wires.refused(by: who)
        }
        tellWires()
    }

    /// Never from the queue of the terminals, which it waits for: between this and the question leaving there is nothing else.
    private nonisolated func choose(for who: HandoffAsker, _ link: CodexLink, _ look: CodexServers.Look) -> CodexServers.Message? {
        queue.sync {
            assumeIsolated { core in
                defer { core.tellWires() }
                // While the server answered, the person may have gone to another conversation, or left.
                guard core.isOnScreen(look.conversation, of: link, who) else {
                    if let start = core.codexes[link.name]?.titleStart { core.wires.isIn(start, who) }
                    core.wires.hold(for: who, .notListening)
                    return nil
                }
                core.wires.isIn(look.conversation, who)
                if look.isOver { core.wires.endedTurn(who) }
                guard !core.isOpenElsewhere(look.conversation, of: .codex, than: who) else {
                    core.wires.hold(for: who, .openElsewhere)
                    return nil
                }
                guard look.isFree else {
                    core.wires.hold(for: who, .busy)
                    return nil
                }
                return core.nextMessage(for: who, in: look.conversation) { $0.message($1, $2) }
            }
        }
    }

    /// The same Codex, with the same server, in front and with this conversation in its title.
    private func isOnScreen(_ conversation: String, of link: CodexLink, _ who: HandoffAsker) -> Bool {
        guard let terminal = terminal(of: who), let group = terminal.process?.foregroundGroup(), let now = codexes[link.name],
              now.terminal == who.terminal, now.interface == link.interface, now.interface.isAlive, getpgid(now.interface.pid) == group,
              now.server == link.server, now.hasScreen, let start = now.titleStart else { return false }
        return conversation.hasPrefix(start)
    }

    /// What goes to this one now. From here on it may have gone.
    private func nextMessage(for who: HandoffAsker, in conversation: String, _ write: (WireText, String, UUID) -> String) -> CodexServers.Message? {
        // What the person allowed is of these two, and one of them may have left since anyone looked.
        while phase != .ending, let (question, from) = wires.next(for: who) {
            let gone = [who, from.who].filter { !isStillThere($0) }
            guard gone.isEmpty else {
                wires.revoke(on: now()) { gone.contains($0.who) }
                endWires(as: .agentChanged) { gone.contains($0) }
                continue
            }
            guard wires.begin(question.id, in: conversation) else { return nil }
            return CodexServers.Message(id: question.id, text: write(sender(from, in: wires.group(of: question)), question.text, question.id))
        }
        return nil
    }

    // MARK: Power

    private func updatePower() {
        // A chat that ends with the service holds nothing.
        let hasChat = phase != .ending && chats?.live.isEmpty == false
        power.update(isBusy: hasChat || terminals.values.contains { $0.state.program != nil })
    }

    private func powerSourceChanged(_ isPluggedIn: Bool) {
        power.isPluggedIn = isPluggedIn
        // Without a window, nobody looked at the programs while on battery.
        check(terminals.keys)
        updatePower()
        pollProcesses()
    }

    // MARK: What goes to the disk

    private var persists: Bool { store != nil && phase == .loaded }

    private var listRevision = 0
    private var savedListRevision = 0
    private var listRetry: Task<Void, Never>?
    private var listFailed = false
    /// What the windows know.
    private var storageFailing = false

    private var entries: [TerminalStore.Entry] {
        (Array(terminals.values) + Array(exited.values)).sorted { $0.order < $1.order }.map(\.entry)
    }

    private func saveList() {
        guard persists else { return }
        listRevision += 1
        writeList()
    }

    private func writeList() {
        guard persists, let store else { return }
        let revision = listRevision
        store.save(entries: entries) { saved, foundText in
            self.queue.async {
                self.assumeIsolated {
                    if foundText { $0.didFailToRemoveText() }
                    $0.didSaveList(revision, saved)
                }
            }
        }
    }

    private func didSaveList(_ revision: Int, _ saved: Bool) {
        guard persists else { return }
        if saved { savedListRevision = max(savedListRevision, revision) }
        listFailed = !saved && savedListRevision < listRevision
        if listFailed { retryList() }
        reportStorage()
    }

    private func retryList() {
        guard listRetry == nil else { return }
        listRetry = Task {
            try? await Task.sleep(for: timing.retry)
            listRetry = nil
            if listFailed { writeList() }
        }
    }

    private func textChanged(_ terminal: LiveTerminal) {
        terminal.textRevision += 1
        scheduleSave(terminal)
    }

    /// Nothing runs while a terminal is still.
    private func scheduleSave(_ terminal: LiveTerminal) {
        guard persists, terminal.kept == nil, terminal.textSave == nil, terminal.savedRevision != terminal.textRevision else { return }
        let elapsed = terminal.lastSave.map { ContinuousClock.now - $0 }
        let delay = terminal.saveFailed
            ? timing.retry : max(timing.firstSave, elapsed.map { timing.saveInterval - $0 } ?? .zero)
        let id = terminal.state.id
        terminal.textSave = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let terminal = terminals[id] else { return }
            terminal.lastSave = .now
            saveText(terminal)
        }
    }

    private func saveText(_ terminal: LiveTerminal) {
        guard persists, let store else { return }
        let id = terminal.state.id, revision = terminal.textRevision
        store.save(text: terminal.emulator.savedText(limit: TerminalStore.textLimit), of: id) { saved in
            self.queue.async { self.assumeIsolated { $0.didSaveText(of: id, revision, saved) } }
        }
    }

    private func didSaveText(of id: TerminalID, _ revision: Int, _ saved: Bool) {
        guard persists, let terminal = terminals[id] else { return }
        terminal.textSave?.cancel()
        terminal.textSave = nil
        terminal.saveFailed = !saved
        // A failure to create the empty file counts too, and there is no output yet to try again.
        terminal.savedRevision = saved ? revision : -1
        scheduleSave(terminal)
        reportStorage()
    }

    private func reportStorage() {
        let failing = listFailed || terminals.values.contains(where: \.saveFailed)
        guard failing != storageFailing else { return }
        storageFailing = failing
        for window in windows.values { send(.storage(saved: !failing), window) }
    }

    /// The list goes first: with a text and no record, the next service deletes the text.
    private func forget(_ ids: [TerminalID]) {
        guard persists else { return }
        saveList()
        for id in ids {
            store?.remove(id) { done in
                if !done { self.queue.async { self.assumeIsolated { $0.didFailToRemoveText() } } }
            }
        }
        reportStorage()
    }

    /// The text of a closed terminal is still on the disk.
    private var hasTextToRemove = false
    private var removalRetry: Task<Void, Never>?
    /// An attempt asked before the last of these says nothing about it.
    private var removalFailures = 0

    /// Told for each terminal: the person may have dismissed the notice about another one.
    private func didFailToRemoveText() {
        hasTextToRemove = true
        removalFailures += 1
        for window in windows.values { send(.textRemoval(done: false), window) }
        retryRemovals()
    }

    private func retryRemovals() {
        guard removalRetry == nil else { return }
        removalRetry = Task {
            try? await Task.sleep(for: timing.retry)
            guard phase != .ending, let store else { return }
            let failures = removalFailures
            store.retryRemovals { done in
                self.queue.async { self.assumeIsolated { $0.didRetryRemovals(done, failures) } }
            }
        }
    }

    private func didRetryRemovals(_ done: Bool, _ failures: Int) {
        removalRetry = nil
        guard done, failures == removalFailures else { return retryRemovals() }
        hasTextToRemove = false
        for window in windows.values { send(.textRemoval(done: true), window) }
    }

    private func forgetExited(_ ids: [TerminalID]) {
        let ids = ids.filter { exited.removeValue(forKey: $0) != nil }
        if !ids.isEmpty { forget(ids) }
    }

    /// Waits for the disk. False when something could not be saved, and then it is tried again as usual.
    private func saveEverything() -> Bool {
        guard persists, let store else { return true }
        // A live process may have printed before or after it was set aside. Flush it here, without ever
        // replacing a text we have not loaded with the contents of an empty emulator.
        let unsaved = (Array(terminals.values) + Array(exited.values)).filter {
            !$0.needsText && $0.savedRevision != $0.textRevision
        }
        let texts = unsaved.map { ($0.state.id, $0.emulator.savedText(limit: TerminalStore.textLimit)) }
        defer { if store.takeLateTextToRemove() { didFailToRemoveText() } }
        do {
            try store.saveAll(entries, texts: Dictionary(uniqueKeysWithValues: texts))
        } catch {
            listFailed = true
            retryList()
            for terminal in unsaved {
                terminal.saveFailed = true
                terminal.textSave?.cancel()
                terminal.textSave = nil
                scheduleSave(terminal)
            }
            reportStorage()
            return false
        }
        savedListRevision = listRevision
        listFailed = false
        for terminal in unsaved {
            terminal.savedRevision = terminal.textRevision
            terminal.saveFailed = false
        }
        reportStorage()
        return true
    }

    // MARK: End of the service

    /// The Mac is shutting down. There is no time to ask nor to try again, and a shell that has just exited was closed by it.
    /// Everything is saved before waiting for the shells, in case the Mac does not wait.
    public func prepareToExit() async {
        for terminal in terminals.values { refresh(terminal) }
        _ = saveEverything()
        retryRemovalsBeforeClosing()
        closeShells(saving: true)
        await waitToExit()
    }

    enum ReplacementResult: Equatable, Sendable {
        case ended
        /// Something is open that was not in the snapshots, or it was not possible to tell.
        case notAuthorized
        case notSaved
    }

    /// What was open when a window of another build said hello.
    struct ReplacementSnapshot: Sendable {
        struct Terminal: Sendable {
            enum Occupant: Equatable, Sendable {
                /// Only the shell, or not even that.
                case idle
                /// Also one whose name the system does not tell, such as `sudo`: the group tells it apart.
                case program(Foreground, group: pid_t)
                /// The system did not tell the group, or it changed during the look.
                case unknown
            }

            /// Tells apart two terminals that had the same id, one after the other.
            let order: Int
            let occupant: Occupant
            /// The groups of the jobs of the shell, also behind it. `nil` when the system did not tell.
            let jobs: Set<pid_t>?

            /// A program that ended is no reason to refuse. One that started, or took the place of another, is.
            func permits(_ current: Terminal) -> Bool {
                guard order == current.order, occupant != .unknown else { return false }
                guard let jobs, let currentJobs = current.jobs, currentJobs.isSubset(of: jobs) else { return false }
                switch current.occupant {
                case .idle: return true
                case .program: return occupant == current.occupant
                case .unknown: return false
                }
            }
        }

        let terminals: [TerminalID: Terminal]
        /// The ones that worked. Another turn is another one.
        var chats: Set<RunningChat.Identity> = []

        func permits(_ current: ReplacementSnapshot) -> Bool {
            current.chats.isSubset(of: chats) && current.terminals.allSatisfy { id, terminal in terminals[id]?.permits(terminal) == true }
        }
    }

    /// Only looks: nobody hears of it, and the idle time goes on.
    func replacementSnapshot() -> ReplacementSnapshot {
        ReplacementSnapshot(terminals: terminals.mapValues { terminal in
            let occupant = occupant(of: terminal.process)
            return ReplacementSnapshot.Terminal(
                order: terminal.order, occupant: occupant, jobs: jobs(of: terminal.process, with: occupant)
            )
        }, chats: liveChats)
    }

    private func jobs(
        of process: (any TerminalProcess)?, with occupant: ReplacementSnapshot.Terminal.Occupant
    ) -> Set<pid_t>? {
        guard let process else { return [] }
        return switch occupant {
        // In the place of the shell. What it starts is part of it.
        case .program(_, group: let group) where group == process.pid: []
        case .idle, .program: process.jobs()
        case .unknown: nil
        }
    }

    private func occupant(of process: (any TerminalProcess)?) -> ReplacementSnapshot.Terminal.Occupant {
        guard let process else { return .idle }
        guard let group = process.foregroundGroup() else { return .unknown }
        let foreground = process.foreground()
        // With another group by now, what was read may be of either one.
        guard group == process.foregroundGroup() else { return .unknown }
        return foreground == .shell ? .idle : .program(foreground, group: group)
    }

    /// For a window of another build. `snapshots` are asked for twice, because saving may take a while: a program may start
    /// meanwhile, and the window may give up.
    func endForReplacement(authorizedBy snapshots: @Sendable () -> [ReplacementSnapshot]) async -> ReplacementResult {
        guard phase != .ending else { return .ended }
        guard mayEnd(authorizedBy: snapshots) else { return .notAuthorized }
        let areChatsSaved = await chats?.save() ?? true
        // Another one may have ended it meanwhile.
        guard phase != .ending else { return .ended }
        forgetExited(Array(exited.keys))
        check(terminals.keys)
        // Beside the session of a newer version nothing is saved, and these terminals would not come back.
        let saved = areChatsSaved && (phase != .readOnly || terminals.isEmpty) && saveEverything()
        // It goes to the disk too, so it comes before the last look.
        if saved { retryRemovalsBeforeClosing() }
        guard mayEnd(authorizedBy: snapshots) else { return .notAuthorized }
        guard saved else { return .notSaved }
        // The ones of now were all seen. One that started since then is not among them.
        guard chats?.close(seen: seen(in: snapshots())) != false else { return .notAuthorized }
        finishEnding()
        return .ended
    }

    /// Every one of them has to allow it. Without any, only a service with nothing open ends.
    private func mayEnd(authorizedBy snapshots: @Sendable () -> [ReplacementSnapshot]) -> Bool {
        // One on its way is not in any snapshot.
        guard pendingOpens == 0 else { return false }
        let current = replacementSnapshot(), known = snapshots()
        if current.terminals.isEmpty, current.chats.isEmpty { return true }
        return !known.isEmpty && known.allSatisfy { $0.permits(current) }
    }

    /// The chats that every one of them has.
    private func seen(in snapshots: [ReplacementSnapshot]) -> Set<RunningChat.Identity> {
        snapshots.dropFirst().reduce(snapshots.first?.chats ?? []) { $0.intersection($1.chats) }
    }

    private var liveChats: Set<RunningChat.Identity> { Set((chats?.live ?? []).map(\.chat.identity)) }

    private let started = ContinuousClock.now
    private var clock: Int { Int((ContinuousClock.now - started) / .milliseconds(1)) }

    /// What the person saw in the question.
    private struct Confirmed {
        var terminals: Set<TerminalID> = []
        var chats: Set<RunningChat.Identity> = []
    }

    private func quit(_ confirmed: Confirmed, _ saving: Bool, _ until: Int?) -> Result<QuitResult, NexoError> {
        if let busy = busy(besides: confirmed) { return .success(busy) }
        return end(saving: saving, confirmed: confirmed, until: until)
    }

    /// All the programs alive now, one for each terminal, and all the chats that work, if the person did not see one of them in the
    /// question.
    private func busy(besides confirmed: Confirmed) -> QuitResult? {
        check(terminals.keys)
        let running = inOrder.compactMap { terminal in
            programToEnd(in: terminal).map {
                RunningProgram(id: terminal.state.id, program: $0.isEmpty ? nil : $0, folder: terminal.state.folder)
            }
        }
        let live = (chats?.live ?? []).map(\.chat)
        let isSeen = running.allSatisfy { confirmed.terminals.contains($0.id) }
            && live.allSatisfy { confirmed.chats.contains($0.identity) }
        return isSeen ? nil : .busy(running, chats: live)
    }

    private func retryRemovalsBeforeClosing() {
        // The last chance here. What is left is up to the next service, and is no reason to stay. The store knows of what may
        // not have been told here yet, and with nothing left does nothing.
        store?.retryRemovalsNow()
    }

    /// Nothing else opens or goes to the disk. The windows are not told that the terminals ended, because they are coming
    /// back.
    private func closeShells(saving: Bool) {
        phase = .ending
        endHandoffs(as: .serviceEnding) { _ in true }
        endListeners { _ in true }
        endWires(as: .serviceEnding) { _ in true }
        askers.keys.forEach { resumeAskers(of: $0) }
        packageEnd?.cancel()
        packageEnd = nil
        maker.stop()
        comparer.stop()
        integrator.stop()
        if let chats, !areChatsEnding {
            areChatsEnding = true
            Task {
                await chats.end(saving: saving)
                areChatsEnding = false
            }
        }
        for window in windows.values {
            window.cancelFileCount()
            localFiles.cancel(window.channel)
        }
        for terminal in terminals.values {
            terminate(terminal)
            terminal.textSave?.cancel()
        }
        terminals = [:]
        exited = [:]
        updatePower()
    }

    /// Until no process is left, also of the terminals closed just before and of a worktree, and the windows got their
    /// responses. What is already writing in a repository gets to its end, however long it takes: an integration does all of
    /// it, and a worktree being made or removed stops where it can be told of or put back.
    private func waitToExit() async {
        // The clock of the changes too: with the Mac asleep, no time passes for either.
        var deadline = SuspendingClock.now + timing.endLimit
        while true {
            // Who watches over one may be killed until the very end.
            endLastCodexes()
            if maker.isWriting {
                // What comes after it, such as its answer, gets the whole time again.
                deadline = .now + timing.endLimit
            } else {
                let isWaiting = !terminating.allSatisfy(\.isGone) || maker.isWorking || pendingChanges > 0 || comparer.isWorking
                    || pendingCodexEnds > 0 || areChatsEnding
                    || windows.values.contains { $0.channel.queuedBytes > 0 || !$0.integrations.isEmpty }
                guard isWaiting, SuspendingClock.now < deadline else { return }
            }
            try? await Task.sleep(for: .milliseconds(50), clock: .suspending)
        }
    }

    /// Nothing ends when saving fails, or when the disk takes longer than `until` or gives time for a program to start in a
    /// terminal that is not `confirmed`, or for a turn in a chat. Without `confirmed` there was no question, and programs and
    /// chats end too, unless it is `onlyIfIdle`.
    private func end(
        saving: Bool, keepingExited: Bool = false, confirmed: Confirmed? = nil, until: Int? = nil, onlyIfIdle: Bool = false
    ) -> Result<QuitResult, NexoError> {
        guard phase != .ending else { return .success(.ended) }
        if saving {
            if !keepingExited { forgetExited(Array(exited.keys)) }
            // With `confirmed`, `quit` has just looked at them.
            if confirmed == nil { check(terminals.keys) }
            guard saveEverything() else { return .failure(.storageFailed) }
        }
        retryRemovalsBeforeClosing()
        // Nothing waits for the disk from here on, so what these see is still true when it ends.
        if let confirmed, let busy = busy(besides: confirmed) { return .success(busy) }
        if onlyIfIdle, !isIdle() { return .success(.busy([])) }
        if let until, clock >= until { return .failure(.tooLate) }
        // The chats do not run here: one may start a turn between any two lines above, and none after this.
        if confirmed != nil || onlyIfIdle, chats?.close(seen: confirmed?.chats ?? []) == false {
            return .success(busy(besides: confirmed ?? Confirmed()) ?? .busy([]))
        }
        finishEnding(saving: saving)
        return .success(.ended)
    }

    private func finishEnding(saving: Bool = true) {
        closeShells(saving: saving)
        Task {
            await waitToExit()
            onFinish()
        }
    }

    private func checkIdle() {
        idleCountdown?.cancel()
        idleCountdown = nil
        guard windows.isEmpty else {
            quietSince = nil
            return
        }
        guard phase != .ending, pendingOpens == 0 else { return }
        idleCountdown = Task {
            var delay = hasShell ? .zero : idleTimeout
            while true {
                // With the Mac asleep no time passes here, so that opening the lid does not end everything.
                try? await Task.sleep(for: delay, clock: .suspending)
                if Task.isCancelled { return }
                // A chat that the disk refuses keeps the service here, as the text of a terminal does.
                if isIdle(), await chats?.save() ?? true {
                    // A window may have come meanwhile, and this is not its countdown anymore.
                    if Task.isCancelled { return }
                    if windows.isEmpty, isIdle(), case .success(.ended) = end(saving: true, onlyIfIdle: true) { return }
                }
                delay = timing.quietCheck
            }
        }
    }

    /// A chat that is working holds the service as a program does, and one that is only open does not. After one worked, the service
    /// waits as with a shell: the person may come back to it, and the CLI still has the conversation.
    private func isIdle() -> Bool {
        let turns = chats?.turns ?? 0, isBusy = chats?.isBusy == true
        // Also of one that began and ended between two looks.
        if turns != seenTurns || isBusy && chats?.live.isEmpty == false { hasChatWorkedAlone = true }
        if turns != seenTurns || isBusy { quietSince = nil }
        seenTurns = turns
        guard !isBusy else { return false }
        return !(hasShell || hasChatWorkedAlone) || isQuiet()
    }

    private var hasShell: Bool { terminals.values.contains { $0.process != nil } }

    /// Nobody is watching, so anything alive counts as a program, even an agent waiting in its own prompt.
    private func isQuiet() -> Bool {
        guard !terminals.values.contains(where: { $0.process?.hasPrograms() == true }) else {
            quietSince = nil
            return false
        }
        let now = timing.quietClock(), since = quietSince ?? now
        quietSince = since
        return now - since >= timing.quietLimit
    }
}
